//! Invisible watermark: hides a short text (an Instagram ID, an email…) plus an "edited with ACG"
//! sign in the photo's pixels. The mark lives on a fixed grid stretched over the whole photo, so it
//! survives resizing and JPEG recompression (e.g. an SNS upload). Cropping or rotating removes it.
//!
//! How: each grid cell carries one bit as a tiny ± brightness nudge (spread spectrum, key-seeded
//! chip pattern), larger in busy areas and smaller in flat ones. The embedder measures its own
//! mark and boosts only the bits that would read weakly, so the average change stays ~1/255.

use crate::pipeline::Image;
use rayon::prelude::*;

/// Grid size (cells per side, whatever the aspect ratio).
const N: usize = 200;
/// Longest text in bytes (UTF-8).
pub const MAX_TEXT: usize = 32;
const MAGIC: u8 = 0xAC;
/// magic + length + text + crc16.
const BYTES: usize = 2 + MAX_TEXT + 2;
const BITS: usize = BYTES * 8;
const KEY: u64 = 0x4143_475f_574d_0001; // "ACG_WM" v1
/// Wanted mean correlation per cell (display units); headroom for resizing and JPEG.
const MARGIN: f32 = 0.8 / 255.0;
const MAX_GAIN: f32 = 6.0 / 255.0;
const MIN_GAIN: f32 = 0.25 / 255.0;

struct Key {
    chip: Vec<f32>,
    bit: Vec<u16>,
}

fn key() -> Key {
    let mut s = KEY;
    let mut next = || {
        s = s.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = s;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    };
    let chip = (0..N * N).map(|_| if next() & 1 == 0 { 1.0 } else { -1.0 }).collect();
    // Shuffle the cells, then deal them out to the bits so each bit is spread over the whole photo.
    let mut order: Vec<usize> = (0..N * N).collect();
    for i in (1..order.len()).rev() {
        order.swap(i, (next() % (i as u64 + 1)) as usize);
    }
    let mut bit = vec![0u16; N * N];
    for (rank, &cell) in order.iter().enumerate() {
        bit[cell] = (rank % BITS) as u16;
    }
    Key { chip, bit }
}

/// Mean brightness of each grid cell.
fn grid(img: &Image) -> Vec<f32> {
    let (w, h) = (img.width, img.height);
    let rows: Vec<(Vec<f32>, Vec<f32>)> = (0..N)
        .into_par_iter()
        .map(|gy| {
            let (y0, y1) = (gy * h / N, ((gy + 1) * h / N).max(gy * h / N + 1));
            let mut sum = vec![0f32; N];
            let mut cnt = vec![0f32; N];
            for y in y0..y1.min(h) {
                for x in 0..w {
                    let c = img.data[y * w + x];
                    let g = x * N / w;
                    sum[g] += 0.299 * c[0] + 0.587 * c[1] + 0.114 * c[2];
                    cnt[g] += 1.0;
                }
            }
            (sum, cnt)
        })
        .collect();
    rows.into_iter().flat_map(|(s, c)| s.into_iter().zip(c).map(|(s, c)| if c > 0.0 { s / c } else { 0.0 })).collect()
}

/// The grid minus its 3×3 local mean: keeps the mark, drops most of the photo.
fn highpass(g: &[f32]) -> Vec<f32> {
    (0..N * N)
        .map(|i| {
            let (x, y) = ((i % N) as i32, (i / N) as i32);
            let mut s = 0.0;
            for dy in -1..=1 {
                for dx in -1..=1 {
                    let (xx, yy) = ((x + dx).clamp(0, N as i32 - 1), (y + dy).clamp(0, N as i32 - 1));
                    s += g[yy as usize * N + xx as usize];
                }
            }
            g[i] - s / 9.0
        })
        .collect()
}

/// Local contrast (3×3 standard deviation) of each grid cell.
fn local_sd(g: &[f32]) -> Vec<f32> {
    (0..N * N)
        .map(|i| {
            let (x, y) = ((i % N) as i32, (i / N) as i32);
            let (mut s, mut s2) = (0.0, 0.0);
            for dy in -1..=1 {
                for dx in -1..=1 {
                    let v = g[(y + dy).clamp(0, N as i32 - 1) as usize * N + (x + dx).clamp(0, N as i32 - 1) as usize];
                    s += v;
                    s2 += v * v;
                }
            }
            (s2 / 9.0 - (s / 9.0) * (s / 9.0)).max(0.0).sqrt()
        })
        .collect()
}

/// How much the reader trusts a cell: busy cells (edges, texture) carry mostly photo, not mark.
fn trust(sd: f32) -> f32 {
    1.0 / (sd + 0.005)
}

