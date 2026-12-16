//! Manual check of "find the object" erase: cargo run --release --example erase_object -- <photo> <models> <out> x0 y0 x1 y1
use photo_grade_engine::{erase, io, ml};

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let out = std::path::Path::new(&a[3]);
    ml::set_model_dir(&a[2]);
    let full = io::load(&a[1])?;
    let b: [f32; 4] = [a[4].parse()?, a[5].parse()?, a[6].parse()?, a[7].parse()?];
    let prev = full.downscale(1600);
    let (pw, ph) = (prev.width as f32, prev.height as f32);
    let (x0, y0, x1, y1) = ((b[0] * pw) as usize, (b[1] * ph) as usize, (b[2] * pw) as usize, (b[3] * ph) as usize);
    let mut crop = photo_grade_engine::pipeline::Image::new(x1 - x0, y1 - y0);
    for y in y0..y1 { for x in x0..x1 { crop.data[(y - y0) * (x1 - x0) + x - x0] = prev.data[y * prev.width + x]; } }
    let g = ml::subject(&io::linear_to_display(&crop))?;
    for v in 0..3u8 {
        let t = std::time::Instant::now();
        let p = erase::compute_with(&full, &[], Some((&b, &g)), None, v, &|i, m| ml::inpaint(i, m))?.unwrap();
        println!("erase variant {v}: {:?} patch {}x{}", t.elapsed(), p.w, p.h);
        let mut e = full.clone();
        p.composite(&mut e, (full.width, full.height));
        io::save(&io::linear_to_display(&e), out.join(format!("erase_object{v}.jpg")), io::Format::Jpeg(92))?;
    }
    Ok(())
}
