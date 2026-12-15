//! Manual check of the local AI models on a real photo (not part of `cargo test`):
//! cargo run --release --example ml_check -- <photo> <model dir> <out dir>
use photo_grade_engine::{erase, io, mask, ml, pipeline};

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let (photo, models, out) = (&a[1], &a[2], std::path::Path::new(&a[3]));
    ml::set_model_dir(models);
    let full = io::load(photo)?;
    let prev = full.downscale(1600);
    let disp = io::linear_to_display(&prev);
    let t = std::time::Instant::now();
    let subject = ml::subject(&disp).ok();
    println!("subject {:?}", t.elapsed());
    let t2 = std::time::Instant::now();
    let _ = ml::subject(&disp);
    println!("subject again {:?}", t2.elapsed());
    let seg = mask::Seg { subject, sky: ml::sky(&disp).ok(), ..Default::default() };
    println!("seg {:?} subject={} sky={}", t.elapsed(), seg.subject.is_some(), seg.sky.is_some());
    for (name, g) in [("subject", &seg.subject), ("sky", &seg.sky)] {
        if let Some(g) = g {
            let img = pipeline::Image { width: g.w, height: g.h, data: g.data.iter().map(|&v| [v, v, v]).collect() };
            io::save(&img, out.join(format!("{name}.png")), io::Format::Png16)?;
        }
    }
    let r: photo_grade_engine::Recipe = serde_json::from_str(r#"{"masks":[
        {"components":[{"type":"subject"}],"adjust":{"exposure":0.6}},
        {"components":[{"type":"sky"}],"adjust":{"exposure":-0.8,"saturation":0.4}}]}"#)?;
    let t = std::time::Instant::now();
    let ctx = pipeline::Ctx { seg: seg.clone(), patches: vec![], full: (full.width, full.height) };
    io::save(&pipeline::apply_ctx(&r, &prev, &ctx), out.join("masked.jpg"), io::Format::Jpeg(92))?;
    println!("masked render {:?}", t.elapsed());
    let strokes = vec![mask::Stroke { points: vec![[0.31, 0.28], [0.305, 0.6], [0.297, 0.9]], radius: 0.035, feather: 0.35, flow: 1.0, erase: false }];
    let t = std::time::Instant::now();
    let p = erase::compute(&full, &strokes, None, &|i, m| ml::inpaint(i, m))?.unwrap();
    println!("erase {:?} patch {}x{}", t.elapsed(), p.w, p.h);
    let t = std::time::Instant::now();
    erase::compute(&full, &strokes, None, &|i, m| ml::inpaint(i, m))?;
    println!("erase again {:?}", t.elapsed());
    let mut e = full.clone();
    p.composite(&mut e, (full.width, full.height));
    let (x0, y0) = (p.x.saturating_sub(p.w), p.y.saturating_sub(p.h));
    let (cw, ch) = ((p.w * 3).min(full.width - x0), (p.h * 3).min(full.height - y0));
    for (name, img) in [("before", &full), ("after", &e)] {
        let mut c = pipeline::Image::new(cw, ch);
        for y in 0..ch { for x in 0..cw { c.data[y * cw + x] = img.data[(y0 + y) * full.width + x0 + x]; } }
        io::save(&io::linear_to_display(&c), out.join(format!("erase_{name}.png")), io::Format::Png16)?;
    }
    Ok(())
}
