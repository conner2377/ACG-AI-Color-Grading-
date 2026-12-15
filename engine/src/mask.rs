//! Local adjustments (masks), like Lightroom's Masking panel.
//!
//! A mask is pure parameters: shapes (linear / radial gradients, brush strokes) and
//! AI selections (subject, sky, background) combined with add / subtract / intersect,
//! plus its own set of adjustments. Masks never create pixels: they only decide how
//! strongly their adjustments apply at each point of the photo.
//!
//! Coordinates are normalized to the ORIGINAL photo (before crop / rotate), so masks
//! stay on the same content when the framing changes.

use rayon::prelude::*;
use serde::{Deserialize, Serialize};

use crate::color::*;
use crate::pipeline::Image;
use crate::recipe::Recipe;

/// Adjustments a mask can carry (all -1..1 like the global ones, exposure in stops).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct LocalAdjust {
    pub exposure: f32,
    pub contrast: f32,
    pub highlights: f32,
    pub shadows: f32,
    pub whites: f32,
    pub blacks: f32,
    pub temperature: f32,
    pub tint: f32,
    pub vibrance: f32,
    pub saturation: f32,
    pub texture: f32,
    pub clarity: f32,
    pub dehaze: f32,
    pub sharpen: f32,
    pub noise_reduction: f32,
}

impl LocalAdjust {
    pub fn is_neutral(&self) -> bool {
        *self == Self::default()
    }

    fn to_recipe(&self) -> Recipe {
        Recipe {
            exposure: self.exposure.clamp(-4.0, 4.0),
            contrast: self.contrast,
            highlights: self.highlights,
            shadows: self.shadows,
            whites: self.whites,
            blacks: self.blacks,
            temperature: self.temperature,
            tint: self.tint,
            vibrance: self.vibrance,
            saturation: self.saturation,
            texture: self.texture,
            clarity: self.clarity,
            dehaze: self.dehaze,
            sharpen: self.sharpen.max(0.0),
            noise_reduction: self.noise_reduction.max(0.0),
            skin_protect: 0.0,
            ..Default::default()
        }
    }
}

fn one() -> f32 {
    1.0
}
fn half() -> f32 {
    0.5
}

/// One brush stroke: a polyline in normalized photo coordinates. `radius` is relative to
/// the photo's long side; `feather` is the soft part of the radius (0 hard .. 1 soft).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Stroke {
    pub points: Vec<[f32; 2]>,
    pub radius: f32,
    #[serde(default = "half")]
    pub feather: f32,
    #[serde(default = "one")]
    pub flow: f32,
    #[serde(default)]
    pub erase: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Shape {
    /// Full effect on the (x0, y0) side, fading out to none at (x1, y1).
    Linear { x0: f32, y0: f32, x1: f32, y1: f32 },
    /// Ellipse centered at (cx, cy); rx / ry relative to the photo's width / height.
    Radial {
        cx: f32,
        cy: f32,
        rx: f32,
        ry: f32,
        #[serde(default)]
        angle: f32,
        #[serde(default = "half")]
        feather: f32,
    },
    Brush { strokes: Vec<Stroke> },
    /// AI selections (local ONNX models; empty when the model is missing).
    Subject,
    Sky,
    Background,
}

