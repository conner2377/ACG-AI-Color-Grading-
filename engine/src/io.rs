//! Image loading and lossless/high-quality export.

use std::io::BufWriter;
use std::path::Path;

use anyhow::{Context, Result};
use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::{CompressionType, FilterType, PngEncoder};
use image::codecs::tiff::TiffEncoder;
use image::{DynamicImage, ExtendedColorType, ImageDecoder, ImageEncoder, ImageReader};
use rayon::prelude::*;

use crate::color::{linear_to_srgb, srgb_to_linear};
use crate::pipeline::Image;

/// Load an image as linear-light float RGB, honoring EXIF orientation.
/// 8- and 16-bit sources keep their full precision.
pub fn load(path: impl AsRef<Path>) -> Result<Image> {
    let path = path.as_ref();
    if is_raw(path) {
        let img = decode_raw(path)?;
        let rgb = img.to_rgb32f();
        let (w, h) = (rgb.width() as usize, rgb.height() as usize);
        let data = rgb.as_raw().chunks(3).map(|p| [p[0], p[1], p[2]]).collect();
        return Ok(Image { width: w, height: h, data });
    }
    let mut decoder = ImageReader::open(path)
        .with_context(|| format!("open {}", path.display()))?
        .with_guessed_format()?
        .into_decoder()?;
    let orientation = decoder.orientation()?;
    let mut img = DynamicImage::from_decoder(decoder)?;
    img.apply_orientation(orientation);
    Ok(from_dynamic(&img))
}

/// Camera RAW file extensions we hand to the RAW decoder.
pub const RAW_EXTS: &[&str] = &[
    "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "srw", "3fr", "iiq", "erf",
    "mef", "mos", "kdc", "dcr", "rwl",
];

pub fn is_raw(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|e| RAW_EXTS.contains(&e.to_ascii_lowercase().as_str()))
}

/// Develop a camera RAW to linear sRGB-primaries float RGB (demosaic, white balance as
/// shot, camera color matrix), upright per the file's orientation. No tone curve.
pub fn decode_raw(path: &Path) -> Result<DynamicImage> {
    use rawler::imgop::develop::{Intermediate, ProcessingStep::*, RawDevelop};
    let raw = std::panic::catch_unwind(|| rawler::decode_file(path))
        .map_err(|_| anyhow::anyhow!("RAW: this camera's file isn't supported yet"))?.map_err(|e| anyhow::anyhow!("RAW {}: {e}", path.display()))?;
    anyhow::ensure!(raw.width * raw.height <= 250_000_000, "RAW too large ({}x{})", raw.width, raw.height);
    let dev = RawDevelop::new_with(&[Rescale, Demosaic, FujiRotate, CropActiveArea, WhiteBalance, Calibrate, CropDefault]);
    // The decoder panics on some unusual files; turn that into an error instead of a crash.
    let developed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| dev.develop_intermediate(&raw)))
        .map_err(|_| anyhow::anyhow!("RAW: this camera's file isn't supported yet"))?;
    let (w, h, data): (usize, usize, Vec<f32>) = match developed.map_err(|e| anyhow::anyhow!("RAW: {e}"))? {
        Intermediate::ThreeColor(p) => (p.width, p.height, p.data.iter().flatten().copied().collect()),
        Intermediate::Monochrome(p) => (p.width, p.height, p.data.iter().flat_map(|&v| [v, v, v]).collect()),
        Intermediate::FourColor(_) => anyhow::bail!("RAW: unsupported 4-color sensor"),
    };
    let buf = image::Rgb32FImage::from_raw(w as u32, h as u32, data).context("RAW size")?;
    let mut img = DynamicImage::ImageRgb32F(buf);
    use image::metadata::Orientation as O;
    use rawler::Orientation as R;
    img.apply_orientation(match raw.orientation {
        R::HorizontalFlip => O::FlipHorizontal,
        R::Rotate180 => O::Rotate180,
        R::VerticalFlip => O::FlipVertical,
        R::Transpose => O::Rotate90FlipH,
        R::Rotate90 => O::Rotate90,
        R::Transverse => O::Rotate270FlipH,
        R::Rotate270 => O::Rotate270,
        _ => O::NoTransforms,
    });
    Ok(img)
}

