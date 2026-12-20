//! Photo search: find photos by words ("구름") or a description ("언리얼엔진 시험 설명
//! 이미지"), fully on this PC.
//!
//! Each photo is indexed once and the result is kept in a small file per photo in the
//! app's data folder (never next to the photos):
//! - an image embedding from a local multilingual image-text model (SigLIP 2), so a
//!   query's text embedding can be compared with every photo (works in Korean too);
//! - the text inside the photo, read by the Windows built-in OCR (signs, slides, screens).
//!
//! The AI memo (scene, composition, buildings, text, written once per photo by the
//! user's chosen AI) lives on the app side; the app combines it with what this returns.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::UNIX_EPOCH;

use anyhow::{anyhow, Result};
use image::imageops::FilterType;
use image::DynamicImage;
use rayon::prelude::*;
use serde::{Deserialize, Serialize};

use crate::ml;

/// Changes when the embedding model or its preprocessing changes, so old vectors are redone.
pub const EMBED_VERSION: &str = "siglip2-b16-224-int8-v1";
const SIZE: u32 = 224;
const TEXT_LEN: usize = 64;
const PAD: u32 = 0;
const EOS: u32 = 1;
const BOS: u32 = 2;

/// What the index keeps for one photo.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct Entry {
    pub path: String,
    /// File modified time (seconds) and size when indexed; a changed file is redone.
    pub mtime: f64,
    pub size: u64,
    /// Unit-length image embedding (base64 of little-endian f32), empty if not computed.
    #[serde(default)]
    pub emb: String,
    #[serde(default)]
    pub emb_version: String,
    /// Text read inside the photo (OCR), possibly empty.
    #[serde(default)]
    pub ocr: String,
    /// True once OCR ran (even if it found nothing), false where OCR isn't available.
    #[serde(default)]
    pub ocr_done: bool,
}

impl Entry {
    fn vector(&self) -> Option<Vec<f32>> {
        if self.emb_version != EMBED_VERSION || self.emb.is_empty() {
            return None;
        }
        let bytes = b64_decode(&self.emb)?;
        Some(bytes.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect())
    }
}

static CACHE: Mutex<Option<HashMap<String, Entry>>> = Mutex::new(None);
static TOKENIZER: Mutex<Option<(PathBuf, tokenizers::Tokenizer)>> = Mutex::new(None);

/// Whether the local search model (both towers + tokenizer) is installed.
pub fn model_available() -> bool {
    ml::available(ml::SEARCH_VISION) && ml::available(ml::SEARCH_TEXT) && ml::available(ml::SEARCH_TOKENIZER)
}

fn file_for(index_dir: &Path, path: &str) -> PathBuf {
    let h = path.to_lowercase().bytes().fold(0xcbf29ce484222325u64, |h, b| (h ^ b as u64).wrapping_mul(0x100000001b3));
    index_dir.join(format!("{h:016x}.json"))
}

fn stamp(path: &str) -> Option<(f64, u64)> {
    let md = std::fs::metadata(path).ok()?;
    let t = md.modified().ok()?.duration_since(UNIX_EPOCH).ok()?.as_secs_f64();
    Some((t, md.len()))
}

/// The stored entry for `path` if it still matches the file on disk.
fn cached(index_dir: &Path, path: &str) -> Option<Entry> {
    let (mtime, size) = stamp(path)?;
    let mut guard = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    let cache = guard.get_or_insert_with(HashMap::new);
    let fresh = |e: &Entry| e.path == path && (e.mtime - mtime).abs() < 1.0 && e.size == size;
    if let Some(e) = cache.get(path).filter(|e| fresh(e)) {
        return Some(e.clone());
    }
    let e: Entry = serde_json::from_str(&std::fs::read_to_string(file_for(index_dir, path)).ok()?).ok()?;
    if !fresh(&e) {
        return None;
    }
    cache.insert(path.to_string(), e.clone());
    Some(e)
}

fn store(index_dir: &Path, e: &Entry) -> Result<()> {
    std::fs::create_dir_all(index_dir)?;
    let f = file_for(index_dir, &e.path);
    let tmp = f.with_extension("tmp");
    std::fs::write(&tmp, serde_json::to_vec(e)?)?;
    std::fs::rename(&tmp, &f)?;
    CACHE.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_with(HashMap::new).insert(e.path.clone(), e.clone());
    Ok(())
}

