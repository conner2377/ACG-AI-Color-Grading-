//! AI erase: remove what the user painted over and fill it in naturally.
//!
//! Unlike every other tool this one creates pixels, so it is kept apart and stays
//! non-destructive: a layer stores only the brush strokes, and the filled patch is cached
//! per session (recomputed when the photo is reopened). Pixels outside the brushed area
//! are never changed. The fill is made at native resolution when the area is small
//! (a 512² crop around it), otherwise on a downscaled crop that is upscaled back with the
//! seam color matched and the surrounding grain/noise added again.

use rayon::prelude::*;
use serde::{Deserialize, Serialize};

use crate::color::*;
use crate::mask::{boxed, Brush, Gray, Stroke};
use crate::pipeline::{blur, Image};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct EraseLayer {
    pub id: String,
    /// Brush strokes in normalized original-photo coordinates.
    pub strokes: Vec<Stroke>,
    #[serde(default)]
    pub hidden: bool,
    /// "Find the object" mode: the strokes only point at it; the AI selection of the main
    /// thing inside this box (normalized photo coords) is what gets erased.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub object: Option<[f32; 4]>,
    /// Tap-to-select mode: what the selection model outlines at these points (normalized
    /// photo coords + label 1 = this / 0 = not this) is what gets erased.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub points: Vec<[f32; 3]>,
    /// Clone / heal brush: copy from this offset (normalized photo coords, added to the
    /// painted point) instead of the AI fill. `heal` also matches color and light to the
    /// surroundings (Lightroom's Heal); without it the copy is exact (Clone).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<[f32; 2]>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub heal: bool,
    /// "Show another result" for the AI fill (0..=2): other context size and a mirrored
    /// pass give the model a different take, like a generative tool's variations.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub variant: u8,
}

fn is_zero(v: &u8) -> bool {
    *v == 0
}

/// A filled area at full resolution (linear light) with its soft coverage.
#[derive(Clone, Debug)]
pub struct Patch {
    pub x: usize,
    pub y: usize,
    pub w: usize,
    pub h: usize,
    pub rgb: Vec<Rgb>,
    pub alpha: Vec<f32>,
}

impl Patch {
    /// Blend onto `img`, which may be a downscaled copy of the `full`-sized photo.
    pub fn composite(&self, img: &mut Image, full: (usize, usize)) {
        let s = img.width as f32 / full.0.max(1) as f32;
        let iw = img.width;
        let tx0 = (self.x as f32 * s).floor() as usize;
        let ty0 = (self.y as f32 * s).floor() as usize;
        let tx1 = (((self.x + self.w) as f32 * s).ceil() as usize).min(img.width);
        let ty1 = (((self.y + self.h) as f32 * s).ceil() as usize).min(img.height);
        for ty in ty0..ty1 {
            for tx in tx0..tx1 {
                // Full-res block covered by this target pixel.
                let fx0 = (tx as f32 / s) as usize;
                let fy0 = (ty as f32 / s) as usize;
                let fx1 = (((tx + 1) as f32 / s) as usize).max(fx0 + 1);
                let fy1 = (((ty + 1) as f32 / s) as usize).max(fy0 + 1);
                let n = ((fx1 - fx0) * (fy1 - fy0)) as f32;
                let (mut a, mut c) = (0.0f32, [0.0f32; 3]);
                for fy in fy0.max(self.y)..fy1.min(self.y + self.h) {
                    for fx in fx0.max(self.x)..fx1.min(self.x + self.w) {
                        let i = (fy - self.y) * self.w + (fx - self.x);
                        let al = self.alpha[i];
                        a += al;
                        for k in 0..3 {
                            c[k] += self.rgb[i][k] * al;
                        }
                    }
                }
                if a > 0.0 {
                    let p = &mut img.data[ty * iw + tx];
                    let keep = 1.0 - a / n;
                    for k in 0..3 {
                        p[k] = p[k] * keep + c[k] / n;
                    }
                }
            }
        }
    }
}

