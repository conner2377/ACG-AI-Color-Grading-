//! Manual check of AI detail: cargo run --release --example enhance_check -- <photo> <model dir> <out dir>
use photo_grade_engine::{enhance, io, ml, pipeline::Image};

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    ml::set_model_dir(&a[2]);
    let out = std::path::Path::new(&a[3]);
    let img = io::load(&a[1])?;
    // Add visible noise to judge the cleanup.
    let mut seed = 1u32;
    let mut rnd = || { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; seed as f32 / u32::MAX as f32 - 0.5 };
    let noisy = Image { width: img.width, height: img.height, data: img.data.iter().map(|c| { let n = rnd() * 0.06; c.map(|v| (v + n * (v + 0.05)).max(0.0)) }).collect() };
    io::save(&noisy, out.join("noisy.png"), io::Format::Png16)?;
    let t = std::time::Instant::now();
    let d = enhance::denoise(&noisy, 0.8, &ml::upscale4)?;
    println!("denoise {}x{} in {:?}", d.width, d.height, t.elapsed());
    io::save(&d, out.join("denoised.png"), io::Format::Png16)?;
    let t = std::time::Instant::now();
    let s = enhance::super_resolution(&img, 2, &ml::upscale4)?;
    println!("2x {}x{} in {:?}", s.width, s.height, t.elapsed());
    io::save(&s, out.join("sr2.png"), io::Format::Png16)?;
    Ok(())
}