/// Index photos that aren't indexed yet (or changed, or are missing the embedding now
/// that the model is installed). Returns how many were (re)indexed and the failures.
pub fn index(paths: &[String], index_dir: &Path) -> (usize, Vec<String>) {
    let want_emb = model_available();
    let want_ocr = ocr::available();
    let todo: Vec<(String, Option<Entry>)> = paths
        .iter()
        .filter_map(|p| {
            let old = cached(index_dir, p);
            let need = match &old {
                None => true,
                Some(e) => (want_emb && e.vector().is_none()) || (want_ocr && !e.ocr_done),
            };
            need.then(|| (p.clone(), old))
        })
        .collect();
    // Decode and read text in parallel; the embedding model runs one photo at a time.
    let prepared: Vec<(String, Option<Entry>, Result<(DynamicImage, Option<String>)>)> = todo
        .into_par_iter()
        .map(|(p, old)| {
            let r = crate::io::load_display(Path::new(&p)).map(|img| {
                let text = if want_ocr && !old.as_ref().is_some_and(|e| e.ocr_done) { ocr::read(&img).ok() } else { None };
                (img.resize_exact(SIZE, SIZE, FilterType::Triangle), text)
            });
            (p, old, r)
        })
        .collect();
    let mut done = 0;
    let mut errors = Vec::new();
    for (p, old, r) in prepared {
        let (small, text) = match r {
            Ok(v) => v,
            Err(e) => {
                errors.push(format!("{p}: {e:#}"));
                continue;
            }
        };
        let Some((mtime, size)) = stamp(&p) else { continue };
        let mut e = old.unwrap_or_default();
        e.path = p.clone();
        e.mtime = mtime;
        e.size = size;
        if let Some(t) = text {
            e.ocr = t;
            e.ocr_done = true;
        }
        if want_emb && e.vector().is_none() {
            match embed_image(&small) {
                Ok(v) => {
                    e.emb = b64_encode(&v.iter().flat_map(|f| f.to_le_bytes()).collect::<Vec<_>>());
                    e.emb_version = EMBED_VERSION.into();
                }
                Err(err) => errors.push(format!("{p}: {err:#}")),
            }
        }
        if let Err(err) = store(index_dir, &e) {
            errors.push(format!("{p}: {err:#}"));
        } else {
            done += 1;
        }
    }
    (done, errors)
}

/// One result row: similarity of the photo to the query (None if the photo or the model
/// has no embedding) and the text read inside the photo.
#[derive(Debug, Serialize)]
pub struct Hit {
    pub path: String,
    pub sim: Option<f32>,
    pub ocr: String,
    pub indexed: bool,
}

/// Compare `query` with every photo in `paths` (only what is indexed; nothing new is
/// computed except the query's text embedding).
pub fn query(query: &str, paths: &[String], index_dir: &Path) -> Result<Vec<Hit>> {
    let q = if query.trim().is_empty() || !model_available() { None } else { Some(embed_text(query)?) };
    Ok(paths
        .iter()
        .map(|p| {
            let e = cached(index_dir, p);
            let sim = match (&q, e.as_ref().and_then(Entry::vector)) {
                (Some(q), Some(v)) if v.len() == q.len() => Some(q.iter().zip(&v).map(|(a, b)| a * b).sum()),
                _ => None,
            };
            Hit { path: p.clone(), sim, ocr: e.as_ref().map(|e| e.ocr.clone()).unwrap_or_default(), indexed: e.is_some() }
        })
        .collect())
}

fn unit(mut v: Vec<f32>) -> Vec<f32> {
    let n = v.iter().map(|x| x * x).sum::<f32>().sqrt().max(1e-12);
    v.iter_mut().for_each(|x| *x /= n);
    v
}