/// Any supported photo as a display-encoded (sRGB) image, for thumbnails and analysis.
pub fn load_display(path: &Path) -> Result<DynamicImage> {
    if is_raw(path) {
        // As the editor opens it: under the camera look (the camera's own JPEG rendering),
        // so thumbnails match the photo instead of the flat, darker development.
        let rgb = decode_raw(path)?.into_rgb32f();
        let (w, h) = (rgb.width() as usize, rgb.height() as usize);
        let lin = Image { width: w, height: h, data: rgb.as_raw().chunks(3).map(|p| [p[0], p[1], p[2]]).collect() };
        let r = match crate::raw_look::camera_look(path, &lin) {
            Some(l) => crate::recipe::Recipe { profile: "camera".into(), camera_look: Some(l), ..Default::default() },
            None => crate::recipe::Recipe { profile: "standard".into(), ..Default::default() },
        };
        let out = crate::pipeline::apply(&r, &lin);
        let buf = image::Rgb32FImage::from_raw(w as u32, h as u32, out.data.iter().flatten().copied().collect()).context("RAW size")?;
        return Ok(DynamicImage::ImageRgb32F(buf));
    }
    let mut decoder = ImageReader::open(path)
        .with_context(|| format!("open {}", path.display()))?
        .with_guessed_format()?
        .into_decoder()?;
    let orientation = decoder.orientation()?;
    let mut img = DynamicImage::from_decoder(decoder)?;
    img.apply_orientation(orientation);
    Ok(img)
}

pub fn from_dynamic(img: &DynamicImage) -> Image {
    let rgb = img.to_rgb32f();
    let (w, h) = (rgb.width() as usize, rgb.height() as usize);
    let data = rgb
        .as_raw()
        .par_chunks(3)
        .map(|p| [srgb_to_linear(p[0]), srgb_to_linear(p[1]), srgb_to_linear(p[2])])
        .collect();
    Image { width: w, height: h, data }
}

/// Convert a linear image to display encoding without other edits.
pub fn linear_to_display(img: &Image) -> Image {
    Image {
        width: img.width,
        height: img.height,
        data: img
            .data
            .par_iter()
            .map(|p| [linear_to_srgb(p[0].clamp(0.0, 1.0)), linear_to_srgb(p[1].clamp(0.0, 1.0)), linear_to_srgb(p[2].clamp(0.0, 1.0))])
            .collect(),
    }
}

/// Finishing options for an export (Lightroom's Export dialog).
#[derive(Clone, Debug, serde::Deserialize)]
#[serde(default)]
pub struct ExportOptions {
    /// JPEG quality 1..100.
    pub quality: u8,
    /// Resize so the long side is this many pixels (0 = original size, never enlarges).
    pub long_side: u32,
    /// Output sharpening for the final size (0..1).
    pub sharpen: f32,
    /// PNG with transparency stamped on the photo (e.g. a rendered signature), or empty.
    pub watermark: String,
    /// "br", "bl", "tr", "tl" or "c".
    pub watermark_pos: String,
    /// Watermark width as a fraction of the photo's width.
    pub watermark_size: f32,
    pub watermark_opacity: f32,
    /// Info frame: an opaque PNG strip (shooting info, logo) added on one side, or empty.
    pub frame: String,
    /// "bottom", "top", "left" or "right".
    pub frame_side: String,
    /// Border on the other sides, as a fraction of the photo's short side (0 = none).
    pub frame_pad: f32,
    /// Border color (display-encoded RGB 0..1).
    pub frame_bg: [f32; 3],
    /// Text hidden invisibly in the pixels (crate::watermark), or empty for none.
    pub hidden_mark: String,
    /// Final canvas shape (width / height, e.g. 0.8 for Instagram 4:5), or 0 to keep the
    /// shape. The photo (with its frame) is centered on a border of `frame_bg`, never cropped.
    pub canvas_aspect: f32,
}