const S: usize = 512;

/// Fill the brushed area of `full` (linear), or with `object` (box, selection inside it) the
/// selected object. `inpaint` is the model (512² display image, mask 1 = fill) so tests
/// can plug in a stand-in. Returns None when nothing is painted.
pub fn compute(
    full: &Image,
    strokes: &[Stroke],
    object: Option<(&[f32; 4], &Gray)>,
    inpaint: &dyn Fn(&[Rgb], &[f32]) -> anyhow::Result<Vec<Rgb>>,
) -> anyhow::Result<Option<Patch>> {
    compute_with(full, strokes, object, None, 0, inpaint)
}

/// [`compute`] with an optional clone source: (offset in normalized photo coords, heal).
pub fn compute_with(
    full: &Image,
    strokes: &[Stroke],
    object: Option<(&[f32; 4], &Gray)>,
    source: Option<([f32; 2], bool)>,
    variant: u8,
    inpaint: &dyn Fn(&[Rgb], &[f32]) -> anyhow::Result<Vec<Rgb>>,
) -> anyhow::Result<Option<Patch>> {
    let (ctx, grow, mirror) = match variant % 3 {
        1 => (2.8, 2, true),
        2 => (1.35, 1, true),
        _ => (1.8, 1, false),
    };
    let (fw, fh) = (full.width, full.height);
    let l = fw.max(fh) as f32;
    let aspect = (fw as f32 / l, fh as f32 / l);
    let brush = Brush::new(strokes, aspect);
    // Coverage at a point in long-side units; generous on the object's soft rim.
    let cover = |x: f32, y: f32| match object {
        Some((b, g)) => smoothstep(0.15, 0.45, boxed(b, g, x / aspect.0, y / aspect.1)),
        None => brush.at(x, y),
    };
    let bb = match object {
        Some((b, _)) => [b[0] * aspect.0, b[1] * aspect.1, b[2] * aspect.0, b[3] * aspect.1],
        None => match brush.bounds() {
            Some(bb) => bb,
            None => return Ok(None),
        },
    };
    // Soft brush coverage over its bounding box (pixels).
    let bx0 = ((bb[0] * l).floor().max(0.0) as usize).min(fw - 1);
    let by0 = ((bb[1] * l).floor().max(0.0) as usize).min(fh - 1);
    let bx1 = ((bb[2] * l).ceil() as usize).clamp(bx0 + 1, fw);
    let by1 = ((bb[3] * l).ceil() as usize).clamp(by0 + 1, fh);
    let (bw, bh) = (bx1 - bx0, by1 - by0);
    let soft: Vec<f32> = (0..bw * bh)
        .into_par_iter()
        .map(|i| cover((bx0 + i % bw) as f32 / l + 0.5 / l, (by0 + i / bw) as f32 / l + 0.5 / l))
        .collect();
    // Tight box of what is actually painted.
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
    for (i, &v) in soft.iter().enumerate() {
        if v > 0.0 {
            let (x, y) = (bx0 + i % bw, by0 + i / bw);
            x0 = x0.min(x);
            y0 = y0.min(y);
            x1 = x1.max(x + 1);
            y1 = y1.max(y + 1);
        }
    }
    if x1 == 0 {
        return Ok(None);
    }
    // Context crop around it: at least 512² (native resolution when the area is small).
    let dil = ((l / 600.0) as usize).max(3) * grow;
    let side = (x1 - x0).max(y1 - y0) + 2 * dil;
    let c = ((side as f32 * ctx) as usize).max(S);
    let (cw, ch) = (c.min(fw), c.min(fh));
    let cx0 = ((x0 + x1) / 2).saturating_sub(cw / 2).min(fw - cw);
    let cy0 = ((y0 + y1) / 2).saturating_sub(ch / 2).min(fh - ch);
    // Fill mask in the crop: painted area grown a little so no object rim is left.
    let mut hard = vec![0.0f32; cw * ch];
    for y in y0..y1 {
        for x in x0..x1 {
            if soft[(y - by0) * bw + (x - bx0)] > 0.01 && x >= cx0 && x < cx0 + cw && y >= cy0 && y < cy0 + ch {
                hard[(y - cy0) * cw + (x - cx0)] = 1.0;
            }
        }
    }
    let grown = crate::local::box_mean(&hard, cw, ch, dil);
    let hard: Vec<f32> = grown.iter().map(|&v| if v > 1e-4 { 1.0 } else { 0.0 }).collect();

    let orig: Vec<Rgb> = (0..cw * ch).map(|i| full.data[(cy0 + i / cw) * fw + cx0 + i % cw].map(|v| linear_to_srgb(v.min(1.0)))).collect();
    let mut fill = if let Some((off, _)) = source {
        // Copy from the source spot (clamped to the photo).
        let (ox, oy) = ((off[0] * fw as f32).round() as isize, (off[1] * fh as f32).round() as isize);
        (0..cw * ch)
            .map(|i| {
                let sx = (cx0 as isize + (i % cw) as isize + ox).clamp(0, fw as isize - 1) as usize;
                let sy = (cy0 as isize + (i / cw) as isize + oy).clamp(0, fh as isize - 1) as usize;
                full.data[sy * fw + sx].map(|v| linear_to_srgb(v.min(1.0)))
            })
            .collect()
    } else {
        ai_fill(&orig, &hard, cw, ch, mirror, inpaint)?
    };
    let heal = source.is_none_or(|(_, h)| h);
    let rad = (side / 6).clamp(4, 200);
    let keep: Vec<f32> = hard.iter().map(|&v| 1.0 - v).collect();
    if heal {
        seam_match(&orig, &mut fill, &hard, &keep, cw, ch, rad);
    }
    if source.is_none() {
        grain_match(&orig, &mut fill, &hard, cw, ch, cx0, cy0);
    }
    finish_patch(full, &soft, &fill, (bx0, by0, bw), (x0, y0, x1, y1), (cx0, cy0, cw, ch))
}

