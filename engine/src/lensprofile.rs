//! Automatic lens correction from the lensfun database (CC BY-SA 3.0, bundled with the app):
//! the lens named in the photo's EXIF gives its measured distortion, color fringing (TCA)
//! and vignetting at the shot's focal length and aperture, applied when the photo is opened.

use std::path::Path;
use std::sync::{Mutex, OnceLock};

use rayon::prelude::*;

use crate::pipeline::Image;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Dist {
    PtLens([f32; 3]),
    Poly3(f32),
    Poly5([f32; 2]),
}

#[derive(Clone, Debug, Default)]
struct Lens {
    maker: String,
    models: Vec<String>,
    crop: f32,
    dist: Vec<(f32, Dist)>,
    /// focal, red [v, c, b], blue [v, c, b]
    tca: Vec<(f32, [f32; 3], [f32; 3])>,
    /// focal, aperture, distance, [k1, k2, k3]
    vig: Vec<(f32, f32, f32, [f32; 3])>,
}

#[derive(Default)]
struct Db {
    lenses: Vec<Lens>,
    /// camera model (lowercase) -> crop factor
    cameras: Vec<(String, f32)>,
}

static DIR: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);
static DB: OnceLock<Db> = OnceLock::new();

/// Folder holding lensfun's XML files; set once at startup.
pub fn set_dir(dir: &Path) {
    *DIR.lock().unwrap() = Some(dir.to_path_buf());
}

fn db() -> Option<&'static Db> {
    let dir = DIR.lock().unwrap().clone()?;
    Some(DB.get_or_init(|| load(&dir)))
}

fn unescape(s: &str) -> String {
    s.trim().replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&apos;", "'")
}

/// Bodies of `<tag ...>...</tag>` (not self-closing) in `s`.
fn blocks<'a>(s: &'a str, tag: &str) -> Vec<&'a str> {
    let (open, close) = (format!("<{tag}"), format!("</{tag}>"));
    let mut out = Vec::new();
    let mut rest = s;
    while let Some(i) = rest.find(&open) {
        let after = &rest[i + open.len()..];
        // Skip <lensdatabase> etc.: the tag name must end here.
        if !after.starts_with(['>', ' ', '\t', '\n', '\r']) {
            rest = after;
            continue;
        }
        let Some(gt) = after.find('>') else { break };
        let body = &after[gt + 1..];
        let Some(end) = body.find(&close) else { break };
        out.push(&body[..end]);
        rest = &body[end + close.len()..];
    }
    out
}

/// Attribute strings of every `<tag .../>` in `s`.
fn elems<'a>(s: &'a str, tag: &str) -> Vec<&'a str> {
    let open = format!("<{tag} ");
    s.match_indices(&open).filter_map(|(i, _)| s[i + open.len()..].find('>').map(|e| &s[i + open.len()..i + open.len() + e])).collect()
}

fn attr(a: &str, name: &str) -> Option<f32> {
    let k = format!(" {name}=\"");
    let a = format!(" {a}");
    let i = a.find(&k)? + k.len();
    a[i..].split('"').next()?.parse().ok()
}

fn sattr<'a>(a: &'a str, name: &str) -> Option<&'a str> {
    let k = format!("{name}=\"");
    let i = a.find(&k)? + k.len();
    a[i..].split('"').next()
}

fn texts(s: &str, tag: &str) -> Vec<String> {
    blocks(s, tag).into_iter().map(unescape).collect()
}