impl Default for ExportOptions {
    fn default() -> Self {
        Self { quality: 100, long_side: 0, sharpen: 0.0, watermark: String::new(), watermark_pos: "br".into(), watermark_size: 0.2, watermark_opacity: 0.8,
            frame: String::new(), frame_side: "bottom".into(), frame_pad: 0.0, frame_bg: [1.0; 3], hidden_mark: String::new(), canvas_aspect: 0.0 }
    }
}

/// Apply resize, output sharpening and watermark to a display-encoded image.
pub fn finish(img: Image, o: &ExportOptions) -> Result<Image> {
    let mut img = img;
    let long = img.width.max(img.height) as u32;
    if o.long_side > 0 && o.long_side < long {
        let k = o.long_side as f32 / long as f32;
        let (w, h) = (((img.width as f32 * k).round() as u32).max(1), ((img.height as f32 * k).round() as u32).max(1));
        let buf = image::Rgb32FImage::from_raw(img.width as u32, img.height as u32, img.data.iter().flatten().copied().collect()).context("resize")?;
        let small = image::imageops::resize(&buf, w, h, image::imageops::FilterType::Lanczos3);
        img = Image { width: w as usize, height: h as usize, data: small.as_raw().chunks(3).map(|p| [p[0], p[1], p[2]].map(|v| v.clamp(0.0, 1.0))).collect() };
    }
    if o.sharpen > 0.0 {
        // Small-radius unsharp mask on brightness only, sized for the final pixels.
        let (w, h) = (img.width, img.height);
        let y: Vec<f32> = img.data.iter().map(|&c| crate::color::luma(c)).collect();
        let b = crate::pipeline::blur(&y, w, h, 1);
        let amt = o.sharpen.clamp(0.0, 1.0) * 1.2;
        img.data.par_iter_mut().enumerate().for_each(|(i, c)| {
            let d = ((y[i] - b[i]) * amt).clamp(-0.08, 0.08);
            *c = c.map(|v| (v + d).clamp(0.0, 1.0));
        });
    }
    if !o.watermark.is_empty() {
        let wm = image::open(&o.watermark).with_context(|| format!("watermark {}", o.watermark))?.to_rgba32f();
        let ww = ((img.width as f32 * o.watermark_size.clamp(0.02, 1.0)) as u32).max(1);
        let wh = ((wm.height() as f32 * ww as f32 / wm.width().max(1) as f32) as u32).max(1);
        let wm = image::imageops::resize(&wm, ww, wh, image::imageops::FilterType::Triangle);
        let m = (img.width.min(img.height) as f32 * 0.03) as i64;
        let (iw, ih, ww, wh) = (img.width as i64, img.height as i64, ww as i64, wh as i64);
        let (x0, y0) = match o.watermark_pos.as_str() {
            "bl" => (m, ih - wh - m),
            "tr" => (iw - ww - m, m),
            "tl" => (m, m),
            "c" => ((iw - ww) / 2, (ih - wh) / 2),
            _ => (iw - ww - m, ih - wh - m),
        };
        let op = o.watermark_opacity.clamp(0.0, 1.0);
        for (x, y, p) in wm.enumerate_pixels() {
            let (tx, ty) = (x0 + x as i64, y0 + y as i64);
            if tx < 0 || ty < 0 || tx >= iw || ty >= ih {
                continue;
            }
            let a = p[3] * op;
            let c = &mut img.data[ty as usize * img.width + tx as usize];
            for k in 0..3 {
                c[k] = c[k] * (1.0 - a) + p[k] * a;
            }
        }
    }
    if !o.frame.is_empty() {
        img = add_frame(img, o)?;
    }
    if o.canvas_aspect > 0.0 {
        img = fit_canvas(img, o.canvas_aspect, o.frame_bg);
    }
    // Last, so it covers the final pixels (size, frame) exactly as saved.
    if !o.hidden_mark.trim().is_empty() {
        crate::watermark::embed(&mut img, &o.hidden_mark);
    }
    Ok(img)
}