impl Shape {
    pub fn needs_ai(&self) -> bool {
        matches!(self, Shape::Subject | Shape::Sky | Shape::Background)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Op {
    #[default]
    Add,
    Subtract,
    Intersect,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Component {
    #[serde(flatten)]
    pub shape: Shape,
    #[serde(default)]
    pub op: Op,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct MaskLayer {
    pub name: String,
    pub components: Vec<Component>,
    pub invert: bool,
    /// Overall strength of this mask's adjustments (0..1).
    pub amount: f32,
    pub adjust: LocalAdjust,
    /// Made by the AI (replaced when the AI edits again; user masks are kept).
    pub by_ai: bool,
    pub hidden: bool,
}

impl Default for MaskLayer {
    fn default() -> Self {
        Self { name: String::new(), components: Vec::new(), invert: false, amount: 1.0, adjust: LocalAdjust::default(), by_ai: false, hidden: false }
    }
}

/// A single-channel map (AI selection probabilities), in original photo orientation.
#[derive(Clone, Debug)]
pub struct Gray {
    pub w: usize,
    pub h: usize,
    pub data: Vec<f32>,
}

impl Gray {
    /// Bilinear sample at normalized (u, v).
    pub fn sample(&self, u: f32, v: f32) -> f32 {
        let x = (u * self.w as f32 - 0.5).clamp(0.0, (self.w - 1) as f32);
        let y = (v * self.h as f32 - 0.5).clamp(0.0, (self.h - 1) as f32);
        let (x0, y0) = (x as usize, y as usize);
        let (x1, y1) = ((x0 + 1).min(self.w - 1), (y0 + 1).min(self.h - 1));
        let (fx, fy) = (x - x0 as f32, y - y0 as f32);
        let p = |xx: usize, yy: usize| self.data[yy * self.w + xx];
        let top = p(x0, y0) + (p(x1, y0) - p(x0, y0)) * fx;
        let bot = p(x0, y1) + (p(x1, y1) - p(x0, y1)) * fx;
        top + (bot - top) * fy
    }
}

/// Cached AI selections of the open photo.
#[derive(Clone, Debug, Default)]
pub struct Seg {
    pub subject: Option<Gray>,
    pub sky: Option<Gray>,
}

/// Brush strokes prepared in "long-side" units (x = u * W / L, y = v * H / L).
pub struct Brush {
    strokes: Vec<(Vec<[f32; 2]>, f32, f32, f32, bool, [f32; 4])>,
}

impl Brush {
    pub fn new(strokes: &[Stroke], aspect: (f32, f32)) -> Self {
        let strokes = strokes
            .iter()
            .filter(|s| !s.points.is_empty() && s.radius > 0.0)
            .map(|s| {
                let pts: Vec<[f32; 2]> = s.points.iter().map(|p| [p[0] * aspect.0, p[1] * aspect.1]).collect();
                let r = s.radius;
                let mut bb = [f32::MAX, f32::MAX, f32::MIN, f32::MIN];
                for p in &pts {
                    bb = [bb[0].min(p[0] - r), bb[1].min(p[1] - r), bb[2].max(p[0] + r), bb[3].max(p[1] + r)];
                }
                (pts, r, s.feather.clamp(0.0, 1.0), s.flow.clamp(0.0, 1.0), s.erase, bb)
            })
            .collect();
        Self { strokes }
    }

    /// Bounding box in long-side units, or None when there are no painting strokes.
    pub fn bounds(&self) -> Option<[f32; 4]> {
        let mut bb: Option<[f32; 4]> = None;
        for (_, _, _, _, erase, b) in &self.strokes {
            if !*erase {
                bb = Some(match bb {
                    None => *b,
                    Some(a) => [a[0].min(b[0]), a[1].min(b[1]), a[2].max(b[2]), a[3].max(b[3])],
                });
            }
        }
        bb
    }

    pub fn at(&self, x: f32, y: f32) -> f32 {
        let mut v = 0.0f32;
        for (pts, r, feather, flow, erase, bb) in &self.strokes {
            if x < bb[0] || x > bb[2] || y < bb[1] || y > bb[3] {
                continue;
            }
            let mut d2 = f32::MAX;
            if pts.len() == 1 {
                d2 = (x - pts[0][0]).powi(2) + (y - pts[0][1]).powi(2);
            }
            for s in pts.windows(2) {
                let (ax, ay, bx, by) = (s[0][0], s[0][1], s[1][0], s[1][1]);
                let (dx, dy) = (bx - ax, by - ay);
                let l2 = dx * dx + dy * dy;
                let t = if l2 > 0.0 { (((x - ax) * dx + (y - ay) * dy) / l2).clamp(0.0, 1.0) } else { 0.0 };
                d2 = d2.min((x - ax - t * dx).powi(2) + (y - ay - t * dy).powi(2));
            }
            if d2 >= r * r {
                continue;
            }
            let d = d2.sqrt() / r;
            let s = 1.0 - smoothstep(1.0 - feather.max(0.02), 1.0, d);
            if *erase {
                v *= 1.0 - s * flow;
            } else {
                v = v.max(s * flow);
            }
        }
        v
    }
}

/// Weight of one non-AI shape at normalized photo point (u, v).
fn shape_at(shape: &Shape, brush: Option<&Brush>, u: f32, v: f32, aspect: (f32, f32)) -> f32 {
    match shape {
        Shape::Linear { x0, y0, x1, y1 } => {
            let (dx, dy) = ((x1 - x0) * aspect.0, (y1 - y0) * aspect.1);
            let l2 = (dx * dx + dy * dy).max(1e-8);
            let t = ((u - x0) * aspect.0 * dx + (v - y0) * aspect.1 * dy) / l2;
            1.0 - smoothstep(0.0, 1.0, t)
        }
        Shape::Radial { cx, cy, rx, ry, angle, feather } => {
            let (sn, cs) = angle.to_radians().sin_cos();
            // Rotate in long-side units so the ellipse is not skewed by the aspect ratio.
            let (px, py) = ((u - cx) * aspect.0, (v - cy) * aspect.1);
            let (qx, qy) = (px * cs + py * sn, -px * sn + py * cs);
            let (ax, ay) = ((rx * aspect.0).max(1e-4), (ry * aspect.1).max(1e-4));
            let d = ((qx / ax).powi(2) + (qy / ay).powi(2)).sqrt();
            1.0 - smoothstep(1.0 - feather.clamp(0.02, 1.0), 1.0, d)
        }
        Shape::Brush { .. } => brush.map(|b| b.at(u * aspect.0, v * aspect.1)).unwrap_or(0.0),
        _ => 0.0,
    }
}

/// Mask weights (0..1) on the output grid. `src_uv` maps an output pixel to normalized
/// coordinates in the original photo; `guide` is the output's luminance (to snap AI
/// selections to real edges).
pub fn weights(
    layer: &MaskLayer,
    w: usize,
    h: usize,
    src_aspect: (f32, f32),
    src_uv: &(dyn Fn(usize, usize) -> (f32, f32) + Sync),
    guide: &[f32],
    seg: &Seg,
) -> Vec<f32> {
    let mut m: Option<Vec<f32>> = None;
    for comp in &layer.components {
        let brush = match &comp.shape {
            Shape::Brush { strokes } => Some(Brush::new(strokes, src_aspect)),
            _ => None,
        };
        let mut c: Vec<f32> = match &comp.shape {
            Shape::Subject | Shape::Background | Shape::Sky => {
                let map = if matches!(comp.shape, Shape::Sky) { seg.sky.as_ref() } else { seg.subject.as_ref() };
                match map {
                    None => vec![0.0; w * h],
                    Some(g) => {
                        let raw: Vec<f32> = (0..w * h).into_par_iter().map(|i| { let (u, v) = src_uv(i % w, i / w); g.sample(u, v) }).collect();
                        // The model sees a small image: snap its soft edge to the photo's real edges.
                        let r = (w.max(h) / 300).max(2);
                        let mut q = crate::local::guided_by(guide, &raw, w, h, r, 1e-3);
                        if matches!(comp.shape, Shape::Background) {
                            q.par_iter_mut().for_each(|v| *v = 1.0 - *v);
                        }
                        q
                    }
                }
            }
            shape => (0..w * h)
                .into_par_iter()
                .map(|i| {
                    let (u, v) = src_uv(i % w, i / w);
                    shape_at(shape, brush.as_ref(), u, v, src_aspect)
                })
                .collect(),
        };
        m = Some(match m {
            None => match comp.op {
                Op::Subtract => { c.iter_mut().for_each(|v| *v = 0.0); c }
                _ => c,
            },
            Some(mut acc) => {
                acc.par_iter_mut().zip(c.par_iter()).for_each(|(a, &b)| {
                    *a = match comp.op {
                        Op::Add => a.max(b),
                        Op::Subtract => *a * (1.0 - b),
                        Op::Intersect => *a * b,
                    }
                });
                acc
            }
        });
    }
    let mut m = m.unwrap_or_else(|| vec![0.0; w * h]);
    let amt = layer.amount.clamp(0.0, 1.0);
    m.par_iter_mut().for_each(|v| {
        let x = v.clamp(0.0, 1.0);
        *v = if layer.invert { 1.0 - x } else { x } * amt;
    });
    m
}

/// Apply every visible mask's adjustments on top of the display-encoded `out`.
pub fn apply_masks(
    masks: &[MaskLayer],
    out: &mut Image,
    src_aspect: (f32, f32),
    src_uv: &(dyn Fn(usize, usize) -> (f32, f32) + Sync),
    seg: &Seg,
) {
    let (w, h) = (out.width, out.height);
    for layer in masks {
        if layer.hidden || layer.adjust.is_neutral() || layer.amount <= 0.0 || layer.components.is_empty() {
            continue;
        }
        let guide: Vec<f32> = out.data.par_iter().map(|&c| luma(c)).collect();
        let m = weights(layer, w, h, src_aspect, src_uv, &guide, seg);
        if m.iter().all(|&v| v < 1e-4) {
            continue;
        }
        let lin = Image { width: w, height: h, data: out.data.par_iter().map(|c| c.map(srgb_to_linear)).collect() };
        let local = crate::pipeline::grade(&layer.adjust.to_recipe(), &lin, layer.adjust.exposure > 0.0);
        out.data.par_iter_mut().zip(local.data.par_iter().zip(m.par_iter())).for_each(|(o, (l, &k))| {
            if k > 0.0 {
                for i in 0..3 {
                    o[i] += (l[i] - o[i]) * k;
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ident(w: usize, h: usize) -> impl Fn(usize, usize) -> (f32, f32) + Sync {
        move |x, y| ((x as f32 + 0.5) / w as f32, (y as f32 + 0.5) / h as f32)
    }

    #[test]
    fn json_roundtrip() {
        let j = r#"{"name":"하늘","components":[{"type":"linear","x0":0.5,"y0":0,"x1":0.5,"y1":0.5},
            {"type":"subject","op":"subtract"},{"type":"brush","strokes":[{"points":[[0.1,0.1]],"radius":0.05}]}],
            "adjust":{"exposure":-0.5}}"#;
        let m: MaskLayer = serde_json::from_str(j).unwrap();
        assert_eq!(m.components.len(), 3);
        assert_eq!(m.components[1].op, Op::Subtract);
        assert_eq!(m.amount, 1.0);
        let back: MaskLayer = serde_json::from_str(&serde_json::to_string(&m).unwrap()).unwrap();
        assert_eq!(back, m);
    }

    #[test]
    fn shapes_fall_off() {
        let (w, h) = (40, 20);
        let f = ident(w, h);
        let g = vec![0.5; w * h];
        let lin = MaskLayer { components: vec![Component { shape: Shape::Linear { x0: 0.5, y0: 0.0, x1: 0.5, y1: 1.0 }, op: Op::Add }], ..Default::default() };
        let m = weights(&lin, w, h, (1.0, 0.5), &f, &g, &Seg::default());
        assert!(m[0] > 0.95 && m[(h - 1) * w] < 0.05);
        let rad = MaskLayer {
            components: vec![Component { shape: Shape::Radial { cx: 0.5, cy: 0.5, rx: 0.25, ry: 0.5, angle: 0.0, feather: 0.3 }, op: Op::Add }],
            invert: true,
            ..Default::default()
        };
        let m = weights(&rad, w, h, (1.0, 0.5), &f, &g, &Seg::default());
        assert!(m[10 * w + 20] < 0.05 && m[0] > 0.95);
    }

    #[test]
    fn brush_paints_and_erases() {
        let s = vec![
            Stroke { points: vec![[0.2, 0.5], [0.8, 0.5]], radius: 0.1, feather: 0.2, flow: 1.0, erase: false },
            Stroke { points: vec![[0.5, 0.5]], radius: 0.1, feather: 0.2, flow: 1.0, erase: true },
        ];
        let b = Brush::new(&s, (1.0, 1.0));
        assert!(b.at(0.3, 0.5) > 0.95);
        assert!(b.at(0.5, 0.5) < 0.05);
        assert!(b.at(0.3, 0.9) == 0.0);
    }
}
