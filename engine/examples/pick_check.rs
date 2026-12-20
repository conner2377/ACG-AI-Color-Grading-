//! Manual check of tap-to-select + erase:
//! cargo run --release --example pick_check -- <photo> <models> <out> u v [u v ...]
//! Writes pick_mask.png (selection) and pick_erase.jpg (erased with that selection).
use photo_grade_engine::{erase, io, mask, ml, pipeline::Image};

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    let out = std::path::Path::new(&a[3]);
    ml::set_model_dir(&a[2]);
    let full = io::load(&a[1])?;
    let pts: Vec<[f32; 3]> = a[4..].chunks(2).map(|c| [c[0].parse().unwrap(), c[1].parse().unwrap(), 1.0]).collect();
    let prev = full.downscale(1600);
    let t = std::time::Instant::now();
    let emb = ml::pick_embed(&io::linear_to_display(&prev))?;
    println!("encoder {:?}", t.elapsed());
    let t = std::time::Instant::now();
    let g = ml::pick(&emb, &pts)?;
    println!("decoder {:?} -> {}x{}", t.elapsed(), g.w, g.h);
    let sel = g.data.iter().filter(|&&v| v > 0.5).count() as f32 / g.data.len() as f32;
    println!("selected {:.1}% of the photo", sel * 100.0);
    let m = Image { width: g.w, height: g.h, data: g.data.iter().map(|&v| [v, v, v]).collect() };
    io::save(&m, out.join("pick_mask.png"), io::Format::Png16)?;
    let (b, tg) = mask::tight(&g, 0.08).ok_or_else(|| anyhow::anyhow!("nothing selected"))?;
    println!("box {b:?}");
    if ml::available(ml::INPAINT) {
        let t = std::time::Instant::now();
        let p = erase::compute_with(&full, &[], Some((&b, &tg)), None, 0, &|i, m| ml::inpaint(i, m))?.unwrap();
        println!("erase {:?} patch {}x{}", t.elapsed(), p.w, p.h);
        let mut e = full.clone();
        p.composite(&mut e, (full.width, full.height));
        io::save(&io::linear_to_display(&e), out.join("pick_erase.jpg"), io::Format::Jpeg(92))?;
    }
    Ok(())
}
