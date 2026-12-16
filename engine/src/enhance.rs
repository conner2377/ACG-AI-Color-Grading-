//! AI detail tools (like Lightroom's Enhance): super resolution (2x / 4x bigger photo) and
//! AI noise reduction, both from the Real-ESRGAN model run tile by tile on the GPU.

use std::sync::atomic::{AtomicU32, Ordering};

use anyhow::{ensure, Result};
use rayon::prelude::*;

use crate::color::*;
use crate::pipeline::Image;

/// Progress of the running enhance, 0..=1000 (read by the UI while it waits).
pub static PROGRESS: AtomicU32 = AtomicU32::new(0);

const TILE: usize = 384;
const PAD: usize = 16;

/// 4x upscale of a display-encoded image with `model` (one fixed-size tile at a time, tiles
/// overlap by `PAD` and only their centers are kept, so no seams).
pub fn upscale_tiled(display: &Image, model: &dyn Fn(&Image) -> Result<Image>) -> Result<Image> {
    let (w, h) = (display.width, display.height);
    let mut out = Image::new(w * 4, h * 4);
    let step = TILE - 2 * PAD;
    let (nx, ny) = (w.div_ceil(step), h.div_ceil(step));
    PROGRESS.store(0, Ordering::Relaxed);
    for ty in 0..ny {
        for tx in 0..nx {
            let (x0, y0) = (tx * step, ty * step);
            // Tile with PAD context on every side; edges repeat (all tiles the same size).
            let mut tile = Image::new(TILE, TILE);
            for y in 0..TILE {
                let sy = (y0 as isize + y as isize - PAD as isize).clamp(0, h as isize - 1) as usize;
                for x in 0..TILE {
                    let sx = (x0 as isize + x as isize - PAD as isize).clamp(0, w as isize - 1) as usize;
                    tile.data[y * TILE + x] = display.data[sy * w + sx];
                }
            }
            let up = model(&tile)?;
            ensure!(up.width == TILE * 4 && up.height == TILE * 4, "화질 모델 출력 크기가 이상해요");
            for y in 0..(step * 4).min((h - y0) * 4) {
                let row = &up.data[(y + PAD * 4) * up.width + PAD * 4..];
                let dst = (y0 * 4 + y) * out.width + x0 * 4;
                let n = (step * 4).min((w - x0) * 4);
                out.data[dst..dst + n].copy_from_slice(&row[..n]);
            }
            PROGRESS.store(((ty * nx + tx + 1) * 1000 / (nx * ny)) as u32, Ordering::Relaxed);
        }
    }
    Ok(out)
}

fn to_display(img: &Image) -> Image {
    Image { width: img.width, height: img.height, data: img.data.par_iter().map(|c| c.map(|v| linear_to_srgb(v.clamp(0.0, 1.0)))).collect() }
}

fn to_linear(img: Image) -> Image {
    Image { width: img.width, height: img.height, data: img.data.into_par_iter().map(|c| c.map(srgb_to_linear)).collect() }
}

/// Lanczos resize of a display image.
fn resized(img: &Image, w: usize, h: usize) -> Image {
    let buf = image::Rgb32FImage::from_raw(img.width as u32, img.height as u32, img.data.iter().flatten().copied().collect()).expect("size");
    let r = image::imageops::resize(&buf, w as u32, h as u32, image::imageops::FilterType::Lanczos3);
    Image { width: w, height: h, data: r.into_raw().chunks_exact(3).map(|c| [c[0], c[1], c[2]]).collect() }
}

/// Super resolution: `scale` 2 or 4 times bigger (linear in, linear out).
pub fn super_resolution(linear: &Image, scale: usize, model: &dyn Fn(&Image) -> Result<Image>) -> Result<Image> {
    ensure!(scale == 2 || scale == 4, "2배나 4배만 돼요");
    ensure!(linear.width * linear.height * scale * scale <= 200_000_000, "결과가 너무 커요 (2억 화소 넘음). 2배로 해 보세요");
    let up = upscale_tiled(&to_display(linear), model)?;
    let up = if scale == 4 { up } else { resized(&up, linear.width * 2, linear.height * 2) };
    Ok(to_linear(up))
}

/// AI noise reduction at the same size: the model's clean 4x result shrunk back, mixed with
/// the original by `strength` (0..1) so real fine detail is not painted over.
pub fn denoise(linear: &Image, strength: f32, model: &dyn Fn(&Image) -> Result<Image>) -> Result<Image> {
    let disp = to_display(linear);
    let clean = resized(&upscale_tiled(&disp, model)?, linear.width, linear.height);
    let s = strength.clamp(0.0, 1.0);
    let mixed = Image {
        width: disp.width,
        height: disp.height,
        data: disp.data.par_iter().zip(clean.data.par_iter()).map(|(a, b)| [0, 1, 2].map(|k| a[k] + (b[k] - a[k]) * s)).collect(),
    };
    Ok(to_linear(mixed))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Stand-in model: nearest-neighbour 4x.
    fn nearest(t: &Image) -> Result<Image> {
        let mut o = Image::new(t.width * 4, t.height * 4);
        for (i, p) in o.data.iter_mut().enumerate() {
            *p = t.data[(i / o.width / 4) * t.width + (i % o.width) / 4];
        }
        Ok(o)
    }

    #[test]
    fn tiles_join_without_seams() {
        let (w, h) = (300, 170);
        let mut img = Image::new(w, h);
        for (i, p) in img.data.iter_mut().enumerate() {
            *p = [(i % w) as f32 / w as f32, (i / w) as f32 / h as f32, 0.5];
        }
        let up = upscale_tiled(&img, &nearest).unwrap();
        assert_eq!((up.width, up.height), (w * 4, h * 4));
        for (i, p) in up.data.iter().enumerate() {
            let (x, y) = (i % up.width, i / up.width);
            assert_eq!(*p, img.data[(y / 4) * w + x / 4], "at {x},{y}");
        }
        let d = denoise(&img, 1.0, &nearest).unwrap();
        assert_eq!((d.width, d.height), (w, h));
    }
}