fn parse(xml: &str, db: &mut Db) {
    for c in blocks(xml, "camera") {
        if let (Some(m), Some(cf)) = (texts(c, "model").first(), texts(c, "cropfactor").first().and_then(|v| v.parse().ok())) {
            for m in texts(c, "model").into_iter().chain([m.clone()]) {
                db.cameras.push((m.to_lowercase(), cf));
            }
        }
    }
    for l in blocks(xml, "lens") {
        let mut lens = Lens {
            maker: texts(l, "maker").first().cloned().unwrap_or_default(),
            models: texts(l, "model"),
            crop: texts(l, "cropfactor").first().and_then(|v| v.parse().ok()).unwrap_or(1.0),
            ..Default::default()
        };
        for cal in blocks(l, "calibration") {
            for a in elems(cal, "distortion") {
                let Some(f) = attr(a, "focal") else { continue };
                let g = |k| attr(a, k).unwrap_or(0.0);
                let d = match sattr(a, "model") {
                    Some("ptlens") => Dist::PtLens([g("a"), g("b"), g("c")]),
                    Some("poly3") => Dist::Poly3(g("k1")),
                    Some("poly5") => Dist::Poly5([g("k1"), g("k2")]),
                    _ => continue,
                };
                lens.dist.push((f, d));
            }
            for a in elems(cal, "tca") {
                let Some(f) = attr(a, "focal") else { continue };
                let g = |k, d| attr(a, k).unwrap_or(d);
                match sattr(a, "model") {
                    Some("poly3") => lens.tca.push((f, [g("vr", 1.0), g("cr", 0.0), g("br", 0.0)], [g("vb", 1.0), g("cb", 0.0), g("bb", 0.0)])),
                    Some("linear") => lens.tca.push((f, [g("kr", 1.0), 0.0, 0.0], [g("kb", 1.0), 0.0, 0.0])),
                    _ => {}
                }
            }
            for a in elems(cal, "vignetting") {
                if sattr(a, "model") != Some("pa") {
                    continue;
                }
                if let (Some(f), Some(ap)) = (attr(a, "focal"), attr(a, "aperture")) {
                    let g = |k| attr(a, k).unwrap_or(0.0);
                    lens.vig.push((f, ap, attr(a, "distance").unwrap_or(1000.0), [g("k1"), g("k2"), g("k3")]));
                }
            }
        }
        if !lens.models.is_empty() && !(lens.dist.is_empty() && lens.tca.is_empty() && lens.vig.is_empty()) {
            db.lenses.push(lens);
        }
    }
}

fn load(dir: &Path) -> Db {
    let mut db = Db::default();
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            if e.path().extension().is_some_and(|x| x == "xml") {
                if let Ok(s) = std::fs::read_to_string(e.path()) {
                    parse(&s, &mut db);
                }
            }
        }
    }
    db
}

