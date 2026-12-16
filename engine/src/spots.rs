//! Dust / blemish finder (like Lightroom's "Visualize Spots", but it also picks the spots):
//! small dark or bright specks on smooth areas such as sky, walls or skin. Each spot comes
//! with a clean source spot next to it for the heal brush. Plain image math, no AI model.

use crate::color::luma;
use crate::pipeline::{blur, Image};

#[derive(Debug, Clone, serde::Serialize)]
pub struct Spot {
    /// Center and radius in normalized photo coords (radius in long-side units).
    pub u: f32,
    pub v: f32,
    pub r: f32,
    /// Heal source offset (normalized photo coords).
    pub du: f32,
    pub dv: f32,
}

/// `img` linear; `strength` 0..1 (higher finds fainter spots). At most `max` spots.
pub fn find(img: &Image, strength: f32, max: usize) -> Vec<Spot> {
    let img = if img.width.max(img.height) > 1600 { img.downscale(1600) } else { img.clone() };
    let (w, h) = (img.width, img.height);
    if w < 32 || h < 32 {
        return vec![];
    }
    let l = w.max(h) as f32;
    let y: Vec<f32> = img.data.iter().map(|&c| luma(c).max(0.0).sqrt()).collect();
    let fine = blur(&y, w, h, 1);
    let local = blur(&y, w, h, 7);
    // Smoothness: average absolute detail around a point (texture, edges = not smooth).
    let detail: Vec<f32> = y.iter().zip(&local).map(|(a, b)| (a - b).abs()).collect();
    let busy = blur(&detail, w, h, 10);
    let thr = 0.06 - 0.035 * strength.clamp(0.0, 1.0);
    let hit: Vec<bool> = (0..w * h).map(|i| (fine[i] - local[i]).abs() > thr && busy[i] < thr * 0.45).collect();
    // Connected blobs.
    let mut seen = vec![false; w * h];
    let mut spots = Vec::new();
    for start in 0..w * h {
        if !hit[start] || seen[start] {
            continue;
        }
        let mut stack = vec![start];
        seen[start] = true;
        let (mut n, mut sx, mut sy, mut x0, mut x1, mut y0, mut y1, mut depth) = (0usize, 0.0f32, 0.0f32, w, 0, h, 0, 0.0f32);
        while let Some(i) = stack.pop() {
            let (x, yy) = (i % w, i / w);
            n += 1;
            sx += x as f32;
            sy += yy as f32;
            (x0, x1, y0, y1) = (x0.min(x), x1.max(x), y0.min(yy), y1.max(yy));
            depth = depth.max((fine[i] - local[i]).abs());
            for (dx, dy) in [(-1i32, 0i32), (1, 0), (0, -1), (0, 1)] {
                let (nx, ny) = (x as i32 + dx, yy as i32 + dy);
                if nx >= 0 && ny >= 0 && (nx as usize) < w && (ny as usize) < h {
                    let j = ny as usize * w + nx as usize;
                    if hit[j] && !seen[j] {
                        seen[j] = true;
                        stack.push(j);
                    }
                }
            }
        }
        let size = (x1 - x0).max(y1 - y0) + 1;
        if n < 2 || size > (l / 60.0) as usize + 2 {
            continue; // single-pixel noise or too big to be a speck
        }
        let (cx, cy) = (sx / n as f32, sy / n as f32);
        let r = (size as f32 * 0.5 + 2.0) * 1.6;
        // Source: the smoothest spot-free neighbor, 3 radii away.
        let d = r * 3.0;
        let best = (0..8)
            .map(|k| {
                let a = k as f32 * std::f32::consts::FRAC_PI_4;
                (d * a.cos(), d * a.sin())
            })
            .filter(|(ox, oy)| {
                let (px, py) = (cx + ox, cy + oy);
                px >= r && py >= r && px < w as f32 - r && py < h as f32 - r
            })
            .map(|(ox, oy)| {
                let i = (cy + oy) as usize * w + (cx + ox) as usize;
                (ox, oy, busy[i] + if hit[i] { 1.0 } else { 0.0 })
            })
            .min_by(|a, b| a.2.total_cmp(&b.2));
        if let Some((ox, oy, _)) = best {
            spots.push((depth, Spot { u: (cx + 0.5) / w as f32, v: (cy + 0.5) / h as f32, r: r / l, du: ox / w as f32, dv: oy / h as f32 }));
        }
    }
    spots.sort_by(|a, b| b.0.total_cmp(&a.0));
    spots.into_iter().take(max).map(|(_, s)| s).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_dust_on_sky_not_on_texture() {
        let (w, h) = (400, 300);
        let mut img = Image::new(w, h);
        for (i, p) in img.data.iter_mut().enumerate() {
            let (x, y) = (i % w, i / w);
            // Top: smooth sky. Bottom: busy checker texture.
            *p = if y < 150 { [0.4, 0.5, 0.7] } else { [if (x / 2 + y / 2) % 2 == 0 { 0.6 } else { 0.1 }; 3] };
        }
        for (cx, cy) in [(100usize, 60usize), (300, 100)] {
            for y in cy - 2..=cy + 2 {
                for x in cx - 2..=cx + 2 {
                    img.data[y * w + x] = [0.1; 3];
                }
            }
        }
        let s = find(&img, 0.5, 20);
        assert_eq!(s.len(), 2, "{s:?}");
        for sp in &s {
            assert!(sp.v < 0.5, "only sky spots: {sp:?}");
        }
    }
}
