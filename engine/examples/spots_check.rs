//! Manual check of the dust finder: cargo run --release --example spots_check -- <photo>...
fn main() -> anyhow::Result<()> {
    for p in std::env::args().skip(1) {
        let s = photo_grade_engine::spots::find(&photo_grade_engine::io::load(&p)?, 0.5, 60);
        println!("{p}: {} spots {:?}", s.len(), s.iter().take(5).collect::<Vec<_>>());
    }
    Ok(())
}
