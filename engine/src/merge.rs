//! Merge several photos into one (like Lightroom's Photo Merge):
//! - HDR: bracketed exposures of the same scene -> one photo with the highlights of the dark
//!   frames and the shadows of the bright ones.
//! - Panorama: overlapping frames taken while turning -> one wide (or tall) photo.
//! Plain image math, no AI model. Frames are aligned by shifting (handheld HDR, panning).

use anyhow::{bail, Result};
use rayon::prelude::*;

use crate::color::*;
use crate::pipeline::{blur, Image};

/// Exposure-invariant bitmap (Ward's median threshold bitmap) + "not near the median" mask.
fn mtb(img: &Image) -> (Vec<bool>, Vec<bool>) {
    let y: Vec<f32> = img.data.iter().map(|&c| luma(c)).collect();
    let mut s = y.clone();
    let k = s.len() / 2;
    s.select_nth_unstable_by(k, f32::total_cmp);
    let m = s[k];
    (y.iter().map(|&v| v > m).collect(), y.iter().map(|&v| (v - m).abs() > m * 0.08 + 1e-4).collect())
}

/// Shift (dx, dy) in pixels of `img` that lines it up with `reference` (same size).
fn align_shift(reference: &Image, img: &Image) -> (i32, i32) {
    let mut levels = vec![(reference.clone(), img.clone())];
    while levels.last().unwrap().0.width.min(levels.last().unwrap().0.height) > 96 {
        let (a, b) = levels.last().unwrap();
        let s = a.width.max(a.height) / 2;
        levels.push((a.downscale(s), b.downscale(s)));
    }
    let (mut dx, mut dy) = (0i32, 0i32);
    for (a, b) in levels.iter().rev() {
        dx *= 2;
        dy *= 2;
        let (ta, ea) = mtb(a);
        let (tb, eb) = mtb(b);
        let (w, h) = (a.width as i32, a.height as i32);
        let mut best = (u64::MAX, dx, dy);
        for oy in -1..=1 {
            for ox in -1..=1 {
                let (sx, sy) = (dx + ox, dy + oy);
                let mut err = 0u64;
                for y in 0..h {
                    let yy = y + sy;
                    if yy < 0 || yy >= h {
                        continue;
                    }
                    for x in 0..w {
                        let xx = x + sx;
                        if xx < 0 || xx >= w {
                            continue;
                        }
                        let (i, j) = ((y * w + x) as usize, (yy * w + xx) as usize);
                        if ta[i] != tb[j] && ea[i] && eb[j] {
                            err += 1;
                        }
                    }
                }
                if err < best.0 {
                    best = (err, sx, sy);
                }
            }
        }
        (dx, dy) = (best.1, best.2);
    }
    (dx, dy)
}

fn shifted(img: &Image, dx: i32, dy: i32) -> Image {
    let (w, h) = (img.width as i32, img.height as i32);
    let mut out = Image::new(img.width, img.height);
    out.data.par_chunks_mut(img.width).enumerate().for_each(|(y, row)| {
        let yy = (y as i32 + dy).clamp(0, h - 1);
        for (x, p) in row.iter_mut().enumerate() {
            *p = img.data[(yy * w + (x as i32 + dx).clamp(0, w - 1)) as usize];
        }
    });
    out
}

