//! Throughput of the detail model: cargo run --release --example enhance_speed -- <model dir>
use photo_grade_engine::{enhance, ml, pipeline::Image};
fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    ml::set_model_dir(&a[1]);
    let img = Image { width: 1000, height: 700, data: (0..700_000).map(|i| [(i % 97) as f32 / 97.0, 0.5, (i % 13) as f32 / 13.0]).collect() };
    ml::upscale4(&Image::new(64, 64))?; // load
    let t = std::time::Instant::now();
    enhance::upscale_tiled(&img, &ml::upscale4)?;
    println!("0.7 MP in {:?}", t.elapsed());
    ml::upscale4_fast(&Image::new(64, 64))?;
    let t = std::time::Instant::now();
    enhance::upscale_tiled(&img, &ml::upscale4_fast)?;
    println!("fast: 0.7 MP in {:?}", t.elapsed());
    Ok(())
}