/// Lowercase words, split at letter/digit changes: "EF50mm f/1.8" -> ef 50 mm f 1 8.
fn tokens(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in s.to_lowercase().chars() {
        let brk = !ch.is_alphanumeric() || cur.chars().last().is_some_and(|p| p.is_ascii_digit() != ch.is_ascii_digit());
        if brk && !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
        if ch.is_alphanumeric() {
            cur.push(ch);
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// How well a database lens name fits the EXIF one (None = not this lens).
/// Numbers (focal, aperture) must agree exactly; words mostly.
fn score(exif: &str, cand: &str) -> Option<f32> {
    let (a, b) = (tokens(exif), tokens(cand));
    let num = |t: &[String]| {
        let mut v: Vec<String> = t.iter().filter(|w| w.chars().all(|c| c.is_ascii_digit())).cloned().collect();
        v.sort();
        v
    };
    if num(&a).is_empty() || num(&a) != num(&b) {
        return None;
    }
    let words = |t: &[String]| t.iter().filter(|w| !w.chars().all(|c| c.is_ascii_digit())).cloned().collect::<Vec<_>>();
    let (wa, wb) = (words(&a), words(&b));
    // Version marks (II, III, ...) tell lenses apart: never skip one.
    if wa.iter().any(|w| matches!(w.as_str(), "ii" | "iii" | "iv" | "v") && !wb.contains(w)) {
        return None;
    }
    let hit = wa.iter().filter(|w| wb.contains(w)).count() as f32;
    let miss = wa.len() as f32 - hit;
    let extra = wb.iter().filter(|w| !wa.contains(w)).count() as f32;
    (miss <= (wa.len() as f32 * 0.34).floor()).then_some(hit - miss - 0.3 * extra)
}

/// What the photo says about how it was taken.
#[derive(Clone, Debug, Default)]
pub struct Shot {
    pub camera: String,
    pub lens: String,
    pub focal: f32,
    pub aperture: f32,
    /// From the 35 mm equivalent focal length, when the file has it.
    pub crop: Option<f32>,
}

pub fn read_shot(path: &Path) -> Option<Shot> {
    let mut shot = Shot::default();
    if let Ok(f) = std::fs::File::open(path) {
        if let Ok(e) = exif::Reader::new().read_from_container(&mut std::io::BufReader::new(f)) {
            let s = |t| e.get_field(t, exif::In::PRIMARY).map(|f| f.display_value().to_string().trim_matches('"').trim().to_string());
            let n = |t| e.get_field(t, exif::In::PRIMARY).and_then(|f| match &f.value {
                exif::Value::Rational(v) => v.first().map(|r| r.to_f64() as f32),
                exif::Value::Short(v) => v.first().map(|&x| x as f32),
                _ => None,
            });
            shot.camera = s(exif::Tag::Model).unwrap_or_default();
            shot.lens = s(exif::Tag::LensModel).unwrap_or_default();
            shot.focal = n(exif::Tag::FocalLength).unwrap_or(0.0);
            shot.aperture = n(exif::Tag::FNumber).unwrap_or(0.0);
            if let Some(f35) = n(exif::Tag::FocalLengthIn35mmFilm) {
                if shot.focal > 0.0 && f35 > 0.0 {
                    shot.crop = Some(f35 / shot.focal);
                }
            }
        }
    }
    // Nikon and others keep the lens in maker notes; rawler knows those.
    if shot.lens.is_empty() && crate::io::is_raw(path) {
        let md = std::panic::catch_unwind(|| {
            let src = rawler::rawsource::RawSource::new(path).ok()?;
            let dec = rawler::get_decoder(&src).ok()?;
            dec.raw_metadata(&src, &rawler::decoders::RawDecodeParams::default()).ok()
        })
        .ok()
        .flatten();
        if let Some(md) = md {
            shot.lens = md.lens.map(|l| l.lens_name).or(md.exif.lens_model).unwrap_or_default();
            if shot.camera.is_empty() {
                shot.camera = md.model;
            }
        }
    }
    (!shot.lens.is_empty() && shot.focal > 0.0).then_some(shot)
}

/// Correction for one photo, ready to apply.
#[derive(Clone, Debug, PartialEq)]
pub struct Profile {
    pub name: String,
    dist: Option<Dist>,
    tca: Option<([f32; 3], [f32; 3])>,
    vig: Option<[f32; 3]>,
    /// Image radius (half the short side) in calibration units.
    scale: f32,
}

fn lerp_by<T: Copy>(items: &[(f32, T)], x: f32, mix: impl Fn(T, T, f32) -> T) -> Option<T> {
    let mut v: Vec<(f32, T)> = items.to_vec();
    v.sort_by(|a, b| a.0.total_cmp(&b.0));
    let first = *v.first()?;
    if x <= first.0 {
        return Some(first.1);
    }
    for w in v.windows(2) {
        if x <= w[1].0 {
            let t = (x - w[0].0) / (w[1].0 - w[0].0).max(1e-6);
            return Some(mix(w[0].1, w[1].1, t));
        }
    }
    Some(v.last()?.1)
}

pub fn find(shot: &Shot) -> Option<Profile> {
    let db = db()?;
    let cam_crop = shot.crop.or_else(|| {
        let m = shot.camera.to_lowercase();
        db.cameras.iter().find(|(c, _)| *c == m).map(|c| c.1)
    });
    let mut best: Option<(f32, &Lens)> = None;
    for l in &db.lenses {
        let s = l.models.iter().filter_map(|m| score(&shot.lens, m).or_else(|| score(&shot.lens, &format!("{} {m}", l.maker)))).fold(None, |a: Option<f32>, s| Some(a.map_or(s, |a| a.max(s))));
        let Some(s) = s else { continue };
        // Among calibrations of the same lens prefer the sensor size nearest ours.
        let s = s - cam_crop.map_or(0.0, |c| (l.crop - c).abs() * 0.5);
        if best.is_none_or(|b| s > b.0) {
            best = Some((s, l));
        }
    }
    let lens = best?.1;
    let f = shot.focal;
    let dist = lerp_by(&lens.dist, f, |a, b, t| match (a, b) {
        (Dist::PtLens(x), Dist::PtLens(y)) => Dist::PtLens([0, 1, 2].map(|i| x[i] + (y[i] - x[i]) * t)),
        (Dist::Poly3(x), Dist::Poly3(y)) => Dist::Poly3(x + (y - x) * t),
        (Dist::Poly5(x), Dist::Poly5(y)) => Dist::Poly5([0, 1].map(|i| x[i] + (y[i] - x[i]) * t)),
        _ => if t < 0.5 { a } else { b },
    });
    let tca_items: Vec<(f32, ([f32; 3], [f32; 3]))> = lens.tca.iter().map(|t| (t.0, (t.1, t.2))).collect();
    let mix3 = |x: [f32; 3], y: [f32; 3], t: f32| [0, 1, 2].map(|i| x[i] + (y[i] - x[i]) * t);
    let tca = lerp_by(&tca_items, f, |a, b, t| (mix3(a.0, b.0, t), mix3(a.1, b.1, t)));
    // Vignetting: farthest distance, nearest aperture (in stops), then by focal.
    let vig = if shot.aperture > 0.0 && !lens.vig.is_empty() {
        let near = |a: f32| (a.log2() - shot.aperture.log2()).abs();
        let ap = lens.vig.iter().map(|v| v.1).min_by(|a, b| near(*a).total_cmp(&near(*b)))?;
        let mut per_focal: Vec<(f32, [f32; 3])> = Vec::new();
        for v in lens.vig.iter().filter(|v| v.1 == ap) {
            match per_focal.iter_mut().find(|p| p.0 == v.0) {
                Some(p) if v.2 > 0.0 => p.1 = v.3,
                Some(_) => {}
                None => per_focal.push((v.0, v.3)),
            }
        }
        // shortcut: aperture snaps to the nearest measured stop, no interpolation between stops.
        if near(ap) < 0.6 { lerp_by(&per_focal, f, mix3) } else { None }
    } else {
        None
    };
    if dist.is_none() && tca.is_none() && vig.is_none() {
        return None;
    }
    Some(Profile {
        name: if lens.models[0].to_lowercase().starts_with(&lens.maker.to_lowercase()) { lens.models[0].clone() } else { format!("{} {}", lens.maker, lens.models[0]).trim().to_string() },
        dist,
        tca,
        vig,
        scale: cam_crop.map_or(1.0, |c| lens.crop / c),
    })
}

fn distort(d: Option<Dist>, r: f32) -> f32 {
    match d {
        Some(Dist::PtLens([a, b, c])) => r * (a * r * r * r + b * r * r + c * r + 1.0 - a - b - c),
        Some(Dist::Poly3(k)) => r * (1.0 - k + k * r * r),
        Some(Dist::Poly5([k1, k2])) => r * (1.0 + k1 * r * r + k2 * r.powi(4)),
        None => r,
    }
}

/// Correct `img` (linear) in place of a new image of the same size.
pub fn apply(img: &Image, p: &Profile) -> Image {
    let (w, h) = (img.width, img.height);
    let half = w.min(h) as f32 / 2.0;
    let (cx, cy) = (w as f32 / 2.0, h as f32 / 2.0);
    let k = p.scale; // pixels/half -> calibration units
    // Source radius (pixels) of an output radius `ru` (pixels) for a channel.
    let src = |ru: f32, ch: usize| -> f32 {
        let r = ru / half * k;
        let mut rd = distort(p.dist, r);
        if let Some((red, blue)) = p.tca {
            let t = if ch == 0 { Some(red) } else if ch == 2 { Some(blue) } else { None };
            if let Some([v, c, b]) = t {
                rd *= b * rd * rd + c * rd + v;
            }
        }
        rd / k * half
    };
    // Zoom so no empty border shows: every edge midpoint and corner must land inside.
    let mut zoom = 1.0f32;
    for (dx, dy) in [(cx, 0.0), (0.0, cy), (cx, cy)] {
        let ru = (dx * dx + dy * dy).sqrt();
        for ch in 0..3 {
            let rs = src(ru, ch);
            let lim = if dx == 0.0 { cy } else if dy == 0.0 { cx } else { ru };
            if rs > lim {
                zoom = zoom.max(rs / lim);
            }
        }
    }
    let zoom = zoom.min(1.3);
    let diag = (cx * cx + cy * cy).sqrt();
    let sample = |x: f32, y: f32, ch: usize| -> f32 {
        let x = x.clamp(0.0, (w - 1) as f32);
        let y = y.clamp(0.0, (h - 1) as f32);
        let (x0, y0) = (x as usize, y as usize);
        let (x1, y1) = ((x0 + 1).min(w - 1), (y0 + 1).min(h - 1));
        let (fx, fy) = (x - x0 as f32, y - y0 as f32);
        let g = |xx: usize, yy: usize| img.data[yy * w + xx][ch];
        (g(x0, y0) * (1.0 - fx) + g(x1, y0) * fx) * (1.0 - fy) + (g(x0, y1) * (1.0 - fx) + g(x1, y1) * fx) * fy
    };
    let mut out = Image { width: w, height: h, data: vec![[0.0; 3]; w * h] };
    out.data.par_chunks_mut(w).enumerate().for_each(|(y, row)| {
        for (x, o) in row.iter_mut().enumerate() {
            let (dx, dy) = ((x as f32 + 0.5 - cx) / zoom, (y as f32 + 0.5 - cy) / zoom);
            let ru = (dx * dx + dy * dy).sqrt();
            for ch in 0..3 {
                let f = if ru > 1e-3 { src(ru, ch) / ru } else { 1.0 };
                let (sx, sy) = (cx + dx * f, cy + dy * f);
                let mut v = sample(sx - 0.5, sy - 0.5, ch);
                if let Some([k1, k2, k3]) = p.vig {
                    // Vignetting radius: 1 at the corner, measured where the light landed.
                    let r2 = ((sx - cx).powi(2) + (sy - cy).powi(2)) / (diag * diag);
                    let fall = 1.0 + k1 * r2 + k2 * r2 * r2 + k3 * r2 * r2 * r2;
                    v /= fall.max(0.2);
                }
                o[ch] = v;
            }
        }
    });
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_exif_names() {
        assert!(score("EF50mm f/1.8 II", "Canon EF 50mm f/1.8 II").is_some());
        assert!(score("EF50mm f/1.8 II", "EF 50mm f/1.8 STM").is_none());
        assert!(score("FE 50mm F1.2 GM", "FE 50mm f/1.2 GM").is_some());
        assert!(score("FE 50mm F1.2 GM", "FE 50mm f/1.4 GM").is_none());
        let a = score("EF50mm f/1.8 II", "Canon EF 50mm f/1.8 II").unwrap();
        let b = score("EF50mm f/1.8", "Canon EF 50mm f/1.8 II").unwrap();
        assert!(a > b);
    }

    #[test]
    fn parses_and_undoes_barrel_distortion() {
        let xml = r#"<lensdatabase><lens><maker>X</maker><model>X 24mm f/2</model><cropfactor>1</cropfactor>
            <calibration><distortion model="poly3" focal="24" k1="-0.05"/>
            <vignetting model="pa" focal="24" aperture="2" distance="1000" k1="-0.5" k2="0" k3="0"/></calibration></lens></lensdatabase>"#;
        let mut db = Db::default();
        parse(xml, &mut db);
        assert_eq!(db.lenses.len(), 1);
        assert_eq!(db.lenses[0].dist, vec![(24.0, Dist::Poly3(-0.05))]);
        let p = Profile { name: "X".into(), dist: Some(Dist::Poly3(-0.05)), tca: None, vig: Some([-0.5, 0.0, 0.0]), scale: 1.0 };
        let img = Image { width: 120, height: 80, data: vec![[0.5; 3]; 120 * 80] };
        let out = apply(&img, &p);
        // Flat field: center unchanged, corners brightened by the vignetting fix.
        let c = out.data[40 * 120 + 60][0];
        assert!((c - 0.5).abs() < 0.01, "{c}");
        assert!(out.data[0][0] > 0.6);
    }
}