/// HDR merge of linear frames (same size). Result is linear, in the brightness of the
/// middle frame (may go above 1).
pub fn hdr(frames: &[Image]) -> Result<Image> {
    if frames.len() < 2 {
        bail!("사진을 2장 이상 골라 주세요");
    }
    let (w, h) = (frames[0].width, frames[0].height);
    if frames.iter().any(|f| f.width != w || f.height != h) {
        bail!("HDR은 크기가 같은 사진끼리만 합칠 수 있어요 (같은 자리에서 노출만 바꿔 찍은 사진)");
    }
    let mean = |f: &Image| f.data.iter().map(|&c| luma(c)).sum::<f32>() / f.data.len() as f32;
    let mut order: Vec<usize> = (0..frames.len()).collect();
    order.sort_by(|&a, &b| mean(&frames[a]).total_cmp(&mean(&frames[b])));
    let r = order[order.len() / 2];
    let small_ref = frames[r].downscale(1200);
    let aligned: Vec<Image> = frames
        .iter()
        .enumerate()
        .map(|(i, f)| {
            if i == r {
                return f.clone();
            }
            let (dx, dy) = align_shift(&small_ref, &f.downscale(1200));
            let k = w as f32 / small_ref.width as f32;
            shifted(f, (dx as f32 * k).round() as i32, (dy as f32 * k).round() as i32)
        })
        .collect();
    // Exposure ratio to the reference from pixels well exposed in both.
    let gains: Vec<f32> = aligned
        .iter()
        .map(|f| {
            let mut q: Vec<f32> = f
                .data
                .iter()
                .zip(&aligned[r].data)
                .step_by(7)
                .filter_map(|(a, b)| {
                    let (la, lb) = (luma(*a), luma(*b));
                    (la > 0.03 && la < 0.7 && lb > 0.03 && lb < 0.7).then(|| lb / la)
                })
                .collect();
            if q.len() < 50 {
                return 1.0;
            }
            let k = q.len() / 2;
            q.select_nth_unstable_by(k, f32::total_cmp);
            q[k]
        })
        .collect();
    // Ghosts: where a frame disagrees with the reference (something moved), trust only the
    // reference there. Judged where both are well exposed; spread a little so edges go too.
    let usable = |c: Rgb| {
        let v = c[0].max(c[1]).max(c[2]);
        v > 0.01 && v < 0.9
    };
    let trust: Vec<Vec<f32>> = aligned
        .iter()
        .zip(&gains)
        .enumerate()
        .map(|(fi, (f, &g))| {
            if fi == r {
                return vec![1.0; w * h];
            }
            let ghost: Vec<f32> = (0..w * h)
                .into_par_iter()
                .map(|i| {
                    let (a, b) = (f.data[i], aligned[r].data[i]);
                    if !usable(a) || !usable(b) {
                        return 0.0;
                    }
                    let d = ((luma(a) * g + 1e-3).ln() - (luma(b) + 1e-3).ln()).abs();
                    smoothstep(0.25, 0.5, d)
                })
                .collect();
            let spread = blur(&ghost, w, h, (w.max(h) / 300).max(2));
            spread.into_iter().map(|v| 1.0 - smoothstep(0.08, 0.3, v)).collect()
        })
        .collect();
    let mut out = Image::new(w, h);
    out.data.par_iter_mut().enumerate().for_each(|(i, o)| {
        let (mut acc, mut wsum) = ([0.0f32; 3], 0.0f32);
        let mut fallback = (f32::MAX, [0.0f32; 3]);
        for (fi, (f, &g)) in aligned.iter().zip(&gains).enumerate() {
            let c = f.data[i];
            let v = linear_to_srgb(c[0].max(c[1]).max(c[2]).clamp(0.0, 1.0));
            // Hat weight: trust mid-tones, not clipped highlights or noisy shadows.
            let wt = (1.0 - (2.0 * v - 1.0).abs()).powi(2) * smoothstep(0.02, 0.1, v) * (1.0 - smoothstep(0.92, 0.985, v)) * trust[fi][i];
            for k in 0..3 {
                acc[k] += c[k] * g * wt;
            }
            wsum += wt;
            let d = (v - 0.5).abs();
            if d < fallback.0 {
                fallback = (d, c.map(|x| x * g));
            }
        }
        *o = if wsum > 1e-4 { acc.map(|a| a / wsum) } else { fallback.1 };
    });
    Ok(out)
}