/// Center `img` on a `bg` canvas of shape `aspect` (w/h), padding only (nothing is cut).
pub fn fit_canvas(img: Image, aspect: f32, bg: [f32; 3]) -> Image {
    let (w, h) = (img.width, img.height);
    let a = aspect.clamp(0.2, 5.0);
    let (cw, ch) = if (w as f32 / h as f32) > a { (w, ((w as f32 / a).round() as usize).max(h)) } else { (((h as f32 * a).round() as usize).max(w), h) };
    if cw == w && ch == h {
        return img;
    }
    let bg = bg.map(|v| v.clamp(0.0, 1.0));
    let mut data = vec![bg; cw * ch];
    let (ox, oy) = ((cw - w) / 2, (ch - h) / 2);
    for y in 0..h {
        data[(oy + y) * cw + ox..(oy + y) * cw + ox + w].copy_from_slice(&img.data[y * w..(y + 1) * w]);
    }
    Image { width: cw, height: ch, data }
}

/// Put the photo on a border with the info strip on one side (scaled to fit that side).
fn add_frame(img: Image, o: &ExportOptions) -> Result<Image> {
    let strip = image::open(&o.frame).with_context(|| format!("frame {}", o.frame))?.to_rgb32f();
    let (w, h) = (img.width, img.height);
    let pad = (w.min(h) as f32 * o.frame_pad.clamp(0.0, 0.5)).round() as usize;
    let side = o.frame_side.as_str();
    let vertical = side == "left" || side == "right";
    let (sw, sh) = (strip.width().max(1) as f32, strip.height().max(1) as f32);
    let (tw, th) = if vertical {
        let e = h + 2 * pad;
        (((sw * e as f32 / sh).round() as usize).max(1), e)
    } else {
        let e = w + 2 * pad;
        (e, ((sh * e as f32 / sw).round() as usize).max(1))
    };
    let strip = image::imageops::resize(&strip, tw as u32, th as u32, image::imageops::FilterType::Lanczos3);
    let (cw, ch) = if vertical { (w + 2 * pad + tw, h + 2 * pad) } else { (w + 2 * pad, h + 2 * pad + th) };
    let bg = o.frame_bg.map(|v| v.clamp(0.0, 1.0));
    let mut data = vec![bg; cw * ch];
    let ((ix, iy), (sx, sy)) = match side {
        "top" => ((pad, th + pad), (0, 0)),
        "left" => ((tw + pad, pad), (0, 0)),
        "right" => ((pad, pad), (w + 2 * pad, 0)),
        _ => ((pad, pad), (0, h + 2 * pad)),
    };
    for y in 0..h {
        data[(iy + y) * cw + ix..(iy + y) * cw + ix + w].copy_from_slice(&img.data[y * w..(y + 1) * w]);
    }
    for (x, y, p) in strip.enumerate_pixels() {
        let (x, y) = (sx + x as usize, sy + y as usize);
        if x < cw && y < ch {
            data[y * cw + x] = [p[0], p[1], p[2]].map(|v| v.clamp(0.0, 1.0));
        }
    }
    Ok(Image { width: cw, height: ch, data })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Format {
    /// 8-bit JPEG at the given quality (1..=100). Dithered to prevent banding.
    Jpeg(u8),
    /// 16-bit lossless PNG.
    Png16,
    /// 16-bit lossless TIFF.
    Tiff16,
}

impl Format {
    pub fn from_path(path: &Path) -> Format {
        match path.extension().and_then(|e| e.to_str()).map(|e| e.to_ascii_lowercase()).as_deref() {
            Some("png") => Format::Png16,
            Some("tif") | Some("tiff") => Format::Tiff16,
            _ => Format::Jpeg(100),
        }
    }
}

fn dither(x: usize, y: usize) -> f32 {
    // Triangular-ish dither from two hashes, ±1 LSB.
    let h = |a: u32| {
        let mut v = a.wrapping_mul(0x9e37_79b9);
        v ^= v >> 15;
        v = v.wrapping_mul(0x85eb_ca6b);
        v ^= v >> 13;
        (v & 0xffff) as f32 / 65535.0
    };
    let i = (y * 7919 + x) as u32;
    h(i) + h(i ^ 0x5bd1_e995) - 1.0
}

/// Save a display-encoded image.
pub fn save(img: &Image, path: impl AsRef<Path>, format: Format) -> Result<()> {
    let path = path.as_ref();
    let (w, h) = (img.width as u32, img.height as u32);
    let file = BufWriter::new(std::fs::File::create(path).with_context(|| format!("create {}", path.display()))?);
    match format {
        Format::Jpeg(q) => {
            let buf: Vec<u8> = img
                .data
                .par_iter()
                .enumerate()
                .flat_map_iter(|(i, p)| {
                    let d = dither(i % img.width, i / img.width) * 0.5;
                    p.map(|v| (v * 255.0 + 0.5 + d).clamp(0.0, 255.0) as u8)
                })
                .collect();
            JpegEncoder::new_with_quality(file, q.clamp(1, 100)).write_image(&buf, w, h, ExtendedColorType::Rgb8)?;
        }
        Format::Png16 | Format::Tiff16 => {
            let buf: Vec<u16> = img
                .data
                .par_iter()
                .flat_map_iter(|p| p.map(|v| (v * 65535.0 + 0.5).clamp(0.0, 65535.0) as u16))
                .collect();
            let bytes: &[u8] = bytemuck_cast(&buf);
            if format == Format::Png16 {
                // PNG stores 16-bit big-endian; the encoder expects native-endian input.
                PngEncoder::new_with_quality(file, CompressionType::Default, FilterType::Adaptive)
                    .write_image(bytes, w, h, ExtendedColorType::Rgb16)?;
            } else {
                TiffEncoder::new(file).write_image(bytes, w, h, ExtendedColorType::Rgb16)?;
            }
        }
    }
    Ok(())
}

fn bytemuck_cast(v: &[u16]) -> &[u8] {
    // SAFETY: u16 has no padding and u8 has alignment 1.
    unsafe { std::slice::from_raw_parts(v.as_ptr() as *const u8, v.len() * 2) }
}

#[cfg(test)]
mod export_tests {
    use super::*;

    #[test]
    fn canvas_pads_to_insta_ratio() {
        let img = Image { width: 300, height: 200, data: vec![[0.0; 3]; 300 * 200] };
        let out = fit_canvas(img, 0.8, [1.0; 3]);
        assert_eq!((out.width, out.height), (300, 375));
        assert_eq!(out.data[0], [1.0; 3]);
        assert_eq!(out.data[187 * 300 + 150], [0.0; 3]);
    }

    #[test]
    fn finish_resizes_and_stamps() {
        let img = Image { width: 400, height: 200, data: vec![[0.5; 3]; 400 * 200] };
        let dir = std::env::temp_dir().join(format!("acg_wm_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let wm = dir.join("wm.png");
        image::RgbaImage::from_pixel(10, 5, image::Rgba([255, 0, 0, 255])).save(&wm).unwrap();
        let o = ExportOptions { long_side: 100, watermark: wm.to_string_lossy().into(), watermark_opacity: 1.0, sharpen: 0.5, ..Default::default() };
        let out = finish(img, &o).unwrap();
        assert_eq!((out.width, out.height), (100, 50));
        let br = out.data[(50 - 3) * 100 + 100 - 5]; // inside the bottom-right stamp
        assert!(br[0] > 0.9 && br[1] < 0.1, "{br:?}");
        assert!((out.data[0][0] - 0.5).abs() < 0.02);
        std::fs::remove_dir_all(dir).ok();
    }
}
