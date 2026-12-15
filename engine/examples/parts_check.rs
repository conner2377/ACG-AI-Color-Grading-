//! Manual check of depth / landscape / people models (not part of `cargo test`):
//! cargo run --release --example parts_check -- <photo> <model dir> <out dir>
use photo_grade_engine::{io, mask::Gray, ml, pipeline::Image};

fn save(g: &Gray, path: std::path::PathBuf) -> anyhow::Result<()> {
    io::save(&Image { width: g.w, height: g.h, data: g.data.iter().map(|&v| [v, v, v]).collect() }, path, io::Format::Png16)
}

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let (photo, out) = (&a[1], std::path::Path::new(&a[3]));
    ml::set_model_dir(&a[2]);
    let disp = io::linear_to_display(&io::load(photo)?.downscale(1600));
    let t = std::time::Instant::now();
    save(&ml::depth(&disp)?, out.join("depth.png"))?;
    println!("depth {:?}", t.elapsed());
    let t = std::time::Instant::now();
    for (n, g) in ml::scene(&disp)? { save(&g, out.join(format!("land_{n}.png")))?; }
    println!("scene {:?}", t.elapsed());
    let t = std::time::Instant::now();
    for (n, g) in ml::person(&disp)? { save(&g, out.join(format!("person_{n}.png")))?; }
    println!("person {:?}", t.elapsed());
    Ok(())
}