/// Cylindrical projection so frames taken while turning line up by shifting. `half` = half
/// the view angle along the turning direction, in degrees.
fn cylinder(img: &Image, horizontal: bool, half: f32) -> Image {
    let (w, h) = (img.width as f32, img.height as f32);
    let span = if horizontal { w } else { h };
    let f = span * 0.5 / (half.to_radians()).tan();
    let mut out = Image::new(img.width, img.height);
    out.data.par_chunks_mut(img.width).enumerate().for_each(|(y, row)| {
        for (x, p) in row.iter_mut().enumerate() {
            let (cx, cy) = (x as f32 + 0.5 - w * 0.5, y as f32 + 0.5 - h * 0.5);
            let (sx, sy) = if horizontal {
                let t = cx / f;
                (f * t.tan(), cy / t.cos())
            } else {
                let t = cy / f;
                (cx / t.cos(), f * t.tan())
            };
            let (sx, sy) = (sx + w * 0.5 - 0.5, sy + h * 0.5 - 0.5);
            *p = if sx < 0.0 || sy < 0.0 || sx > w - 1.0 || sy > h - 1.0 { [f32::NAN; 3] } else { img.data[sy.round() as usize * img.width + sx.round() as usize] };
        }
    });
    out
}

/// Zero-mean normalized cross-correlation: textured parts decide, flat sky doesn't.
#[derive(Default)]
struct Zncc {
    n: f64,
    a: f64,
    b: f64,
    aa: f64,
    bb: f64,
    ab: f64,
}

impl Zncc {
    fn add(&mut self, a: f32, b: f32) {
        let (a, b) = (a as f64, b as f64);
        self.n += 1.0;
        self.a += a;
        self.b += b;
        self.aa += a * a;
        self.bb += b * b;
        self.ab += a * b;
    }

    /// Lower is better (negative correlation); MAX when too few samples.
    fn score(&self, min_n: u32) -> f32 {
        if self.n < min_n as f64 {
            return f32::MAX;
        }
        let n = self.n;
        let va = self.aa / n - (self.a / n).powi(2);
        let vb = self.bb / n - (self.b / n).powi(2);
        if va <= 1e-12 || vb <= 1e-12 {
            return f32::MAX;
        }
        -(((self.ab / n - self.a * self.b / (n * n)) / (va * vb).sqrt()) as f32)
    }
}

/// Best shift of `b` relative to `a` (b's origin in a's coords) on small gradient images.
fn pano_shift(a: &[f32], b: &[f32], w: usize, h: usize) -> (i32, i32) {
    let min_overlap = (w.min(h) as i32 / 8).max(4);
    let (rx, ry) = (w as i32 * 9 / 10, h as i32 * 9 / 10);
    let cands: Vec<(i32, i32)> = (-ry..=ry).flat_map(|dy| (-rx..=rx).map(move |dx| (dx, dy))).collect();
    let best = cands
        .par_iter()
        .map(|&(dx, dy)| {
            let (ox, oy) = (w as i32 - dx.abs(), h as i32 - dy.abs());
            if ox < min_overlap || oy < min_overlap || (ox as usize * oy as usize) < w * h / 10 {
                return (f32::MAX, dx, dy);
            }
            let mut z = Zncc::default();
            for y in (0..h as i32).step_by(2) {
                let yb = y - dy;
                if yb < 0 || yb >= h as i32 {
                    continue;
                }
                for x in (0..w as i32).step_by(2) {
                    let xb = x - dx;
                    if xb < 0 || xb >= w as i32 {
                        continue;
                    }
                    let (va, vb) = (a[y as usize * w + x as usize], b[yb as usize * w + xb as usize]);
                    if va.is_nan() || vb.is_nan() {
                        continue;
                    }
                    z.add(va, vb);
                }
            }
            (z.score(20), dx, dy)
        })
        .min_by(|a, b| a.0.total_cmp(&b.0))
        .unwrap_or((0.0, 0, 0));
    (best.1, best.2)
}

fn gradient(img: &Image) -> Vec<f32> {
    let (w, h) = (img.width, img.height);
    let y: Vec<f32> = img.data.iter().map(|c| if c[0].is_nan() { f32::NAN } else { (luma(*c).max(0.0) + 0.01).ln() }).collect();
    let b = blur(&y.iter().map(|v| if v.is_nan() { 0.0 } else { *v }).collect::<Vec<_>>(), w, h, 1);
    (0..w * h)
        .map(|i| {
            let (x, yy) = (i % w, i / w);
            if x < 3 || yy < 3 || x + 3 >= w || yy + 3 >= h {
                return f32::NAN;
            }
            // Skip pixels near the empty border too: its blurred edge is the same in every
            // projected frame and would pull the match to "no shift".
            for dy in 0..=6 {
                for dx in 0..=6 {
                    if y[(yy + dy - 3) * w + x + dx - 3].is_nan() {
                        return f32::NAN;
                    }
                }
            }
            (b[i + 1] - b[i]).abs() + (b[i + w] - b[i]).abs()
        })
        .collect()
}

