//! cargo run --release --example lens_check -- <lensfun dir> <out dir> <photo>...
use photo_grade_engine::{io, lensprofile};
fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    lensprofile::set_dir(std::path::Path::new(&a[1]));
    let out = std::path::Path::new(&a[2]);
    for p in &a[3..] {
        let path = std::path::Path::new(p);
        let shot = lensprofile::read_shot(path);
        println!("{p}: {shot:?}");
        let t = std::time::Instant::now();
        let prof = shot.as_ref().and_then(lensprofile::find);
        println!("  profile {prof:?} ({:?})", t.elapsed());
        if let Some(prof) = prof {
            let img = io::load(path)?;
            let t = std::time::Instant::now();
            let fixed = lensprofile::apply(&img, &prof);
            println!("  apply {:?}", t.elapsed());
            let stem = path.file_stem().unwrap().to_string_lossy();
            io::save(&img.downscale(1200), out.join(format!("{stem}_lens0.jpg")), io::Format::Jpeg(90))?;
            io::save(&fixed.downscale(1200), out.join(format!("{stem}_lens1.jpg")), io::Format::Jpeg(90))?;
        }
    }
    Ok(())
}
