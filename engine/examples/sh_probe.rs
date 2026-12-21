use photo_grade_engine::{pipeline::{apply, Image}, recipe::Recipe, color::*};
fn main() {
    for g in [0.05f32, 0.1, 0.18, 0.3, 0.5, 0.8] {
        let img = Image { width: 64, height: 64, data: vec![[g, g, g]; 64 * 64] };
        let mut row = format!("lin {g:.2} srgb {:.2}:", linear_to_srgb(g));
        for (n, r) in [("hi-0.6", Recipe { highlights: -0.6, ..Default::default() }), ("sh+0.4", Recipe { shadows: 0.4, ..Default::default() }), ("bl-0.3", Recipe { blacks: -0.3, ..Default::default() }), ("wh-0.3", Recipe { whites: -0.3, ..Default::default() }), ("none", Recipe::default())] {
            let o = apply(&r, &img);
            row += &format!("  {n} {:.2}", o.data[2000][1]);
        }
        println!("{row}");
    }
}
