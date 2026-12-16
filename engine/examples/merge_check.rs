//! Manual check of panorama / HDR: cargo run --release --example merge_check -- <photo> <out dir>
use photo_grade_engine::{io, merge, pipeline::Image};

fn crop(img: &Image, x0: usize, w: usize) -> Image {
    let mut f = Image::new(w, img.height);
    for y in 0..img.height {
        f.data[y * w..(y + 1) * w].copy_from_slice(&img.data[y * img.width + x0..y * img.width + x0 + w]);
    }
    f
}

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let img = io::load(&a[1])?;
    let out = std::path::Path::new(&a[2]);
    let w = img.width / 2;
    let t = std::time::Instant::now();
    let p = merge::panorama(&[crop(&img, 0, w), crop(&img, img.width / 4, w), crop(&img, img.width / 2, w)])?;
    println!("panorama {}x{} in {:?}", p.width, p.height, t.elapsed());
    io::save(&p, out.join("pano.jpg"), io::Format::Jpeg(90))?;
    let ex = |s: f32| Image { width: img.width, height: img.height, data: img.data.iter().map(|c| c.map(|v| (v * s).min(1.0))).collect() };
    let t = std::time::Instant::now();
    let h = merge::hdr(&[ex(0.25), ex(1.0), ex(4.0)])?;
    println!("hdr in {:?}", t.elapsed());
    io::save(&Image { width: h.width, height: h.height, data: h.data.iter().map(|c| c.map(|v| v.min(1.0))).collect() }, out.join("hdr.jpg"), io::Format::Jpeg(90))?;
    Ok(())
}