/// Per-bit correlation of the photo with the chip pattern.
fn correlate(img: &Image, k: &Key) -> Vec<f32> {
    let g = grid(img);
    let (r, sd) = (highpass(&g), local_sd(&g));
    let mut c = vec![0f32; BITS];
    for i in 0..N * N {
        c[k.bit[i] as usize] += r[i] * k.chip[i] * trust(sd[i]);
    }
    c
}

fn crc16(d: &[u8]) -> u16 {
    let mut c: u16 = 0xffff;
    for &b in d {
        c ^= (b as u16) << 8;
        for _ in 0..8 {
            c = if c & 0x8000 != 0 { (c << 1) ^ 0x1021 } else { c << 1 };
        }
    }
    c
}

fn pack(text: &str) -> [u8; BYTES] {
    let t = text.trim();
    let mut n = t.len().min(MAX_TEXT);
    while !t.is_char_boundary(n) {
        n -= 1;
    }
    let t = &t[..n];
    let mut b = [0u8; BYTES];
    b[0] = MAGIC;
    b[1] = t.len() as u8;
    b[2..2 + t.len()].copy_from_slice(t.as_bytes());
    let c = crc16(&b[..BYTES - 2]);
    b[BYTES - 2..].copy_from_slice(&c.to_be_bytes());
    b
}

fn unpack(b: &[u8; BYTES]) -> Option<String> {
    if b[0] != MAGIC || b[1] as usize > MAX_TEXT || crc16(&b[..BYTES - 2]).to_be_bytes() != b[BYTES - 2..] {
        return None;
    }
    String::from_utf8(b[2..2 + b[1] as usize].to_vec()).ok()
}

/// Hide `text` (cut to [`MAX_TEXT`] bytes) in a display-encoded image.
pub fn embed(img: &mut Image, text: &str) {
    let (w, h) = (img.width, img.height);
    if w < N || h < N {
        return; // too small to hold the grid
    }
    let k = key();
    let bytes = pack(text);
    let sign: Vec<f32> = (0..BITS).map(|i| if bytes[i / 8] >> (7 - i % 8) & 1 == 1 { 1.0 } else { -1.0 }).collect();
    // Visual masking: busy cells hide a bigger nudge than flat ones.
    let sd = local_sd(&grid(img));
    let mask: Vec<f32> = sd.iter().map(|s| (s / 0.02).clamp(0.4, 1.6)).collect();
    let unit: Vec<f32> = (0..N * N).map(|i| mask[i] * k.chip[i] * sign[k.bit[i] as usize]).collect();
    // Per bit: what one unit of gain is worth to the reader, and the margin wanted.
    let (mut weight, mut target) = (vec![0f32; BITS], vec![0f32; BITS]);
    for i in 0..N * N {
        let b = k.bit[i] as usize;
        weight[b] += mask[i] * trust(sd[i]);
        target[b] += MARGIN * trust(sd[i]);
    }
    let orig = img.data.clone();
    let mut gain = vec![0.8 / 255.0; BITS];
    // Measure what the reader would see and boost only the bits short of the target.
    for _ in 0..8 {
        let delta: Vec<f32> = (0..N * N).map(|i| unit[i] * gain[k.bit[i] as usize]).collect();
        add_upsampled(img, &orig, &delta);
        let c = correlate(img, &k);
        let mut done = true;
        for b in 0..BITS {
            let got = c[b] * sign[b];
            if got < target[b] && gain[b] < MAX_GAIN {
                done = false;
                // ~0.55 of the nudge survives the up/down sampling and the highpass.
                gain[b] = (gain[b] + (target[b] - got) / (0.55 * weight[b]) * 1.1).min(MAX_GAIN);
            } else if got > 2.5 * target[b] && gain[b] > MIN_GAIN {
                // The photo already leans this bit's way: spend less on it.
                done = false;
                gain[b] = (gain[b] * 0.6).max(MIN_GAIN);
            }
        }
        if done {
            break;
        }
    }
}

/// `img = orig + delta` with the grid delta smoothly (bilinearly) stretched to full size.
fn add_upsampled(img: &mut Image, orig: &[[f32; 3]], delta: &[f32]) {
    let (w, h) = (img.width, img.height);
    let (fx, fy) = (N as f32 / w as f32, N as f32 / h as f32);
    img.data.par_chunks_mut(w).enumerate().for_each(|(y, row)| {
        let gy = ((y as f32 + 0.5) * fy - 0.5).clamp(0.0, (N - 1) as f32);
        let (y0, ty) = (gy.floor() as usize, gy.fract());
        let y1 = (y0 + 1).min(N - 1);
        for (x, px) in row.iter_mut().enumerate() {
            let gx = ((x as f32 + 0.5) * fx - 0.5).clamp(0.0, (N - 1) as f32);
            let (x0, tx) = (gx.floor() as usize, gx.fract());
            let x1 = (x0 + 1).min(N - 1);
            let top = delta[y0 * N + x0] * (1.0 - tx) + delta[y0 * N + x1] * tx;
            let bot = delta[y1 * N + x0] * (1.0 - tx) + delta[y1 * N + x1] * tx;
            let d = top * (1.0 - ty) + bot * ty;
            *px = orig[y * w + x].map(|v| (v + d).clamp(0.0, 1.0));
        }
    });
}