/// Panorama of linear frames in shooting order. Frames are reduced to at most 3000 px on
/// the long side (shortcut: memory/speed; full resolution would need tiled blending).
///
/// `focal35` = 35 mm-equivalent focal length from the photo's EXIF (None: assume ~28 mm).
pub fn panorama(frames: &[Image], focal35: Option<f32>) -> Result<Image> {
    if frames.len() < 2 {
        bail!("사진을 2장 이상 골라 주세요");
    }
    let frames: Vec<Image> = frames.iter().map(|f| f.downscale(3000)).collect();
    let (w, h) = (frames[0].width, frames[0].height);
    if frames.iter().any(|f| f.width != w || f.height != h) {
        bail!("파노라마는 같은 카메라·같은 방향으로 찍은 사진끼리 합칠 수 있어요");
    }
    // Direction from the first pair on small images, then cylinder-project every frame.
    let side = 160usize;
    let small = |img: &Image| img.downscale(side);
    let s0 = small(&frames[0]);
    let s1 = small(&frames[1]);
    let (dx, dy) = pano_shift(&gradient(&s0), &gradient(&s1), s0.width, s0.height);
    let horizontal = dx.abs() >= dy.abs();
    // Half view angle along the turning direction (36x24 mm frame, long side = 36 mm).
    let f35 = focal35.filter(|f| (8.0..=600.0).contains(f)).unwrap_or(28.0);
    let span_mm = 36.0 * (if horizontal { w } else { h }) as f32 / w.max(h) as f32;
    let half = (span_mm * 0.5 / f35).atan().to_degrees();
    let warped: Vec<Image> = frames.par_iter().map(|f| cylinder(f, horizontal, half)).collect();
    let mut pos = vec![(0i32, 0i32)];
    for i in 1..warped.len() {
        let (a, b) = (small(&warped[i - 1]), small(&warped[i]));
        let (dx, dy) = pano_shift(&gradient(&a), &gradient(&b), a.width, a.height);
        // Refine at 800 px, then at full size, around the coarse guess.
        let (ma, mb) = (warped[i - 1].downscale(800), warped[i].downscale(800));
        let k1 = ma.width as f32 / a.width as f32;
        let (mx, my) = refine(&ma, &mb, (dx as f32 * k1).round() as i32, (dy as f32 * k1).round() as i32, k1.ceil() as i32 + 1);
        let k2 = w as f32 / ma.width as f32;
        let (rx, ry) = refine(&warped[i - 1], &warped[i], (mx as f32 * k2).round() as i32, (my as f32 * k2).round() as i32, k2.ceil() as i32 + 1);
        let p = pos[i - 1];
        pos.push((p.0 + rx, p.1 + ry));
    }
    // Exposure match each frame to the previous one in their overlap.
    let mut gain = vec![1.0f32];
    for i in 1..warped.len() {
        let (ox, oy) = (pos[i].0 - pos[i - 1].0, pos[i].1 - pos[i - 1].1);
        let (mut sa, mut sb) = (0.0f64, 0.0f64);
        for y in (0..h as i32).step_by(4) {
            for x in (0..w as i32).step_by(4) {
                let (xb, yb) = (x - ox, y - oy);
                if xb < 0 || yb < 0 || xb >= w as i32 || yb >= h as i32 {
                    continue;
                }
                let (a, b) = (warped[i - 1].data[(y as usize) * w + x as usize], warped[i].data[yb as usize * w + xb as usize]);
                if a[0].is_nan() || b[0].is_nan() {
                    continue;
                }
                sa += luma(a) as f64;
                sb += luma(b) as f64;
            }
        }
        let g = if sb > 1e-6 { (sa / sb) as f32 } else { 1.0 };
        gain.push(gain[i - 1] * g.clamp(0.5, 2.0));
    }
    // Canvas: cropped to the band every frame covers (no empty corners).
    let (x0, x1) = (pos.iter().map(|p| p.0).min().unwrap(), pos.iter().map(|p| p.0).max().unwrap() + w as i32);
    let (y0, y1) = (pos.iter().map(|p| p.1).min().unwrap(), pos.iter().map(|p| p.1).max().unwrap() + h as i32);
    // Empty margins of the cylinder projection: the ends of the turning axis (atan squeeze)
    // and the bulge across it.
    let squeeze = |span: f32| {
        let f = span * 0.5 / half.to_radians().tan();
        (span * 0.5 - f * (span * 0.5 / f).atan()) as i32 + 2
    };
    let bulge = |span: f32| (span * 0.5 * (1.0 - half.to_radians().cos())) as i32 + 2;
    let (cy0, cy1, cx0, cx1) = if horizontal {
        let m = bulge(h as f32);
        let e = squeeze(w as f32);
        (pos.iter().map(|p| p.1).max().unwrap() + m, pos.iter().map(|p| p.1).min().unwrap() + h as i32 - m, x0 + e, x1 - e)
    } else {
        let m = bulge(w as f32);
        let e = squeeze(h as f32);
        (y0 + e, y1 - e, pos.iter().map(|p| p.0).max().unwrap() + m, pos.iter().map(|p| p.0).min().unwrap() + w as i32 - m)
    };
    if cx1 - cx0 < 16 || cy1 - cy0 < 16 {
        bail!("겹치는 부분을 찾지 못했어요. 사진끼리 3분의 1 정도 겹치게 찍어 주세요");
    }
    let (ow, oh) = ((cx1 - cx0) as usize, (cy1 - cy0) as usize);
    let mut out = Image::new(ow, oh);
    let mut sharp_img = vec![[0.0f32; 3]; ow * oh];
    out.data.par_chunks_mut(ow).zip(sharp_img.par_chunks_mut(ow)).enumerate().for_each(|(y, (row, srow))| {
        for (x, o) in row.iter_mut().enumerate() {
            let (gx, gy) = (x as i32 + cx0, y as i32 + cy0);
            let (mut acc, mut ws) = ([0.0f32; 3], 0.0f32);
            let mut sharp = (-1.0f32, [0.0f32; 3]);
            for (i, f) in warped.iter().enumerate() {
                let (lx, ly) = (gx - pos[i].0, gy - pos[i].1);
                if lx < 0 || ly < 0 || lx >= w as i32 || ly >= h as i32 {
                    continue;
                }
                let c = f.data[ly as usize * w + lx as usize];
                if c[0].is_nan() {
                    continue;
                }
                // Feather: weight grows toward the frame's middle.
                let e = (lx.min(w as i32 - 1 - lx).min(ly.min(h as i32 - 1 - ly)) as f32 + 1.0).powi(2);
                for k in 0..3 {
                    acc[k] += c[k] * gain[i] * e;
                }
                ws += e;
                if e > sharp.0 {
                    sharp = (e, c.map(|v| v * gain[i]));
                }
            }
            // Store the blend and the most central frame side by side (split below).
            *o = if ws > 0.0 { acc.map(|a| a / ws) } else { [0.0; 3] };
            srow[x] = sharp.1;
        }
    });
    // Two-band blend: soft colors from the blend (no visible exposure seams), fine detail
    // only from the most central frame (no doubled edges where frames disagree slightly).
    let r = (oh.min(ow) / 40).max(2);
    for k in 0..3 {
        let soft: Vec<f32> = out.data.iter().map(|c| c[k]).collect();
        let det: Vec<f32> = sharp_img.iter().map(|c| c[k]).collect();
        let (soft_lo, det_lo) = (blur(&soft, ow, oh, r), blur(&det, ow, oh, r));
        for i in 0..ow * oh {
            out.data[i][k] = (soft_lo[i] + det[i] - det_lo[i]).max(0.0);
        }
    }
    Ok(out)
}

