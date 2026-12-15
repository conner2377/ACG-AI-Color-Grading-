//! Local AI models through ONNX Runtime (GPU via DirectML when available, else CPU).
//! Nothing is sent anywhere: the model files live in a folder the app chooses.
//!
//! - subject: IS-Net general use (rembg), 1024², input x - 0.5
//! - sky: skyseg (VGGT), 320², ImageNet normalization
//! - inpaint: LaMa (Carve/LaMa-ONNX), 512², image 0..1 + mask (1 = fill), output 0..255

use std::path::PathBuf;
use std::sync::Mutex;

use anyhow::{anyhow, Context, Result};
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;

use crate::color::Rgb;
use crate::mask::Gray;
use crate::pipeline::Image;

pub const SUBJECT: &str = "isnet-general-use.onnx";
pub const SKY: &str = "skyseg.onnx";
pub const INPAINT: &str = "lama_fp32.onnx";

struct State {
    dir: Option<PathBuf>,
    env: Option<ort::environment::Environment>,
    sessions: Vec<(&'static str, Session)>,
}

static STATE: Mutex<State> = Mutex::new(State { dir: None, env: None, sessions: Vec::new() });

pub fn set_model_dir(dir: &str) {
    let mut s = STATE.lock().unwrap_or_else(|e| e.into_inner());
    s.dir = Some(PathBuf::from(dir));
    s.sessions.clear();
}

pub fn available(name: &str) -> bool {
    let s = STATE.lock().unwrap_or_else(|e| e.into_inner());
    s.dir.as_ref().is_some_and(|d| d.join(name).is_file())
}

/// LaMa's FFT blocks fail on DirectML, so it runs on the CPU. `ACG_ML_CPU=1` forces CPU.
fn gpu(name: &str) -> bool {
    name != INPAINT && std::env::var("ACG_ML_CPU").is_err()
}

/// Run a model with float inputs (in the model's input order); returns its first output.
/// Load a model ahead of time (the inpainting model takes ~10 s to open).
pub fn warmup(name: &'static str) -> Result<()> {
    let mut st = STATE.lock().unwrap_or_else(|e| e.into_inner());
    load(&mut st, name)
}

fn load(st: &mut State, name: &'static str) -> Result<()> {
    if !st.sessions.iter().any(|(n, _)| *n == name) {
        let path = st.dir.as_ref().map(|d| d.join(name)).filter(|p| p.is_file()).ok_or_else(|| anyhow!("AI 모델이 없어요: {name}"))?;
        if st.env.is_none() {
            st.env = Some(ort::init().with_name("acg").build().map_err(|e| anyhow!("{e}"))?);
        }
        let env = st.env.as_ref().unwrap();
        let session = Session::builder(env)
            .map_err(|e| anyhow!("{e}"))?
            // Full graph optimization takes ~10 s on the 200 MB inpainting model for little gain.
            .with_optimization_level(if name == INPAINT { GraphOptimizationLevel::Level1 } else { GraphOptimizationLevel::Level3 })
            .map_err(|e| anyhow!("{e}"))?
            .with_execution_providers(if gpu(name) { vec![ort::ep::DirectML::default().build()] } else { vec![] })
            .map_err(|e| anyhow!("{e}"))?
            .commit_from_file(&path)
            .map_err(|e| anyhow!("{e}"))
            .with_context(|| format!("모델을 열 수 없어요: {name}"))?;
        st.sessions.push((name, session));
    }
    Ok(())
}

fn run(name: &'static str, inputs: Vec<(Vec<i64>, Vec<f32>)>) -> Result<(Vec<i64>, Vec<f32>)> {
    let mut st = STATE.lock().unwrap_or_else(|e| e.into_inner());
    load(&mut st, name)?;
    let session = &mut st.sessions.iter_mut().find(|(n, _)| *n == name).unwrap().1;
    let names: Vec<String> = session.inputs().iter().map(|o| o.name().to_string()).collect();
    let mut values = Vec::new();
    for (n, (shape, data)) in names.into_iter().zip(inputs) {
        let t = Tensor::from_array((shape, data)).map_err(|e| anyhow!("{e}"))?;
        values.push((std::borrow::Cow::from(n), ort::session::SessionInputValue::from(t)));
    }
    let outputs = session.run(values).map_err(|e| anyhow!("{e}"))?;
    let (shape, data) = outputs[0].try_extract_tensor::<f32>().map_err(|e| anyhow!("{e}"))?;
    Ok((shape.iter().copied().collect(), data.to_vec()))
}

/// Bilinear resize of a display image to exactly `w`×`h` (area-averaged first when shrinking a lot).
pub fn resize(img: &Image, w: usize, h: usize) -> Image {
    let src = if img.width > w * 2 || img.height > h * 2 { img.downscale(w.max(h) * 2) } else { img.clone() };
    let mut out = Image::new(w, h);
    for y in 0..h {
        for x in 0..w {
            let sx = ((x as f32 + 0.5) * src.width as f32 / w as f32 - 0.5).clamp(0.0, (src.width - 1) as f32);
            let sy = ((y as f32 + 0.5) * src.height as f32 / h as f32 - 0.5).clamp(0.0, (src.height - 1) as f32);
            let (x0, y0) = (sx as usize, sy as usize);
            let (x1, y1) = ((x0 + 1).min(src.width - 1), (y0 + 1).min(src.height - 1));
            let (fx, fy) = (sx - x0 as f32, sy - y0 as f32);
            let p = |xx: usize, yy: usize| src.data[yy * src.width + xx];
            let mut o = [0.0; 3];
            for k in 0..3 {
                let top = p(x0, y0)[k] + (p(x1, y0)[k] - p(x0, y0)[k]) * fx;
                let bot = p(x0, y1)[k] + (p(x1, y1)[k] - p(x0, y1)[k]) * fx;
                o[k] = top + (bot - top) * fy;
            }
            out.data[y * w + x] = o;
        }
    }
    out
}

fn nchw(img: &Image, f: impl Fn(usize, f32) -> f32) -> Vec<f32> {
    let n = img.width * img.height;
    let mut v = vec![0.0f32; 3 * n];
    for (i, p) in img.data.iter().enumerate() {
        for k in 0..3 {
            v[k * n + i] = f(k, p[k]);
        }
    }
    v
}

fn normalized(mut d: Vec<f32>) -> Vec<f32> {
    let (lo, hi) = d.iter().fold((f32::MAX, f32::MIN), |(a, b), &v| (a.min(v), b.max(v)));
    let span = (hi - lo).max(1e-6);
    d.iter_mut().for_each(|v| *v = (*v - lo) / span);
    d
}

/// Main subject probability (display-encoded input, any size). Returned at 1024².
pub fn subject(display: &Image) -> Result<Gray> {
    const S: usize = 1024;
    let x = nchw(&resize(display, S, S), |_, v| v - 0.5);
    let (_, d) = run(SUBJECT, vec![(vec![1, 3, S as i64, S as i64], x)])?;
    Ok(Gray { w: S, h: S, data: normalized(d[..S * S].to_vec()) })
}

/// Sky probability (display-encoded input). Returned at 320².
pub fn sky(display: &Image) -> Result<Gray> {
    const S: usize = 320;
    const MEAN: [f32; 3] = [0.485, 0.456, 0.406];
    const STD: [f32; 3] = [0.229, 0.224, 0.225];
    let x = nchw(&resize(display, S, S), |k, v| (v - MEAN[k]) / STD[k]);
    let (_, d) = run(SKY, vec![(vec![1, 3, S as i64, S as i64], x)])?;
    Ok(Gray { w: S, h: S, data: normalized(d[..S * S].to_vec()) })
}

/// LaMa inpainting of a 512² display image; `mask` 1 = fill. Returns display 0..1.
pub fn inpaint(display: &[Rgb], mask: &[f32]) -> Result<Vec<Rgb>> {
    const S: usize = 512;
    let img = Image { width: S, height: S, data: display.to_vec() };
    let x = nchw(&img, |_, v| v.clamp(0.0, 1.0));
    let (_, d) = run(INPAINT, vec![(vec![1, 3, S as i64, S as i64], x), (vec![1, 1, S as i64, S as i64], mask.to_vec())])?;
    let n = S * S;
    // Carve's export returns 0..255; be tolerant of a 0..1 export too.
    let k = if d.iter().take(3 * n).fold(0.0f32, |a, &v| a.max(v)) > 2.0 { 1.0 / 255.0 } else { 1.0 };
    Ok((0..n).map(|i| [d[i] * k, d[n + i] * k, d[2 * n + i] * k].map(|v| v.clamp(0.0, 1.0))).collect())
}