/// Read the hidden text, or None when the photo carries no ACG mark (or it was cropped/destroyed).
pub fn read(img: &Image) -> Option<String> {
    if img.width < N / 2 || img.height < N / 2 {
        return None;
    }
    let c = correlate(img, &key());
    let mut b = [0u8; BYTES];
    for (i, v) in c.iter().enumerate() {
        if *v > 0.0 {
            b[i / 8] |= 1 << (7 - i % 8);
        }
    }
    // Heavy recompression can flip a bit or two: retry with the least certain bits flipped
    // (the CRC still rejects wrong guesses; ~1e-6 false-read odds over these tries).
    let mut weak: Vec<usize> = (0..BITS).collect();
    weak.sort_by(|&a, &b| c[a].abs().total_cmp(&c[b].abs()));
    weak.truncate(12);
    let flip = |b: &mut [u8; BYTES], i: usize| b[i / 8] ^= 1 << (7 - i % 8);
    if let Some(t) = unpack(&b) {
        return Some(t);
    }
    for (n, &i) in weak.iter().enumerate() {
        flip(&mut b, i);
        if let Some(t) = unpack(&b) {
            return Some(t);
        }
        for &j in &weak[n + 1..] {
            flip(&mut b, j);
            if let Some(t) = unpack(&b) {
                return Some(t);
            }
            flip(&mut b, j);
        }
        flip(&mut b, i);
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A photo-like test image: gradients plus texture.
    fn scene(w: usize, h: usize) -> Image {
        let data = (0..w * h)
            .map(|i| {
                let (x, y) = ((i % w) as f32 / w as f32, (i / w) as f32 / h as f32);
                let t = ((x * 37.0).sin() * (y * 23.0).cos() * 0.15) + ((x * 300.0 + y * 170.0).sin() * 0.03);
                [0.3 + 0.4 * y + t, 0.5 + t * 0.5, 0.7 - 0.4 * x + t].map(|v: f32| v.clamp(0.0, 1.0))
            })
            .collect();
        Image { width: w, height: h, data }
    }

    #[test]
    fn roundtrip_survives_resize() {
        let mut img = scene(1600, 1000);
        let before = img.data.clone();
        embed(&mut img, "@my_insta · me@mail.com");
        assert_eq!(read(&img).as_deref(), Some("@my_insta · me@mail.com"));
        let mse: f32 = img.data.iter().zip(&before).map(|(a, b)| (0..3).map(|k| (a[k] - b[k]).powi(2)).sum::<f32>() / 3.0).sum::<f32>() / before.len() as f32;
        let psnr = -10.0 * mse.log10();
        assert!(psnr > 40.0, "psnr {psnr}");
        // Shrink to 800×500 (an SNS upload) and read again.
        let buf = image::Rgb32FImage::from_raw(1600, 1000, img.data.iter().flatten().copied().collect()).unwrap();
        let small = image::imageops::resize(&buf, 800, 500, image::imageops::FilterType::Lanczos3);
        let small = Image { width: 800, height: 500, data: small.as_raw().chunks(3).map(|p| [p[0], p[1], p[2]]).collect() };
        assert_eq!(read(&small).as_deref(), Some("@my_insta · me@mail.com"));
        assert_eq!(read(&scene(1600, 1000)), None);
    }

    #[test]
    fn long_text_is_cut_on_a_char_boundary() {
        let b = pack(&"가".repeat(30));
        assert_eq!(unpack(&b).unwrap(), "가".repeat(MAX_TEXT / 3));
    }
}

/// Debug: bits that read wrong and the weakest margins (for tuning on real photos).
#[doc(hidden)]
pub fn errors(img: &Image, text: &str) -> (usize, f32) {
    let k = key();
    let bytes = pack(text);
    let c = correlate(img, &k);
    let mut bad = 0;
    let mut min = f32::MAX;
    for (i, v) in c.iter().enumerate() {
        let s = if bytes[i / 8] >> (7 - i % 8) & 1 == 1 { 1.0 } else { -1.0 };
        if v * s <= 0.0 { bad += 1 }
        min = min.min(v * s);
    }
    (bad, min)
}