/// Image embedding of a 224² display image (SigLIP: rescale to 0..1, then (x - 0.5) / 0.5).
pub fn embed_image(img: &DynamicImage) -> Result<Vec<f32>> {
    let rgb = img.resize_exact(SIZE, SIZE, FilterType::Triangle).to_rgb8();
    let n = (SIZE * SIZE) as usize;
    let mut x = vec![0.0f32; 3 * n];
    for (i, p) in rgb.pixels().enumerate() {
        for k in 0..3 {
            x[k * n + i] = (p[k] as f32 / 255.0 - 0.5) / 0.5;
        }
    }
    let t = ort::value::Tensor::from_array((vec![1i64, 3, SIZE as i64, SIZE as i64], x)).map_err(|e| anyhow!("{e}"))?;
    let (shape, d) = ml::run_output(ml::SEARCH_VISION, vec![t.into()], "pooler_output")?;
    pooled(&shape, d)
}

/// The model's pooled vector: [1, D] (or [D]). Anything else means an unexpected export.
fn pooled(shape: &[i64], d: Vec<f32>) -> Result<Vec<f32>> {
    let dim = *shape.last().ok_or_else(|| anyhow!("empty model output"))? as usize;
    if shape.len() > 2 || d.len() != dim {
        return Err(anyhow!("검색 모델 출력이 예상과 달라요: {shape:?}"));
    }
    Ok(unit(d))
}

/// Token ids as SigLIP 2 was trained: lower-cased, Gemma tokens + <eos>, right-padded to 64.
pub fn tokens(text: &str) -> Result<Vec<i64>> {
    let path = ml::model_path(ml::SEARCH_TOKENIZER).ok_or_else(|| anyhow!("검색 모델이 없어요"))?;
    let mut guard = TOKENIZER.lock().unwrap_or_else(|e| e.into_inner());
    if guard.as_ref().is_none_or(|(p, _)| *p != path) {
        let t = tokenizers::Tokenizer::from_file(&path).map_err(|e| anyhow!("tokenizer: {e}"))?;
        *guard = Some((path, t));
    }
    let tk = &guard.as_ref().unwrap().1;
    let enc = tk.encode(text.trim().to_lowercase(), false).map_err(|e| anyhow!("tokenizer: {e}"))?;
    let mut ids: Vec<u32> = enc.get_ids().iter().copied().filter(|&i| i != BOS && i != EOS && i != PAD).collect();
    ids.truncate(TEXT_LEN - 1);
    ids.push(EOS);
    ids.resize(TEXT_LEN, PAD);
    Ok(ids.into_iter().map(|i| i as i64).collect())
}

/// Text embedding of a search query.
pub fn embed_text(text: &str) -> Result<Vec<f32>> {
    let ids = tokens(text)?;
    let t = ort::value::Tensor::from_array((vec![1i64, TEXT_LEN as i64], ids)).map_err(|e| anyhow!("{e}"))?;
    let (shape, d) = ml::run_output(ml::SEARCH_TEXT, vec![t.into()], "pooler_output")?;
    pooled(&shape, d)
}

const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn b64_encode(data: &[u8]) -> String {
    let mut s = String::with_capacity(data.len().div_ceil(3) * 4);
    for c in data.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        s.push(B64[(n >> 18) as usize & 63] as char);
        s.push(B64[(n >> 12) as usize & 63] as char);
        s.push(if c.len() > 1 { B64[(n >> 6) as usize & 63] as char } else { '=' });
        s.push(if c.len() > 2 { B64[n as usize & 63] as char } else { '=' });
    }
    s
}

fn b64_decode(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() / 4 * 3);
    let val = |c: u8| B64.iter().position(|&b| b == c).map(|v| v as u32);
    for chunk in s.as_bytes().chunks(4) {
        if chunk.len() != 4 {
            return None;
        }
        let pad = chunk.iter().rev().take_while(|&&c| c == b'=').count();
        let mut n = 0u32;
        for &c in &chunk[..4 - pad] {
            n = n << 6 | val(c)?;
        }
        n <<= 6 * pad as u32;
        let bytes = [(n >> 16) as u8, (n >> 8) as u8, n as u8];
        out.extend_from_slice(&bytes[..3 - pad]);
    }
    Some(out)
}

/// Text inside photos via the OCR built into Windows (uses the user's languages, e.g.
/// Korean + English). Elsewhere it is simply not available.
pub mod ocr {
    use super::*;

