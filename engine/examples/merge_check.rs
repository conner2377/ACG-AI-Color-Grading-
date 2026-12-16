//! Manual check of panorama / HDR: cargo run --release --example merge_check -- <photo> <out dir>
//! The panorama input is made by turning a virtual 28 mm camera across the photo.
use photo_grade_engine::{io, merge, pipeline::Image};

/// View of `src` (a flat scene seen by a camera with focal `f` px) after turning by `yaw`.
fn view(src: &Image, yaw: f32, w: usize, h: usize, f: f32) -> Image {
    let mut out = Image::new(w, h);
    let (c, s) = (yaw.cos(), yaw.sin());
    for y in 0..h {
        for x in 0..w {
            let (u, v) = (x as f32 + 0.5 - w as f32 / 2.0, y as f32 + 0.5 - h as f32 / 2.0);
            let (rx, rz) = (u * c + f * s, -u * s + f * c);
            let (sx, sy) = (f * rx / rz + src.width as f32 / 2.0, f * v / rz + src.height as f32 / 2.0);
            let (sx, sy) = (sx.clamp(0.0, src.width as f32 - 1.0) as usize, sy.clamp(0.0, src.height as f32 - 1.0) as usize);
            out.data[y * w + x] = src.data[sy * src.width + sx];
        }
    }
    out
}

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let img = io::load(&a[1])?;
    let out = std::path::Path::new(&a[2]);
    let (w, h) = (300usize, 200usize);
    let f = (w as f32 / 2.0) / (18.0f32 / 28.0);
    let views: Vec<Image> = [-0.45f32, 0.0, 0.45].iter().map(|&y| view(&img, y, w, h, f)).collect();
    for (i, v) in views.iter().enumerate() {
        io::save(v, out.join(format!("view{i}.jpg")), io::Format::Jpeg(90))?;
    }
    let t = std::time::Instant::now();
    let p = merge::panorama(&views, Some(28.0))?;
    println!("panorama {}x{} in {:?}", p.width, p.height, t.elapsed());
    io::save(&p, out.join("pano.jpg"), io::Format::Jpeg(90))?;
    let ex = |s: f32| Image { width: img.width, height: img.height, data: img.data.iter().map(|c| c.map(|v| (v * s).min(1.0))).collect() };
    let t = std::time::Instant::now();
    let h = merge::hdr(&[ex(0.25), ex(1.0), ex(4.0)])?;
    println!("hdr in {:?}", t.elapsed());
    io::save(&Image { width: h.width, height: h.height, data: h.data.iter().map(|c| c.map(|v| v.min(1.0))).collect() }, out.join("hdr.jpg"), io::Format::Jpeg(90))?;
    Ok(())
}
