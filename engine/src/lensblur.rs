//! Lens blur (like Lightroom's Lens Blur): blur what is in front of / behind the focus
//! distance more the farther it is, using the AI depth map. Done in linear light so bright
//! spots bloom like real bokeh; in-focus pixels don't bleed into the blur (no halos).

use rayon::prelude::*;

use crate::color::*;
use crate::mask::Gray;
use crate::pipeline::{blur, Image};

/// Blur `out` (display-encoded) by depth. `map` takes an output pixel to normalized source
/// coordinates; `focus` is the nearness kept sharp (None = the subject's distance).
pub fn apply(
    out: &mut Image,
    amount: f32,
    focus: Option<f32>,
    depth: &Gray,
    subject: Option<&Gray>,
    map: &(dyn Fn(usize, usize) -> (f32, f32) + Sync),
) {
    let (w, h) = (out.width, out.height);
    let amount = amount.clamp(0.0, 1.0);
    if amount <= 0.0 || w < 8 || h < 8 {
        return;
    }
    let guide: Vec<f32> = out.data.par_iter().map(|&c| luma(c)).collect();
    let f = focus.unwrap_or_else(|| {
        let raw: Vec<f32> = (0..w * h).into_par_iter().map(|i| { let (u, v) = map(i % w, i / w); depth.sample(u, v) }).collect();
        auto_focus(&raw, subject, w, h, map)
    });
    // Circle of confusion 0..1 on the depth grid: sharp near the focus distance, growing
    // with the difference. Closing fills the thin "in focus" seam where a near object's
    // depth ramps down to the background, which would otherwise show as a sharp outline.
    let grid = Gray { w: depth.w, h: depth.h, data: depth.data.iter().map(|&x| smoothstep(0.04, 0.45, (x - f).abs())).collect() };
    let grid = close(&grid, 3);
    let raw: Vec<f32> = (0..w * h).into_par_iter().map(|i| { let (u, v) = map(i % w, i / w); grid.sample(u, v) }).collect();
    let coc: Vec<f32> = crate::local::guided_by(&guide, &raw, w, h, (w.max(h) / 200).max(2), 1e-3).into_iter().map(|c| c.clamp(0.0, 1.0)).collect();
    let r_max = ((w.max(h) as f32 / 45.0) * amount).max(1.0) as usize;
    let lin: Vec<Rgb> = out.data.par_iter().map(|c| c.map(srgb_to_linear)).collect();
    // Blur levels, each weighted by CoC so sharp pixels don't smear into the background.
    let radii = [r_max / 4, r_max / 2, r_max];
    let wgt: Vec<f32> = coc.iter().map(|&c| 0.05 + c).collect();
    let levels: Vec<Vec<Rgb>> = radii
        .iter()
        .map(|&r| {
            let r = r.max(1);
            let bw = blur(&wgt, w, h, r);
            let ch: Vec<Vec<f32>> = (0..3).map(|k| blur(&lin.iter().zip(&wgt).map(|(c, &q)| c[k] * q).collect::<Vec<_>>(), w, h, r)).collect();
            (0..w * h).map(|i| [ch[0][i] / bw[i], ch[1][i] / bw[i], ch[2][i] / bw[i]]).collect()
        })
        .collect();
    out.data.par_iter_mut().enumerate().for_each(|(i, o)| {
        let t = coc[i] * 3.0; // 0 sharp .. 3 = widest level
        if t <= 0.0 {
            return;
        }
        let (a, b, k) = if t < 1.0 {
            (lin[i], levels[0][i], t)
        } else if t < 2.0 {
            (levels[0][i], levels[1][i], t - 1.0)
        } else {
            (levels[1][i], levels[2][i], (t - 2.0).min(1.0))
        };
        *o = [0, 1, 2].map(|c| linear_to_srgb((a[c] + (b[c] - a[c]) * k).clamp(0.0, 1.0)));
    });
}

/// Morphological closing (max then min over a square of radius `r`).
fn close(g: &Gray, r: usize) -> Gray {
    let pass = |src: &[f32], max: bool| -> Vec<f32> {
        (0..g.w * g.h)
            .into_par_iter()
            .map(|i| {
                let (x, y) = (i % g.w, i / g.w);
                let mut v = if max { f32::MIN } else { f32::MAX };
                for yy in y.saturating_sub(r)..(y + r + 1).min(g.h) {
                    for xx in x.saturating_sub(r)..(x + r + 1).min(g.w) {
                        let s = src[yy * g.w + xx];
                        v = if max { v.max(s) } else { v.min(s) };
                    }
                }
                v
            })
            .collect()
    };
    Gray { w: g.w, h: g.h, data: pass(&pass(&g.data, true), false) }
}

/// The subject's typical nearness, or the near end of the scene without a subject.
fn auto_focus(d: &[f32], subject: Option<&Gray>, w: usize, h: usize, map: &(dyn Fn(usize, usize) -> (f32, f32) + Sync)) -> f32 {
    if let Some(s) = subject {
        let mut v: Vec<f32> = (0..w * h).filter(|&i| { let (u, q) = map(i % w, i / w); s.sample(u, q) > 0.6 }).map(|i| d[i]).collect();
        if v.len() > 50 {
            let k = v.len() / 2;
            v.select_nth_unstable_by(k, f32::total_cmp);
            return v[k];
        }
    }
    let mut v = d.to_vec();
    let k = v.len() * 9 / 10;
    v.select_nth_unstable_by(k, f32::total_cmp);
    v[k]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blurs_far_keeps_near() {
        let (w, h) = (64, 32);
        // Left half near (1.0), right half far (0.0); stripes everywhere.
        let depth = Gray { w: 32, h: 1, data: (0..32).map(|x| if x < 16 { 1.0 } else { 0.0 }).collect() };
        let mut img = Image::new(w, h);
        for (i, p) in img.data.iter_mut().enumerate() {
            *p = [if (i % w) % 2 == 0 { 0.9 } else { 0.1 }; 3];
        }
        let before = img.clone();
        let map = move |x: usize, y: usize| ((x as f32 + 0.5) / w as f32, (y as f32 + 0.5) / h as f32);
        apply(&mut img, 1.0, Some(1.0), &depth, None, &map);
        let row = 16 * w;
        assert_eq!(img.data[row + 4], before.data[row + 4], "near stays sharp");
        let far = (img.data[row + 56][0] - img.data[row + 57][0]).abs();
        assert!(far < 0.2, "far stripes blurred: {far}");
    }
}