fn ai_fill(
    orig: &[Rgb],
    hard: &[f32],
    cw: usize,
    ch: usize,
    mirror: bool,
    inpaint: &dyn Fn(&[Rgb], &[f32]) -> anyhow::Result<Vec<Rgb>>,
) -> anyhow::Result<Vec<Rgb>> {
    if mirror {
        // Fill the mirrored crop, then mirror the result back.
        let flip = |v: &[Rgb]| -> Vec<Rgb> { (0..cw * ch).map(|i| v[(i / cw) * cw + cw - 1 - i % cw]).collect() };
        let fh: Vec<f32> = (0..cw * ch).map(|i| hard[(i / cw) * cw + cw - 1 - i % cw]).collect();
        return Ok(flip(&ai_fill(&flip(orig), &fh, cw, ch, false, inpaint)?));
    }
    let crop = Image { width: cw, height: ch, data: orig.to_vec() };
    let scale = (S as f32 / cw.max(ch) as f32).min(1.0);
    let small = if scale < 1.0 { crop.downscale(S) } else { crop.clone() };
    let (rw, rh) = (small.width, small.height);
    let small_mask: Vec<f32> = if scale < 1.0 {
        let m = Image { width: cw, height: ch, data: hard.iter().map(|&v| [v, v, v]).collect() }.downscale(S);
        m.data.iter().map(|p| if p[0] > 0.0 { 1.0 } else { 0.0 }).collect()
    } else {
        hard.to_vec()
    };
    // Pad to 512² by repeating the edge.
    let mut inp = vec![[0.0f32; 3]; S * S];
    let mut msk = vec![0.0f32; S * S];
    for y in 0..S {
        for x in 0..S {
            let (sx, sy) = (x.min(rw - 1), y.min(rh - 1));
            inp[y * S + x] = small.data[sy * rw + sx];
            if x < rw && y < rh {
                msk[y * S + x] = small_mask[sy * rw + sx];
                if msk[y * S + x] > 0.0 {
                    inp[y * S + x] = [0.0; 3];
                }
            }
        }
    }
    let out = inpaint(&inp, &msk)?;
    let filled = Image { width: rw, height: rh, data: (0..rw * rh).map(|i| out[(i / rw) * S + i % rw]).collect() };
    if scale >= 1.0 {
        return Ok(filled.data);
    }
    // Big area: the fill was made small. With the detail model, enlarge it with real
    // texture instead of plain stretching (up to 4x sharper).
    if crate::ml::available(crate::ml::UPSCALE) {
        if let Ok(up) = crate::enhance::upscale_tiled(&filled, &crate::ml::upscale4) {
            return Ok(crate::ml::resize(&up, cw, ch).data);
        }
    }
    Ok(crate::ml::resize(&filled, cw, ch).data)
}

