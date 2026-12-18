//! "Camera" profile for RAW files: every RAW carries the camera's own JPEG preview. Matching
//! our neutral development to it (brightness, tone curve, saturation) gives the look the
//! photographer saw on the camera, like Lightroom's "Camera Matching" profiles, while the
//! RAW keeps its full highlight and shadow range underneath.

use std::path::Path;

use crate::color::*;
use crate::io;
use crate::pipeline::Image;
use crate::recipe::CameraLook;

fn percentile(v: &mut [f32], p: f32) -> f32 {
    let k = ((v.len() - 1) as f32 * p).round() as usize;
    v.select_nth_unstable_by(k, f32::total_cmp);
    v[k]
}

/// Look that turns `ours` (neutral linear development) into `camera` (its JPEG, linear).
pub fn fit(ours: &Image, camera: &Image) -> Option<CameraLook> {
    let (a, b) = (ours.downscale(600), camera.downscale(600));
    if a.data.len() < 1000 || b.data.len() < 1000 {
        return None;
    }
    let mut ya: Vec<f32> = a.data.iter().map(|&c| luma(c)).collect();
    let mut yb: Vec<f32> = b.data.iter().map(|&c| luma(c)).collect();
    // Exposure: match the middle gray; the curve then matches contrast and the ends.
    let (ma, mb) = (percentile(&mut ya, 0.5), percentile(&mut yb, 0.5));
    if ma <= 1e-4 || mb <= 1e-4 {
        return None;
    }
    let exposure = (mb / ma).log2().clamp(-1.0, 2.5);
    let k = 2f32.powf(exposure);
    let la: Vec<f32> = a.data.iter().map(|&c| linear_to_oklab(c.map(|v| (v * k).min(1.0)))[0]).collect();
    let lb: Vec<f32> = b.data.iter().map(|&c| linear_to_oklab(c)[0]).collect();
    let (mut sa, mut sb) = (la.clone(), lb.clone());
    let mut curve = vec![(0.0f32, 0.0f32)];
    for p in [0.02, 0.1, 0.25, 0.5, 0.75, 0.9, 0.98] {
        let (x, y) = (percentile(&mut sa, p), percentile(&mut sb, p));
        let last = *curve.last().unwrap();
        if x > last.0 + 0.02 && y > last.1 && x < 0.98 {
            curve.push((x, y.min(0.99)));
        }
    }
    curve.push((1.0, 1.0));
    // Saturation: the camera's mean chroma vs ours after the same lightness change.
    let lut = crate::pipeline::curve_lut(&curve, 256)?;
    let chroma = |c: Rgb| (c[1] * c[1] + c[2] * c[2]).sqrt();
    let (mut ca, mut cb) = (0.0f64, 0.0f64);
    for (c, &l) in a.data.iter().zip(&la) {
        let lab = linear_to_oklab(c.map(|v| (v * k).min(1.0)));
        let l1 = lut[((l.clamp(0.0, 1.0)) * 255.0) as usize];
        ca += (chroma(lab) * ((l1 + 0.02) / (l + 0.02)).clamp(0.3, 3.0).powf(0.8)) as f64;
    }
    for c in &b.data {
        cb += chroma(linear_to_oklab(*c)) as f64;
    }
    let saturation = if ca > 1e-6 { ((cb / ca) as f32 - 1.0).clamp(-0.3, 0.6) } else { 0.0 };
    Some(CameraLook { exposure, curve, saturation })
}

/// Camera look of the RAW file at `path`, developed as `ours`.
pub fn camera_look(path: &Path, ours: &Image) -> Option<CameraLook> {
    let prev = std::panic::catch_unwind(|| rawler::analyze::extract_preview_pixels(path, &rawler::decoders::RawDecodeParams::default())).ok()?.ok()?;
    fit(ours, &io::from_dynamic(&prev))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovers_a_brighter_contrastier_look() {
        let (w, h) = (200, 100);
        let ours = Image { width: w, height: h, data: (0..w * h).map(|i| { let v = 0.01 + 0.3 * (i % w) as f32 / w as f32; [v, v * 0.8, v * 0.6] }).collect() };
        // "Camera": two stops brighter.
        let cam = Image { width: w, height: h, data: ours.data.iter().map(|c| c.map(|v| (v * 4.0).min(1.0))).collect() };
        let look = fit(&ours, &cam).unwrap();
        assert!((look.exposure - 2.0).abs() < 0.15, "{look:?}");
        let mid = crate::pipeline::curve_lut(&look.curve, 256).unwrap()[128];
        assert!((mid - 0.5).abs() < 0.08, "curve should be near identity: {look:?}");
    }
}
