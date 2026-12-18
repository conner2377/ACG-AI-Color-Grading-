//! Manual check of RAW color against the camera's own JPEG preview:
//! cargo run --release --example raw_check -- <out dir> <raw>...
use photo_grade_engine::{color::luma, io, pipeline::Image, recipe::Recipe};

fn mean(img: &Image) -> [f32; 3] {
    let n = img.data.len() as f32;
    img.data.iter().fold([0.0; 3], |a, c| [a[0] + c[0] / n, a[1] + c[1] / n, a[2] + c[2] / n])
}

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let out = std::path::Path::new(&a[1]);
    for p in &a[2..] {
        let name = std::path::Path::new(p).file_stem().unwrap().to_string_lossy().to_string();
        let t = std::time::Instant::now();
        let lin = io::load(p)?;
        println!("{name}: {}x{} decode {:?}", lin.width, lin.height, t.elapsed());
        let small = lin.downscale(1200);
        // As the app opens RAW: profile "standard".
        let look = photo_grade_engine::raw_look::camera_look(std::path::Path::new(p), &lin);
        println!("  look {look:?}");
        let r = Recipe { profile: "camera".into(), camera_look: look, ..Default::default() };
        let graded = photo_grade_engine::pipeline::grade(&r, &small, true);
        io::save(&graded, out.join(format!("{name}_acg.jpg")), io::Format::Jpeg(90))?;
        let flat = io::linear_to_display(&small);
        io::save(&small, out.join(format!("{name}_flat.jpg")), io::Format::Jpeg(90))?;
        if let Ok(prev) = rawler::analyze::extract_preview_pixels(p, &rawler::decoders::RawDecodeParams::default()) {
            prev.to_rgb8().save(out.join(format!("{name}_camera.jpg")))?;
            let cam = io::from_dynamic(&prev);
            let cam = cam.downscale(1200);
            let (m1, m2) = (mean(&io::linear_to_display(&cam)), mean(&flat));
            let g = graded.data.iter().fold([0.0f32; 3], |a, c| [a[0] + c[0], a[1] + c[1], a[2] + c[2]]).map(|v| v / graded.data.len() as f32);
            println!("  camera mean {m1:?}\n  flat   mean {m2:?}\n  acg    mean {g:?}  (luma cam {:.3})", luma(m1));
        }
    }
    Ok(())
}
