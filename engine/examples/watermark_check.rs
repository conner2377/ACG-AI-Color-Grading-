//! Manual check of the invisible watermark on a real photo: quality, speed, and reading it back
//! after an SNS-style resize + JPEG recompression.
//! cargo run --release --example watermark_check -- <photo> <out_dir>
use photo_grade_engine::{io, watermark};
use std::time::Instant;

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let out = std::path::Path::new(&a[2]);
    let src = io::linear_to_display(&io::load(&a[1])?);
    let mut img = src.clone();
    let t = Instant::now();
    watermark::embed(&mut img, "@acg_insta · me@mail.com");
    println!("{}x{} embed {:?} errs {:?}", img.width, img.height, t.elapsed(), (watermark::errors(&img, "@acg_insta · me@mail.com"), watermark::read(&img)));
    println!("host errs {:?}", (watermark::errors(&src, "@acg_insta · me@mail.com"), watermark::read(&src)));
    let mse: f64 = img.data.iter().zip(&src.data).map(|(a, b)| (0..3).map(|k| ((a[k] - b[k]) as f64).powi(2)).sum::<f64>() / 3.0).sum::<f64>() / src.data.len() as f64;
    println!("PSNR {:.1} dB, max diff {:.2}/255", -10.0 * mse.log10(),
        img.data.iter().zip(&src.data).map(|(a, b)| (0..3).map(|k| (a[k] - b[k]).abs()).fold(0f32, f32::max)).fold(0f32, f32::max) * 255.0);
    let full = out.join("wm_full.jpg");
    io::save(&img, &full, io::Format::Jpeg(95))?;
    io::save(&src, out.join("wm_orig.jpg"), io::Format::Jpeg(95))?;
    println!("full jpg95: {:?}", (watermark::errors(&io::linear_to_display(&io::load(&full)?), "@acg_insta · me@mail.com"), watermark::read(&io::linear_to_display(&io::load(&full)?))));
    for (long, q) in [(2048, 85), (1080, 75), (1080, 60), (720, 70), (512, 70)] {
        let o = io::ExportOptions { long_side: long, quality: q, ..Default::default() };
        let small = io::finish(io::linear_to_display(&io::load(&full)?), &o)?;
        let p = out.join(format!("wm_{long}_{q}.jpg"));
        io::save(&small, &p, io::Format::Jpeg(q))?;
        println!("{long}px q{q}: {:?}", (watermark::errors(&io::linear_to_display(&io::load(&p)?), "@acg_insta · me@mail.com"), watermark::read(&io::linear_to_display(&io::load(&p)?))));
    }
    println!("unmarked: {:?}", watermark::read(&src));
    // Side-by-side 100% crops (original | marked) from the top and the middle, and the difference ×20.
    let (w, h) = (src.width, src.height);
    for (name, x0, y0) in [("top", w / 2 - 400, 150), ("mid", w / 2 - 400, h / 2 - 250)] {
        let mut data = Vec::with_capacity(1600 * 500);
        for y in y0..y0 + 500 {
            data.extend_from_slice(&src.data[y * w + x0..y * w + x0 + 800]);
            data.extend_from_slice(&img.data[y * w + x0..y * w + x0 + 800]);
        }
        io::save(&photo_grade_engine::pipeline::Image { width: 1600, height: 500, data }, out.join(format!("cmp_{name}.png")), io::Format::Png16)?;
    }
    let diff = photo_grade_engine::pipeline::Image { width: w, height: h, data: img.data.iter().zip(&src.data).map(|(a, b)| [0, 1, 2].map(|k| (0.5 + (a[k] - b[k]) * 20.0).clamp(0.0, 1.0))).collect() };
    let o = io::ExportOptions { long_side: 1200, ..Default::default() };
    io::save(&io::finish(diff, &o)?, out.join("diff_x20.jpg"), io::Format::Jpeg(90))?;
    Ok(())
}