/// Seam match: carry the low-frequency difference from just outside the hole inside.
fn seam_match(orig: &[Rgb], fill: &mut [Rgb], hard: &[f32], keep: &[f32], cw: usize, ch: usize, rad: usize) {
    let wsum = blur(keep, cw, ch, rad);
    for k in 0..3 {
        let diff: Vec<f32> = (0..cw * ch).map(|i| (orig[i][k] - fill[i][k]) * keep[i]).collect();
        let d = blur(&diff, cw, ch, rad);
        for i in 0..cw * ch {
            if hard[i] > 0.0 {
                fill[i][k] += d[i] / wsum[i].max(1e-3);
            }
        }
    }
}

/// Grain match: put back the fine noise of the surroundings that the fill lacks.
fn grain_match(orig: &[Rgb], fill: &mut [Rgb], hard: &[f32], cw: usize, ch: usize, cx0: usize, cy0: usize) {
    let hp = |px: &[Rgb]| -> Vec<f32> {
        let lum: Vec<f32> = px.iter().map(|&c| luma(c)).collect();
        let b = blur(&lum, cw, ch, 1);
        lum.iter().zip(b.iter()).map(|(a, b)| a - b).collect()
    };
    // Robust noise level (median absolute deviation): edges and texture don't count as grain.
    let std_of = |v: &[f32], sel: &dyn Fn(usize) -> bool| {
        let mut a: Vec<f32> = v.iter().enumerate().filter(|(i, _)| sel(*i)).map(|(_, x)| x.abs()).collect();
        if a.is_empty() {
            return 0.0;
        }
        let k = a.len() / 2;
        a.select_nth_unstable_by(k, f32::total_cmp);
        a[k] * 1.4826
    };
    let ring = std_of(&hp(orig), &|i| hard[i] == 0.0);
    let inner = std_of(&hp(fill), &|i| hard[i] > 0.0);
    let extra = (ring * ring - inner * inner).max(0.0).sqrt();
    if extra > 1e-4 {
        for (i, p) in fill.iter_mut().enumerate() {
            if hard[i] > 0.0 {
                let (x, y) = ((cx0 + i % cw) as u32, (cy0 + i / cw) as u32);
                let n = (noise(x, y, 1) + noise(x, y, 2) + noise(x, y, 3) - 1.5) * 2.0 * extra;
                for v in p.iter_mut() {
                    *v += n;
                }
            }
        }
    }

}

