//! Auto upright (like Lightroom's Upright "Auto"): find the photo's straight lines and
//! work out the straighten angle and vertical perspective that make verticals vertical
//! and horizontals level. Plain image math, no AI model.

use crate::color::luma;
use crate::pipeline::Image;

/// Suggested (angle in degrees, vertical keystone -1..1) for an image already turned /
/// flipped like the recipe. Zeros when there aren't enough straight edges.
pub fn auto_upright(img: &Image) -> (f32, f32) {
    let img = if img.width.max(img.height) > 900 { img.downscale(900) } else { img.clone() };
    let (w, h) = (img.width, img.height);
    if w < 16 || h < 16 {
        return (0.0, 0.0);
    }
    let y: Vec<f32> = img.data.iter().map(|&c| luma(c).max(0.0).powf(1.0 / 2.2)).collect();
    let l = w.max(h) as f32 * 0.5;
    let (cx, cy) = (w as f32 * 0.5, h as f32 * 0.5);
    // Sobel gradients on interior pixels.
    let mut edges = Vec::new(); // (qx, qy, gx, gy, mag)
    for j in 1..h - 1 {
        for i in 1..w - 1 {
            let p = |dx: isize, dy: isize| y[(j as isize + dy) as usize * w + (i as isize + dx) as usize];
            let gx = p(1, -1) + 2.0 * p(1, 0) + p(1, 1) - p(-1, -1) - 2.0 * p(-1, 0) - p(-1, 1);
            let gy = p(-1, 1) + 2.0 * p(0, 1) + p(1, 1) - p(-1, -1) - 2.0 * p(0, -1) - p(1, -1);
            let m = (gx * gx + gy * gy).sqrt();
            if m > 0.25 {
                edges.push(((i as f32 + 0.5 - cx) / l, (j as f32 + 0.5 - cy) / l, gx, gy, m));
            }
        }
    }
    // Near-vertical lines: tilt dx/dy = -gy/gx, fitted as tilt = b + a * qx.
    let (mut sw, mut sx, mut st, mut sxx, mut sxt) = (0f64, 0f64, 0f64, 0f64, 0f64);
    // Near-horizontal lines: slope dy/dx = -gx/gy.
    let (mut hw, mut hs) = (0f64, 0f64);
    for &(qx, _qy, gx, gy, m) in &edges {
        if gx.abs() > 3.0 * gy.abs() {
            let t = (-gy / gx) as f64;
            let (wgt, x) = (m as f64, qx as f64);
            sw += wgt;
            sx += wgt * x;
            st += wgt * t;
            sxx += wgt * x * x;
            sxt += wgt * x * t;
        } else if gy.abs() > 3.0 * gx.abs() {
            hw += m as f64;
            hs += m as f64 * (-gx / gy) as f64;
        }
    }
    let min_w = (w * h) as f64 * 0.002;
    let (mut a, mut b) = (0.0, 0.0);
    if sw > min_w {
        let den = sw * sxx - sx * sx;
        if den.abs() > 1e-9 {
            a = (sw * sxt - sx * st) / den;
            b = (st - a * sx) / sw;
        } else {
            b = st / sw;
        }
    }
    // Rotation: verticals need -atan(b), horizontals atan(slope); weight by evidence.
    let mut angle = 0.0;
    let tot = (if sw > min_w { sw } else { 0.0 }) + (if hw > min_w { hw } else { 0.0 });
    if tot > 0.0 {
        let v = if sw > min_w { -b.atan().to_degrees() * sw } else { 0.0 };
        let hz = if hw > min_w { (hs / hw).atan().to_degrees() * hw } else { 0.0 };
        angle = (v + hz) / tot;
    }
    // Keystone: a source vertical at qx tilts by -v' * qx, v' = vertical * 0.5.
    let vertical = if sw > min_w { (-2.0 * a).clamp(-1.0, 1.0) } else { 0.0 };
    (angle.clamp(-15.0, 15.0) as f32, vertical as f32)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pipeline::geometry;
    use crate::recipe::Recipe;

    fn grid(w: usize, h: usize) -> Image {
        let mut img = Image::new(w, h);
        for y in 0..h {
            for x in 0..w {
                let v = if x % 40 < 3 || y % 40 < 3 { 0.9 } else { 0.1 };
                img.data[y * w + x] = [v; 3];
            }
        }
        img
    }

    #[test]
    fn finds_tilt_and_keystone() {
        let g = grid(600, 400);
        let (a, v) = auto_upright(&g);
        assert!(a.abs() < 0.5 && v.abs() < 0.05, "straight grid: {a} {v}");
        let tilted = geometry(&Recipe { angle: 6.0, ..Default::default() }, &g);
        let (a, _) = auto_upright(&tilted);
        assert!((a + 6.0).abs() < 1.5, "rotated: {a}");
        let keyed = geometry(&Recipe { vertical: 0.4, ..Default::default() }, &g);
        let (_, v) = auto_upright(&keyed);
        assert!((v + 0.4).abs() < 0.15, "keystone: {v}");
    }
}