/// Search ±`r` px around (gx, gy) at full size on a sparse grid of gradient pixels.
fn refine(a: &Image, b: &Image, gx: i32, gy: i32, r: i32) -> (i32, i32) {
    let (w, h) = (a.width as i32, a.height as i32);
    let (ga, gb) = (gradient(a), gradient(b));
    let cands: Vec<(i32, i32)> = (gy - r..=gy + r).flat_map(|dy| (gx - r..=gx + r).map(move |dx| (dx, dy))).collect();
    let best = cands
        .par_iter()
        .map(|&(dx, dy)| {
            let mut z = Zncc::default();
            for y in (0..h).step_by(3) {
                for x in (0..w).step_by(3) {
                    let (xb, yb) = (x - dx, y - dy);
                    if xb < 0 || yb < 0 || xb >= w || yb >= h {
                        continue;
                    }
                    let (va, vb) = (ga[(y * w + x) as usize], gb[(yb * w + xb) as usize]);
                    if va.is_nan() || vb.is_nan() {
                        continue;
                    }
                    z.add(va, vb);
                }
            }
            (z.score(100), dx, dy)
        })
        .min_by(|a, b| a.0.total_cmp(&b.0))
        .unwrap_or((0.0, gx, gy));
    (best.1, best.2)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scene(w: usize, h: usize) -> Image {
        let mut img = Image::new(w, h);
        for (i, p) in img.data.iter_mut().enumerate() {
            let (x, y) = ((i % w) as f32, (i / w) as f32);
            // Non-repeating texture so a shift has one right answer.
            let t = (x * 0.07).sin() * (y * 0.05).cos() * 0.5 + (x * 0.013 + y * 0.021).sin() * 0.3 + (x * x * 0.0003 + y * 0.002 * x).sin() * 0.2;
            let v = 0.02 + 0.5 * (0.5 + 0.5 * t) + if x > w as f32 * 0.6 { 2.0 } else { 0.0 };
            *p = [v; 3];
        }
        img
    }

    #[test]
    fn hdr_keeps_highlights_and_aligns() {
        let real = scene(240, 160);
        let expose = |s: f32, dx: i32| {
            let mut f = shifted(&real, dx, 0);
            for p in f.data.iter_mut() {
                *p = p.map(|v| (v * s).min(1.0));
            }
            f
        };
        let out = hdr(&[expose(0.25, 0), expose(1.0, 3), expose(4.0, -2)]).unwrap();
        // Bright region (true 2.0+) comes back above 1 instead of clipping.
        let v = out.data[80 * 240 + 200][0];
        assert!(v > 1.5, "highlight {v}");
    }

    #[test]
    fn hdr_removes_ghosts() {
        let real = scene(240, 160);
        let mut frames: Vec<Image> = [0.5f32, 1.0, 2.0]
            .iter()
            .map(|&s| Image { width: 240, height: 160, data: real.data.iter().map(|p| p.map(|v| (v * s).min(1.0))).collect() })
            .collect();
        // Someone walks through the dark frame: a block that isn't in the others.
        for y in 40..80 {
            for x in 20..60 {
                frames[0].data[y * 240 + x] = [0.02, 0.02, 0.02];
            }
        }
        let out = hdr(&frames).unwrap();
        let (got, want) = (out.data[60 * 240 + 40][0], real.data[60 * 240 + 40][0]);
        assert!((got - want).abs() < want * 0.15 + 0.01, "ghost left: {got} vs {want}");
    }

    #[test]
    fn panorama_finds_overlap() {
        let wide = scene(600, 200);
        let crop = |x0: usize| {
            let mut f = Image::new(300, 200);
            for y in 0..200 {
                f.data[y * 300..(y + 1) * 300].copy_from_slice(&wide.data[y * 600 + x0..y * 600 + x0 + 300]);
            }
            f
        };
        let out = panorama(&[crop(0), crop(150), crop(300)], None).unwrap();
        assert!(out.width > 500, "width {}", out.width);
    }
}
