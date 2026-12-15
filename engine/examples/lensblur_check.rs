//! Manual check of lens blur with the depth model (not part of `cargo test`):
//! cargo run --release --example lensblur_check -- <photo> <model dir> <out.jpg>
use photo_grade_engine::{io, mask::Seg, ml, pipeline, recipe::Recipe};

fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    ml::set_model_dir(&a[2]);
    let lin = io::load(&a[1])?.downscale(1600);
    let disp = io::linear_to_display(&lin);
    let seg = Seg { depth: Some(ml::depth(&disp)?), subject: ml::subject(&disp).ok(), ..Default::default() };
    let r = Recipe { lens_blur: 0.8, ..Default::default() };
    let out = pipeline::apply_ctx(&r, &lin, &pipeline::Ctx { seg, patches: vec![], full: (lin.width, lin.height) });
    io::save(&out, &a[3], io::Format::Jpeg(92))?;
    Ok(())
}