/// Patch over the painted box, alpha = soft brush coverage.
fn finish_patch(
    full: &Image,
    soft: &[f32],
    fill: &[Rgb],
    (bx0, by0, bw): (usize, usize, usize),
    (x0, y0, x1, y1): (usize, usize, usize, usize),
    (cx0, cy0, cw, ch): (usize, usize, usize, usize),
) -> anyhow::Result<Option<Patch>> {
    let fw = full.width;
    let (pw, ph) = (x1 - x0, y1 - y0);
    let mut rgb = Vec::with_capacity(pw * ph);
    let mut alpha = Vec::with_capacity(pw * ph);
    for y in y0..y1 {
        for x in x0..x1 {
            let a = soft[(y - by0) * bw + (x - bx0)];
            let inside = x >= cx0 && x < cx0 + cw && y >= cy0 && y < cy0 + ch;
            if inside {
                let i = (y - cy0) * cw + (x - cx0);
                rgb.push(fill[i].map(|v| srgb_to_linear(v.clamp(0.0, 1.0))));
                alpha.push(a);
            } else {
                rgb.push(full.data[y * fw + x]);
                alpha.push(0.0);
            }
        }
    }
    Ok(Some(Patch { x: x0, y: y0, w: pw, h: ph, rgb, alpha }))
}

#[inline]
fn noise(x: u32, y: u32, k: u32) -> f32 {
    let mut h = x.wrapping_mul(0x8da6_b343) ^ y.wrapping_mul(0xd816_3841) ^ k.wrapping_mul(0x9e37_79b9);
    h ^= h >> 13;
    h = h.wrapping_mul(0x85eb_ca6b);
    h ^= h >> 16;
    (h & 0xffff) as f32 / 65535.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fills_only_inside_and_matches_surroundings() {
        // Grey photo with a red dot; a stand-in model that paints everything green.
        let (w, h) = (800, 600);
        let mut img = Image::new(w, h);
        img.data.fill([0.2, 0.2, 0.2]);
        for y in 290..310 {
            for x in 390..410 {
                img.data[y * w + x] = [0.9, 0.0, 0.0];
            }
        }
        let strokes = vec![Stroke { points: vec![[0.5, 0.5]], radius: 0.03, feather: 0.2, flow: 1.0, erase: false }];
        let green = |_: &[Rgb], _: &[f32]| Ok(vec![[0.0, 1.0, 0.0]; S * S]);
        let p = compute(&img, &strokes, None, &green).unwrap().unwrap();
        let mut out = img.clone();
        p.composite(&mut out, (w, h));
        // Seam matching pulls the wrong-colored fill back to the surrounding grey.
        let c = out.data[300 * w + 400];
        assert!((c[0] - 0.2).abs() < 0.08 && (c[1] - 0.2).abs() < 0.08, "{c:?}");
        // Far away nothing changed.
        assert_eq!(out.data[10 * w + 10], img.data[10 * w + 10]);
        // Downscaled preview composite also covers the dot.
        let mut small = img.downscale(200);
        p.composite(&mut small, (w, h));
        assert!(small.data[75 * 200 + 100][0] < 0.4);
    }

    #[test]
    fn clone_copies_exactly_and_heal_matches_light() {
        // Left half bright 0.8 with a dark dot, right half 0.4.
        let (w, h) = (200, 100);
        let mut img = Image::new(w, h);
        for (i, p) in img.data.iter_mut().enumerate() {
            *p = [if i % w < 100 { 0.8 } else { 0.4 }; 3];
        }
        img.data[50 * w + 50] = [0.0; 3];
        let dot = vec![Stroke { points: vec![[0.25, 0.5]], radius: 0.03, feather: 0.2, erase: false, flow: 1.0 }];
        let none = |_: &[Rgb], _: &[f32]| -> anyhow::Result<Vec<Rgb>> { panic!("no AI fill for clone") };
        // Clone from the right half: exact copy of 0.4.
        let p = compute_with(&img, &dot, None, Some(([0.5, 0.0], false)), 0, &none).unwrap().unwrap();
        let c = p.rgb[(50 - p.y) * p.w + (50 - p.x)][0];
        assert!((c - 0.4).abs() < 1e-3, "clone {c}");
        // Heal from the right half: the dot takes the surrounding 0.8 brightness.
        let p = compute_with(&img, &dot, None, Some(([0.5, 0.0], true)), 0, &none).unwrap().unwrap();
        let c = p.rgb[(50 - p.y) * p.w + (50 - p.x)][0];
        assert!((c - 0.8).abs() < 0.08, "heal {c}");
    }
}
