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
use crate::recipe::{Recipe, ToneWheel};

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
    /// Hue shift inside the mask in degrees (-45..45), e.g. for point color.
    pub hue: f32,
    /// Color grading inside the mask, like the global wheels.
    pub grade_shadows: ToneWheel,
    pub grade_midtones: ToneWheel,
    pub grade_highlights: ToneWheel,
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
            hsl: [crate::recipe::HslBand { hue: self.hue.clamp(-45.0, 45.0), sat: 0.0, lum: 0.0 }; 8],
            grade_shadows: self.grade_shadows,
            grade_midtones: self.grade_midtones,
            grade_highlights: self.grade_highlights,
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
    /// AI selection of the main thing inside a box the user drew (normalized photo coords).
    Object { x0: f32, y0: f32, x1: f32, y1: f32 },
    /// Tap-to-select: the thing at these points (normalized photo coords u, v and label
    /// 1 = this / 0 = not this), outlined by the local selection model.
    Points { points: Vec<[f32; 3]> },
    /// Pixels close to a picked color (display sRGB 0..1); `range` 0 narrow .. 1 wide.
    Color { r: f32, g: f32, b: f32, #[serde(default = "half")] range: f32 },
    /// Pixels whose brightness (display 0..1) is within lo..hi, with a soft `feather` edge.
    Luminance { lo: f32, hi: f32, #[serde(default = "tenth")] feather: f32 },
    /// Distance range from an AI depth map: nearness lo..hi (0 farthest .. 1 closest).
    Depth { lo: f32, hi: f32, #[serde(default = "tenth")] feather: f32 },
    /// A landscape part: sky, mountain, water, vegetation, ground, road, architecture.
    Landscape { part: String },
    /// A part of the main person: face_skin, body_skin, eyes, brows, lips, teeth, hair, clothes.
    Person { part: String },
}

fn tenth() -> f32 {
    0.1
}

impl Shape {
    pub fn needs_ai(&self) -> bool {
        matches!(
            self,
            Shape::Subject | Shape::Sky | Shape::Background | Shape::Object { .. } | Shape::Points { .. } | Shape::Depth { .. } | Shape::Landscape { .. } | Shape::Person { .. }
        )
    }

    /// Object box ordered and clamped to the photo, or None for other shapes / empty boxes.
    pub fn object_box(&self) -> Option<[f32; 4]> {
        match *self {
            Shape::Object { x0, y0, x1, y1 } => {
                let b = [x0.min(x1).max(0.0), y0.min(y1).max(0.0), x0.max(x1).min(1.0), y0.max(y1).min(1.0)];
                (b[2] - b[0] > 0.005 && b[3] - b[1] > 0.005).then_some(b)
            }
            _ => None,
        }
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
    /// Object selections: box (normalized photo coords) and the selection inside it.
    pub objects: Vec<([f32; 4], Gray)>,
    /// Tap-to-select selections: key of the points ([`points_key`]), box, selection inside it.
    pub picks: Vec<(String, [f32; 4], Gray)>,
    /// Nearness map (1 = closest).
    pub depth: Option<Gray>,
    /// Named part maps ("land:water", "person:hair") with the box they cover.
    pub parts: Vec<(String, [f32; 4], Gray)>,
}

impl Seg {
    pub fn has_part_kind(&self, prefix: &str) -> bool {
        self.parts.iter().any(|(n, _, _)| n.starts_with(prefix))
    }
}

/// Cache key of a tap-to-select point list.
pub fn points_key(points: &[[f32; 3]]) -> String {
    serde_json::to_string(points).unwrap_or_default()
}

/// Cut a whole-photo selection down to the box around what it selects (a little margin),
/// so it can be stored and sampled with [`boxed`]. None when nothing is selected.
pub fn tight(g: &Gray, thr: f32) -> Option<([f32; 4], Gray)> {
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
    for (i, &v) in g.data.iter().enumerate() {
        if v > thr {
            let (x, y) = (i % g.w, i / g.w);
            x0 = x0.min(x);
            y0 = y0.min(y);
            x1 = x1.max(x + 1);
            y1 = y1.max(y + 1);
        }
    }
    if x1 == 0 {
        return None;
    }
    let m = (g.w.max(g.h) / 64).max(2);
    let (x0, y0, x1, y1) = (x0.saturating_sub(m), y0.saturating_sub(m), (x1 + m).min(g.w), (y1 + m).min(g.h));
    let (w, h) = (x1 - x0, y1 - y0);
    let data = (0..w * h).map(|i| g.data[(y0 + i / w) * g.w + x0 + i % w]).collect();
    let b = [x0 as f32 / g.w as f32, y0 as f32 / g.h as f32, x1 as f32 / g.w as f32, y1 as f32 / g.h as f32];
    Some((b, Gray { w, h, data }))
}

/// Sample a map that covers only box `b` of the photo (0 outside).
pub fn boxed(b: &[f32; 4], g: &Gray, u: f32, v: f32) -> f32 {
    if u < b[0] || u > b[2] || v < b[1] || v > b[3] {
        return 0.0;
    }
    g.sample((u - b[0]) / (b[2] - b[0]).max(1e-6), (v - b[1]) / (b[3] - b[1]).max(1e-6))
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
/// coordinates in the original photo; `px` is the display-encoded output (for color and
/// brightness ranges, and to snap AI selections to real edges).
pub fn weights(
    layer: &MaskLayer,
    w: usize,
    h: usize,
    src_aspect: (f32, f32),
    src_uv: &(dyn Fn(usize, usize) -> (f32, f32) + Sync),
    px: &[Rgb],
    seg: &Seg,
) -> Vec<f32> {
    let guide: Vec<f32> = px.par_iter().map(|&c| luma(c)).collect();
    let snap = |raw: Vec<f32>| crate::local::guided_by(&guide, &raw, w, h, (w.max(h) / 300).max(2), 1e-3);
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
                        let mut q = snap(raw);
                        if matches!(comp.shape, Shape::Background) {
                            q.par_iter_mut().for_each(|v| *v = 1.0 - *v);
                        }
                        q
                    }
                }
            }
            Shape::Object { .. } => {
                let b = comp.shape.object_box();
                match seg.objects.iter().find(|(ob, _)| Some(*ob) == b) {
                    None => vec![0.0; w * h],
                    Some((b, g)) => snap((0..w * h).into_par_iter().map(|i| { let (u, v) = src_uv(i % w, i / w); boxed(b, g, u, v) }).collect()),
                }
            }
            Shape::Points { points } => {
                let key = points_key(points);
                match seg.picks.iter().find(|(k, _, _)| *k == key) {
                    None => vec![0.0; w * h],
                    Some((_, b, g)) => snap((0..w * h).into_par_iter().map(|i| { let (u, v) = src_uv(i % w, i / w); boxed(b, g, u, v) }).collect()),
                }
            }
            Shape::Landscape { part } | Shape::Person { part } => {
                let key = format!("{}:{part}", if matches!(comp.shape, Shape::Landscape { .. }) { "land" } else { "person" });
                match seg.parts.iter().find(|(n, _, _)| *n == key) {
                    None => vec![0.0; w * h],
                    Some((_, b, g)) => snap((0..w * h).into_par_iter().map(|i| { let (u, v) = src_uv(i % w, i / w); boxed(b, g, u, v) }).collect()),
                }
            }
            Shape::Depth { lo, hi, feather } => match &seg.depth {
                None => vec![0.0; w * h],
                Some(g) => {
                    let f = feather.clamp(0.001, 1.0);
                    let d: Vec<f32> = (0..w * h).into_par_iter().map(|i| { let (u, v) = src_uv(i % w, i / w); g.sample(u, v) }).collect();
                    snap(d.par_iter().map(|&y| smoothstep(lo - f, *lo, y) * (1.0 - smoothstep(*hi, hi + f, y))).collect())
                }
            },
            Shape::Color { r, g, b, range } => {
                let t = linear_to_oklab([*r, *g, *b].map(srgb_to_linear));
                let reach = 0.02 + range.clamp(0.0, 1.0) * 0.2;
                px.par_iter()
                    .map(|&c| {
                        let q = linear_to_oklab(c.map(srgb_to_linear));
                        // Hue/chroma matter most; brightness counts a little.
                        let d = ((q[1] - t[1]).powi(2) + (q[2] - t[2]).powi(2) + 0.1 * (q[0] - t[0]).powi(2)).sqrt();
                        1.0 - smoothstep(reach * 0.5, reach, d)
                    })
                    .collect()
            }
            Shape::Luminance { lo, hi, feather } => {
                let f = feather.clamp(0.001, 1.0);
                guide.par_iter().map(|&y| smoothstep(lo - f, *lo, y) * (1.0 - smoothstep(*hi, hi + f, y))).collect()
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
        let m = weights(layer, w, h, src_aspect, src_uv, &out.data, seg);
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
    fn color_and_brightness_ranges() {
        let (w, h) = (3, 1);
        let px = vec![[0.9, 0.1, 0.1], [0.1, 0.2, 0.9], [0.5, 0.5, 0.5]];
        let f = ident(w, h);
        let layer = |shape| MaskLayer { components: vec![Component { shape, op: Op::Add }], ..Default::default() };
        let m = weights(&layer(Shape::Color { r: 0.85, g: 0.12, b: 0.1, range: 0.3 }), w, h, (1.0, 0.3), &f, &px, &Seg::default());
        assert!(m[0] > 0.9 && m[1] < 0.01 && m[2] < 0.01, "{m:?}");
        let m = weights(&layer(Shape::Luminance { lo: 0.4, hi: 0.6, feather: 0.05 }), w, h, (1.0, 0.3), &f, &px, &Seg::default());
        assert!(m[2] > 0.9 && m[1] < 0.01, "{m:?}");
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
        let g = vec![[0.5f32; 3]; w * h];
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

    #[test]
    fn tight_crops_to_selection() {
        let mut g = Gray { w: 100, h: 50, data: vec![0.0; 5000] };
        for y in 10..20 { for x in 40..60 { g.data[y * 100 + x] = 1.0; } }
        let (b, t) = tight(&g, 0.08).unwrap();
        assert!(b[0] < 0.4 && b[0] > 0.3 && b[2] > 0.6 && b[2] < 0.7, "{b:?}");
        assert!((boxed(&b, &t, 0.5, 0.3) - 1.0).abs() < 1e-3);
        assert_eq!(boxed(&b, &t, 0.1, 0.1), 0.0);
        assert!(tight(&Gray { w: 4, h: 4, data: vec![0.0; 16] }, 0.08).is_none());
        let s: Shape = serde_json::from_str(r#"{"type":"points","points":[[0.5,0.5,1]]}"#).unwrap();
        assert!(s.needs_ai());
    }
}
