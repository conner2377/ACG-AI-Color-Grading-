//! Brightness of the automatic paths on RAW files (camera profile + auto base + looks).
//! cargo run --release --example dark_check -- <out dir> <photo>...
use photo_grade_engine::{analysis, color::luma, io, pipeline::{apply, Image}, recipe::Recipe};

fn pct(img: &Image) -> (f32, f32, f32, f32) {
    let mut l: Vec<f32> = img.data.iter().map(|&c| luma(c)).collect();
    l.sort_by(f32::total_cmp);
    let q = |p: f32| l[((l.len() - 1) as f32 * p) as usize];
    (q(0.05), q(0.5), q(0.95), l.iter().sum::<f32>() / l.len() as f32)
}

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let out = std::path::Path::new(&a[1]);
    for p in &a[2..] {
        let path = std::path::Path::new(p);
        let name = path.file_stem().unwrap().to_string_lossy().to_string();
        let full = io::load(p)?;
        let small = full.downscale(1200);
        let raw = io::is_raw(path);
        let look = if raw { photo_grade_engine::raw_look::camera_look(path, &full) } else { None };
        let with_prof = |mut r: Recipe| { if let Some(l) = &look { r.profile = "camera".into(); r.camera_look = Some(l.clone()); } else if raw { r.profile = "standard".into(); } r };
        // As the app does: statistics of the photo as it opens (under its profile).
        let mut view = apply(&with_prof(Recipe::default()), &small);
        view.data.iter_mut().for_each(|c| *c = c.map(photo_grade_engine::color::srgb_to_linear));
        let (st, cands) = analysis::candidates(if std::env::var("OLD").is_ok() { &small } else { &view });
        println!("{name}: stats p05 {:.2} p50 {:.2} p95 {:.2} scene {:?}", st.p05, st.p50, st.p95, st.scene);
        let open = apply(&with_prof(Recipe::default()), &small);
        let (a5, a50, a95, am) = pct(&open);
        println!("  opened          p05 {a5:.2} p50 {a50:.2} p95 {a95:.2} mean {am:.2}");
        io::save(&open, out.join(format!("{name}_0open.jpg")), io::Format::Jpeg(88))?;
        for (i, c) in cands.iter().enumerate().take(9) {
            let r = with_prof(c.clone());
            let img = apply(&r, &small);
            let (b5, b50, b95, bm) = pct(&img);
            println!("  {:<14} p05 {b5:.2} p50 {b50:.2} p95 {b95:.2} mean {bm:.2}  ev {:+.2} con {:+.2} hi {:+.2} sh {:+.2} wh {:+.2} bl {:+.2}", c.name, c.exposure, c.contrast, c.highlights, c.shadows, c.whites, c.blacks);
            if i < 3 { io::save(&img, out.join(format!("{name}_{}cand.jpg", i + 1)), io::Format::Jpeg(88))?; }
        }
    }
    Ok(())
}