    #[cfg(windows)]
    pub fn available() -> bool {
        use windows::Media::Ocr::OcrEngine;
        OcrEngine::TryCreateFromUserProfileLanguages().is_ok()
    }

    #[cfg(not(windows))]
    pub fn available() -> bool {
        false
    }

    #[cfg(windows)]
    pub fn read(img: &DynamicImage) -> Result<String> {
        use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
        use windows::Media::Ocr::OcrEngine;
        use windows::Security::Cryptography::CryptographicBuffer;

        let engine = OcrEngine::TryCreateFromUserProfileLanguages()?;
        let max = OcrEngine::MaxImageDimension().unwrap_or(2600).min(2600);
        let img = if img.width().max(img.height()) > max { img.resize(max, max, FilterType::Triangle) } else { img.clone() };
        let rgba = img.to_rgba8();
        let (w, h) = rgba.dimensions();
        let mut bgra = rgba.into_raw();
        bgra.chunks_exact_mut(4).for_each(|p| p.swap(0, 2));
        let buf = CryptographicBuffer::CreateFromByteArray(&bgra)?;
        let bitmap = SoftwareBitmap::CreateCopyFromBuffer(&buf, BitmapPixelFormat::Bgra8, w as i32, h as i32)?;
        let result = engine.RecognizeAsync(&bitmap)?.join()?;
        let mut lines = Vec::new();
        for line in result.Lines()? {
            let t = line.Text()?.to_string_lossy();
            if !t.trim().is_empty() {
                lines.push(t.trim().to_string());
            }
        }
        Ok(lines.join("\n"))
    }

    #[cfg(not(windows))]
    pub fn read(_img: &DynamicImage) -> Result<String> {
        Err(anyhow!("OCR is only available on Windows"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_round_trip() {
        for n in 0..20 {
            let data: Vec<u8> = (0..n).map(|i| (i * 37 + 11) as u8).collect();
            assert_eq!(b64_decode(&b64_encode(&data)).unwrap(), data);
        }
    }

    #[test]
    fn index_and_query_without_model() {
        let dir = std::env::temp_dir().join(format!("acg_search_test_{}", std::process::id()));
        let photo = dir.join("a.png");
        std::fs::create_dir_all(&dir).unwrap();
        image::RgbImage::from_pixel(32, 24, image::Rgb([200, 120, 40])).save(&photo).unwrap();
        let idx = dir.join("index");
        let paths = vec![photo.to_string_lossy().to_string()];
        let (n, errors) = index(&paths, &idx);
        assert!(errors.is_empty(), "{errors:?}");
        assert_eq!(n, 1);
        // Already indexed (no model, OCR as available): nothing to redo.
        let (again, _) = index(&paths, &idx);
        assert_eq!(again, 0);
        let hits = query("구름", &paths, &idx).unwrap();
        assert_eq!(hits.len(), 1);
        assert!(hits[0].indexed);
        assert!(hits[0].sim.is_none());
        std::fs::remove_dir_all(&dir).ok();
    }

    /// Real model check with the sample photos (run on a PC that has the search model):
    /// `cargo test --release search::tests::real_model -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn real_model() {
        let home = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")).unwrap();
        let dir = std::env::var("ACG_MODEL_DIR").unwrap_or_else(|_| format!("{home}/.acg/models"));
        ml::set_model_dir(&dir);
        assert!(model_available(), "search model not in {dir}");
        let samples = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../samples");
        let names = ["astronaut.png", "chelsea.png", "coffee.png", "rocket.jpg"];
        let embs: Vec<Vec<f32>> = names
            .iter()
            .map(|n| embed_image(&crate::io::load_display(&samples.join(n)).unwrap()).unwrap())
            .collect();
        for (q, want) in [("고양이", 1), ("커피 한 잔", 2), ("로켓 발사", 3), ("a cat", 1), ("coffee", 2)] {
            let t = embed_text(q).unwrap();
            let sims: Vec<f32> = embs.iter().map(|e| e.iter().zip(&t).map(|(a, b)| a * b).sum()).collect();
            println!("{q}: {sims:?}");
            let best = sims.iter().enumerate().max_by(|a, b| a.1.total_cmp(b.1)).unwrap().0;
            assert_eq!(best, want, "{q} -> {}", names[best]);
        }
    }
}
