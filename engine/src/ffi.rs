//! C ABI used by the Flutter app (dart:ffi). Works the same on Windows and Android.
//!
//! Strings in/out are UTF-8, NUL-terminated. Strings returned by the engine must be
//! released with `acg_string_free`. Errors are reported by a null/negative return and
//! `acg_last_error()`.

#![allow(unsafe_op_in_unsafe_fn)]

use std::cell::RefCell;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;

use crate::pipeline::Image;
use crate::{analysis, apply, io, matching, presets, Recipe};

thread_local! {
    static LAST_ERROR: RefCell<Option<CString>> = const { RefCell::new(None) };
}

fn set_error(e: impl std::fmt::Display) {
    LAST_ERROR.with(|l| *l.borrow_mut() = CString::new(e.to_string().replace('\0', " ")).ok());
}

fn out_string(s: String) -> *mut c_char {
    CString::new(s.replace('\0', " ")).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

unsafe fn in_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() { None } else { CStr::from_ptr(p).to_str().ok() }
}

/// An opened photo: full-resolution linear data plus a preview-sized copy.
pub struct Session {
    full: Image,
    preview: Image,
    /// AI selections (subject / sky), computed the first time a mask needs them.
    seg: Option<crate::mask::Seg>,
    /// Tap-to-select image embedding, made the first time something is tapped.
    pick: Option<crate::ml::PickEmbed>,
    /// Filled AI-erase patches, keyed by the erase layers up to and including each one.
    patches: std::collections::HashMap<String, Option<crate::erase::Patch>>,
    /// Last rendered preview as RGBA8 (kept alive for the caller to read).
    rgba: Vec<u8>,
    thumb: Vec<u8>,
    path: String,
    /// The lens found in the lens database, and whether its correction is applied.
    lens: Option<crate::lensprofile::Profile>,
    lens_on: bool,
    /// A RAW file's "camera" profile (the look of its own JPEG), measured once at open.
    look: Option<crate::recipe::CameraLook>,
    /// The preview as the photo first appears (RAW: under its opening profile), back in
    /// linear light. Statistics are measured on this, so automatic edits start from what
    /// the user actually sees, not from the flat, ~1.5 stops darker RAW development.
    view: Image,
}

/// The preview as it opens: a RAW under its camera look (or the standard profile when the
/// file has no preview), anything else as is.
fn opening_view(preview: &Image, raw: bool, look: &Option<crate::recipe::CameraLook>) -> Image {
    if !raw {
        return preview.clone();
    }
    let r = match look {
        Some(l) => Recipe { profile: "camera".into(), camera_look: Some(l.clone()), ..Default::default() },
        None => Recipe { profile: "standard".into(), ..Default::default() },
    };
    let mut v = crate::pipeline::apply(&r, preview);
    v.data.iter_mut().for_each(|c| *c = c.map(crate::color::srgb_to_linear));
    v
}

fn to_rgba(img: &Image, out: &mut Vec<u8>) {
    out.clear();
    out.reserve(img.data.len() * 4);
    for p in &img.data {
        out.extend_from_slice(&[
            (p[0] * 255.0 + 0.5) as u8,
            (p[1] * 255.0 + 0.5) as u8,
            (p[2] * 255.0 + 0.5) as u8,
            255,
        ]);
    }
}

fn parse_recipe(json: *const c_char) -> Result<Recipe, String> {
    match unsafe { in_str(json) } {
        None => Ok(Recipe::default()),
        Some(s) if s.trim().is_empty() => Ok(Recipe::default()),
        Some(s) => Recipe::from_json(s).map_err(|e| format!("recipe: {e}")),
    }
}

fn erase_keys(r: &Recipe) -> Vec<(String, &crate::erase::EraseLayer)> {
    let visible: Vec<&crate::erase::EraseLayer> = r.erase.iter().filter(|e| !e.hidden).collect();
    (0..visible.len())
        .map(|i| (serde_json::to_string(&visible[..=i].iter().map(|e| (&e.strokes, e.object, &e.points, e.source, e.heal, e.variant)).collect::<Vec<_>>()).unwrap_or_default(), visible[i]))
        .collect()
}

/// AI selection of the main thing inside box `b` (normalized) of the preview.
fn object_selection(preview: &Image, b: &[f32; 4]) -> anyhow::Result<crate::mask::Gray> {
    let (pw, ph) = (preview.width as f32, preview.height as f32);
    let (x0, y0) = (((b[0] * pw) as usize).min(preview.width - 1), ((b[1] * ph) as usize).min(preview.height - 1));
    let (x1, y1) = (((b[2] * pw).ceil() as usize).min(preview.width).max(x0 + 1), ((b[3] * ph).ceil() as usize).min(preview.height).max(y0 + 1));
    let mut crop = Image { width: x1 - x0, height: y1 - y0, data: Vec::with_capacity((x1 - x0) * (y1 - y0)) };
    for y in y0..y1 {
        crop.data.extend_from_slice(&preview.data[y * preview.width + x0..y * preview.width + x1]);
    }
    crate::ml::subject(&io::linear_to_display(&crop))
}

/// Tap-to-select selection for `points`, cached in the session (box + map inside it).
fn pick_selection(s: &mut Session, points: &[[f32; 3]]) -> anyhow::Result<([f32; 4], crate::mask::Gray)> {
    let key = crate::mask::points_key(points);
    if let Some((_, b, g)) = s.seg.as_ref().and_then(|g| g.picks.iter().find(|(k, _, _)| *k == key)) {
        return Ok((*b, g.clone()));
    }
    if s.pick.is_none() {
        s.pick = Some(crate::ml::pick_embed(&io::linear_to_display(&s.preview))?);
    }
    let g = crate::ml::pick(s.pick.as_ref().unwrap(), points)?;
    let (b, g) = crate::mask::tight(&g, 0.08).ok_or_else(|| anyhow::anyhow!("그 자리에서 고를 물체를 찾지 못했어요. 물체 한가운데를 눌러 보세요"))?;
    let seg = s.seg.get_or_insert_with(Default::default);
    if seg.picks.len() > 32 {
        seg.picks.remove(0);
    }
    seg.picks.push((key, b, g.clone()));
    Ok((b, g))
}

/// Selection that selects nothing (a model that failed on this photo).
fn empty_map() -> crate::mask::Gray {
    crate::mask::Gray { w: 1, h: 1, data: vec![0.0] }
}

/// Compute what the recipe needs and the session doesn't have yet: AI selections for
/// masks, filled patches for erase layers (slow the first time only).
fn prepare(s: &mut Session, r: &Recipe) -> Result<(), String> {
    use crate::mask::Shape;
    let shapes: Vec<&Shape> = r.masks.iter().flat_map(|m| m.components.iter().map(|c| &c.shape)).collect();
    let want = |f: fn(&Shape) -> bool| shapes.iter().any(|c| f(c));
    if (want(|c| matches!(c, Shape::Subject | Shape::Background)) || (r.lens_blur > 0.0 && r.lens_focus.is_none())) && s.seg.as_ref().is_none_or(|g| g.subject.is_none()) && crate::ml::available(crate::ml::SUBJECT) {
        let g = crate::ml::subject(&io::linear_to_display(&s.preview)).unwrap_or_else(|_| empty_map());
        s.seg.get_or_insert_with(Default::default).subject = Some(g);
    }
    if want(|c| matches!(c, Shape::Sky)) && s.seg.as_ref().is_none_or(|g| g.sky.is_none()) && crate::ml::available(crate::ml::SKY) {
        let g = crate::ml::sky(&io::linear_to_display(&s.preview)).unwrap_or_else(|_| empty_map());
        s.seg.get_or_insert_with(Default::default).sky = Some(g);
    }
    if (r.lens_blur > 0.0 || want(|c| matches!(c, Shape::Depth { .. }))) && s.seg.as_ref().is_none_or(|g| g.depth.is_none()) && crate::ml::available(crate::ml::DEPTH) {
        let d = crate::ml::depth(&io::linear_to_display(&s.preview)).unwrap_or_else(|_| empty_map());
        s.seg.get_or_insert_with(Default::default).depth = Some(d);
    }
    if want(|c| matches!(c, Shape::Landscape { .. })) && s.seg.as_ref().is_none_or(|g| !g.has_part_kind("land:")) && crate::ml::available(crate::ml::SCENE) {
        // On failure keep a placeholder so the model isn't retried on every render.
        let parts = crate::ml::scene(&io::linear_to_display(&s.preview)).unwrap_or_else(|_| vec![("_none", empty_map())]);
        let seg = s.seg.get_or_insert_with(Default::default);
        seg.parts.extend(parts.into_iter().map(|(n, g)| (format!("land:{n}"), [0.0, 0.0, 1.0, 1.0], g)));
    }
    if want(|c| matches!(c, Shape::Person { .. })) && s.seg.as_ref().is_none_or(|g| !g.has_part_kind("person:")) && crate::ml::available(crate::ml::FACE) {
        // Parse the person inside the subject's box (the parser expects a close-up).
        let disp = io::linear_to_display(&s.preview);
        let subject = match s.seg.as_ref().and_then(|g| g.subject.clone()) {
            Some(g) => Some(g),
            None if crate::ml::available(crate::ml::SUBJECT) => crate::ml::subject(&disp).ok(),
            None => None,
        };
        let b = subject.as_ref().and_then(|g| {
            let mut bb = [f32::MAX, f32::MAX, f32::MIN, f32::MIN];
            for (i, &v) in g.data.iter().enumerate() {
                if v > 0.5 {
                    let (u, w) = ((i % g.w) as f32 / g.w as f32, (i / g.w) as f32 / g.h as f32);
                    bb = [bb[0].min(u), bb[1].min(w), bb[2].max(u), bb[3].max(w)];
                }
            }
            (bb[2] > bb[0]).then(|| {
                let (px, py) = ((bb[2] - bb[0]) * 0.08, (bb[3] - bb[1]) * 0.08);
                [(bb[0] - px).max(0.0), (bb[1] - py).max(0.0), (bb[2] + px).min(1.0), (bb[3] + py).min(1.0)]
            })
        }).unwrap_or([0.0, 0.0, 1.0, 1.0]);
        let (pw, ph) = (s.preview.width, s.preview.height);
        let (x0, y0) = ((b[0] * pw as f32) as usize, (b[1] * ph as f32) as usize);
        let (x1, y1) = (((b[2] * pw as f32) as usize).clamp(x0 + 1, pw), ((b[3] * ph as f32) as usize).clamp(y0 + 1, ph));
        let mut crop = Image { width: x1 - x0, height: y1 - y0, data: Vec::with_capacity((x1 - x0) * (y1 - y0)) };
        for y in y0..y1 {
            crop.data.extend_from_slice(&disp.data[y * pw + x0..y * pw + x1]);
        }
        let parts = crate::ml::person(&crop).unwrap_or_else(|_| vec![("_none", empty_map())]);
        let b = [x0 as f32 / pw as f32, y0 as f32 / ph as f32, x1 as f32 / pw as f32, y1 as f32 / ph as f32];
        let seg = s.seg.get_or_insert_with(Default::default);
        if seg.subject.is_none() {
            seg.subject = subject;
        }
        seg.parts.extend(parts.into_iter().map(|(n, g)| (format!("person:{n}"), b, g)));
    }
    if crate::ml::available(crate::ml::SUBJECT) {
        for b in shapes.iter().filter_map(|c| c.object_box()) {
            if s.seg.as_ref().is_some_and(|g| g.objects.iter().any(|(ob, _)| *ob == b)) {
                continue;
            }
            let g = object_selection(&s.preview, &b).map_err(|e| format!("{e:#}"))?;
            let seg = s.seg.get_or_insert_with(Default::default);
            // Keyed by the requested box; the pixel-snapped crop differs by under a pixel.
            seg.objects.push((b, g));
        }
    }
    if crate::ml::available(crate::ml::PICK_ENCODER) && crate::ml::available(crate::ml::PICK_DECODER) {
        let picks: Vec<Vec<[f32; 3]>> = shapes.iter().filter_map(|c| match c { Shape::Points { points } if !points.is_empty() => Some(points.clone()), _ => None }).collect();
        for p in picks {
            pick_selection(s, &p).map_err(|e| format!("{e:#}"))?;
        }
    }
    let keys = erase_keys(r);
    let mut base: Option<Image> = None;
    for (i, (key, layer)) in keys.iter().enumerate() {
        if s.patches.contains_key(key) {
            continue;
        }
        // Each layer is filled on top of the ones before it.
        let src = base.get_or_insert_with(|| {
            let mut img = s.full.clone();
            for (k, _) in &keys[..i] {
                if let Some(Some(p)) = s.patches.get(k) {
                    p.composite(&mut img, (s.full.width, s.full.height));
                }
            }
            img
        });
        let object = if !layer.points.is_empty() {
            let points = layer.points.clone();
            Some(pick_selection(s, &points).map_err(|e| format!("AI 지우기: {e:#}"))?)
        } else {
            match layer.object {
                Some(b) => Some((b, object_selection(&s.preview, &b).map_err(|e| format!("AI 지우기: {e:#}"))?)),
                None => None,
            }
        };
        let source = layer.source.map(|o| (o, layer.heal));
        let patch = crate::erase::compute_with(src, &layer.strokes, object.as_ref().map(|(b, g)| (b, g)), source, layer.variant, &|img, m| crate::ml::inpaint(img, m))
            .map_err(|e| format!("AI 지우기: {e:#}"))?;
        if let Some(p) = &patch {
            p.composite(src, (s.full.width, s.full.height));
        }
        s.patches.insert(key.clone(), patch);
    }
    Ok(())
}

fn ctx<'a>(s: &'a Session, r: &Recipe) -> crate::pipeline::Ctx<'a> {
    crate::pipeline::Ctx {
        seg: s.seg.clone().unwrap_or_default(),
        patches: erase_keys(r).iter().filter_map(|(k, _)| s.patches.get(k).and_then(|p| p.as_ref())).collect(),
        full: (s.full.width, s.full.height),
    }
}

/// Prepare + render `img` (the full photo or a downscaled copy of it).
fn render(s: &mut Session, r: &Recipe, which: Which) -> Result<Image, String> {
    prepare(s, r)?;
    let c = ctx(s, r);
    Ok(match which {
        Which::Preview => crate::pipeline::apply_ctx(r, &s.preview, &c),
        Which::Full => crate::pipeline::apply_ctx(r, &s.full, &c),
        Which::Small(n) => crate::pipeline::apply_ctx(r, &s.preview.downscale(n), &c),
    })
}

#[derive(Clone, Copy)]
enum Which {
    Preview,
    Full,
    Small(usize),
}

#[unsafe(no_mangle)]
pub extern "C" fn acg_last_error() -> *mut c_char {
    LAST_ERROR.with(|l| l.borrow().as_ref().map(|c| out_string(c.to_string_lossy().into_owned())))
        .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// `s` must come from this library.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

/// Open a photo. `preview_size` is the long side of the interactive preview.
/// # Safety
/// `path` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_open(path: *const c_char, preview_size: u32) -> *mut Session {
    let Some(path) = in_str(path) else { set_error("invalid path"); return std::ptr::null_mut() };
    match io::load(path) {
        Ok(full) => {
            // Lens correction is on by default for RAW, like a camera's own JPEG. A JPEG/PNG
            // from a camera is already corrected in-camera, so it opens untouched (on demand
            // only): correcting it again brightened the corners of the "original".
            let raw = io::is_raw(Path::new(path));
            let lens = crate::lensprofile::read_shot(Path::new(path)).and_then(|s| crate::lensprofile::find(&s));
            let lens_on = raw && lens.is_some();
            let full = match (&lens, lens_on) { (Some(p), true) => crate::lensprofile::apply(&full, p), _ => full };
            let preview = full.downscale(preview_size.max(64) as usize);
            let look = if raw { crate::raw_look::camera_look(Path::new(path), &full) } else { None };
            let view = opening_view(&preview, raw, &look);
            Box::into_raw(Box::new(Session { full, preview, seg: None, pick: None, patches: Default::default(), rgba: Vec::new(), thumb: Vec::new(), path: path.to_string(), lens, lens_on, look, view }))
        }
        Err(e) => { set_error(format!("{e:#}")); std::ptr::null_mut() }
    }
}

/// # Safety
/// `s` must come from `acg_open` and not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_close(s: *mut Session) {
    if !s.is_null() {
        drop(Box::from_raw(s));
    }
}

/// Full-resolution size.
/// # Safety
/// `s` must be a live session.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_size(s: *const Session, w: *mut u32, h: *mut u32) {
    let s = &*s;
    *w = s.full.width as u32;
    *h = s.full.height as u32;
}

/// Render the preview with a recipe. Returns a pointer to RGBA8 pixels valid until the
/// next render call on this session; writes the dimensions.
/// # Safety
/// `s` must be a live session; out pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_render_preview(s: *mut Session, recipe_json: *const c_char, w: *mut u32, h: *mut u32) -> *const u8 {
    let s = &mut *s;
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null() } };
    let out = match render(s, &r, Which::Preview) { Ok(o) => o, Err(e) => { set_error(e); return std::ptr::null() } };
    to_rgba(&out, &mut s.rgba);
    *w = out.width as u32;
    *h = out.height as u32;
    s.rgba.as_ptr()
}

/// Render a small thumbnail (long side `size`) with a recipe, for template/candidate strips.
/// Pointer valid until the next thumbnail call on this session.
/// # Safety
/// As `acg_render_preview`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_render_thumb(s: *mut Session, recipe_json: *const c_char, size: u32, w: *mut u32, h: *mut u32) -> *const u8 {
    let s = &mut *s;
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null() } };
    let out = match render(s, &r, Which::Small(size.max(16) as usize)) { Ok(o) => o, Err(e) => { set_error(e); return std::ptr::null() } };
    to_rgba(&out, &mut s.thumb);
    *w = out.width as u32;
    *h = out.height as u32;
    s.thumb.as_ptr()
}

/// Export at full resolution. Format from the extension: .jpg (quality), .png / .tif (16-bit).
/// Returns 0 on success.
/// # Safety
/// `s` live; strings valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_export(s: *mut Session, recipe_json: *const c_char, path: *const c_char, jpeg_quality: u32) -> i32 {
    let s = &mut *s;
    let Some(path) = in_str(path) else { set_error("invalid path"); return -1 };
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return -1 } };
    let p = Path::new(path);
    let fmt = match io::Format::from_path(p) {
        io::Format::Jpeg(_) => io::Format::Jpeg(jpeg_quality.clamp(1, 100) as u8),
        f => f,
    };
    let out = match render(s, &r, Which::Full) { Ok(o) => o, Err(e) => { set_error(e); return -1 } };
    match io::save(&out, p, fmt) {
        Ok(()) => 0,
        Err(e) => { set_error(format!("{e:#}")); -1 }
    }
}

/// Export with finishing options (JSON `io::ExportOptions`: size, sharpening, watermark).
/// # Safety
/// As `acg_export`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_export_with(s: *mut Session, recipe_json: *const c_char, path: *const c_char, options_json: *const c_char) -> i32 {
    let s = &mut *s;
    let Some(path) = in_str(path) else { set_error("invalid path"); return -1 };
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return -1 } };
    let o: io::ExportOptions = match in_str(options_json).map(serde_json::from_str).unwrap_or(Ok(Default::default())) {
        Ok(o) => o,
        Err(e) => { set_error(format!("options: {e}")); return -1 }
    };
    let p = Path::new(path);
    let fmt = match io::Format::from_path(p) {
        io::Format::Jpeg(_) => io::Format::Jpeg(o.quality.clamp(1, 100)),
        f => f,
    };
    let out = match render(s, &r, Which::Full) { Ok(o) => o, Err(e) => { set_error(e); return -1 } };
    match io::finish(out, &o).and_then(|img| io::save(&img, p, fmt)) {
        Ok(()) => 0,
        Err(e) => { set_error(format!("{e:#}")); -1 }
    }
}

/// JSON: {"stats": {...}, "candidates": [recipe, ...]}
/// # Safety
/// `s` live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_auto_candidates(s: *const Session) -> *mut c_char {
    let s = &*s;
    let (stats, cands) = analysis::candidates(&s.view);
    out_string(serde_json::json!({ "stats": stats, "candidates": cands }).to_string())
}

/// Fit a look to this photo (see `adapt`). `base_json` is the edit the look is layered
/// on (normally the auto baseline + the user's geometry). Returns
/// `{"recipe": …, "report": {"strength", "change", "notes"}}`.
/// # Safety
/// `s` live; strings valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_adapt_look(s: *const Session, base_json: *const c_char, look_json: *const c_char) -> *mut c_char {
    let s = &*s;
    let base = match parse_recipe(base_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let look = match parse_recipe(look_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let stats = analysis::analyze(&s.view);
    // Geometry changes framing only; measure on the framed preview.
    let framed = if base.has_geometry() { crate::pipeline::geometry(&base, &s.preview) } else { s.preview.clone() };
    let geo_free = Recipe { angle: 0.0, rotate90: 0, flip_h: false, flip_v: false, crop: None, ..base.clone() };
    let (mut r, rep) = crate::adapt::adapt(&look, &geo_free, &stats, &framed);
    r.angle = base.angle;
    r.rotate90 = base.rotate90;
    r.flip_h = base.flip_h;
    r.flip_v = base.flip_v;
    r.crop = base.crop;
    out_string(serde_json::json!({ "recipe": r, "report": rep }).to_string())
}

/// JSON array of built-in templates.
#[unsafe(no_mangle)]
pub extern "C" fn acg_presets() -> *mut c_char {
    out_string(serde_json::to_string(&presets::all()).unwrap_or_default())
}

/// Build a recipe that makes the photo (as edited by `base_json`) look like the
/// reference image. Returns the combined recipe JSON (base + matching LUT).
/// # Safety
/// `s` live; strings valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_match_reference(s: *const Session, base_json: *const c_char, reference_path: *const c_char, strength: f32) -> *mut c_char {
    let s = &*s;
    let Some(rp) = in_str(reference_path) else { set_error("invalid path"); return std::ptr::null_mut() };
    let base = match parse_recipe(base_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let reference = match io::load(rp) { Ok(i) => i, Err(e) => { set_error(format!("{e:#}")); return std::ptr::null_mut() } };
    let src = apply(&Recipe { lut: None, ..base.clone() }, &s.preview);
    let ref_disp = io::linear_to_display(&reference.downscale(800));
    let m = matching::match_reference(&src, &ref_disp, strength);
    let mut out = base;
    out.name = "참조 스타일".into();
    out.lut = m.lut;
    out.lut_strength = 1.0;
    out_string(out.to_json())
}

/// Encode a small JPEG of the current photo (with recipe) for sending to an AI model.
/// Returns base64 text.
/// # Safety
/// `s` live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_ai_thumbnail_b64(s: *mut Session, recipe_json: *const c_char, size: u32) -> *mut c_char {
    let s = &mut *s;
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let out = match render(s, &r, Which::Small(size.max(64) as usize)) { Ok(o) => o, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let rgb: Vec<u8> = out.data.iter().flat_map(|p| p.map(|v| (v * 255.0 + 0.5) as u8)).collect();
    let mut buf = Vec::new();
    use image::ImageEncoder;
    if let Err(e) = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut buf, 85)
        .write_image(&rgb, out.width as u32, out.height as u32, image::ExtendedColorType::Rgb8)
    {
        set_error(e);
        return std::ptr::null_mut();
    }
    out_string(base64(&buf))
}

/// Small JPEG (base64) of a photo file, for sending to the AI when sorting photos.
/// # Safety
/// `path` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_photo_thumb_b64(path: *const c_char, size: u32) -> *mut c_char {
    let Some(p) = in_str(path) else { set_error("path: null"); return std::ptr::null_mut() };
    let img = match io::load_display(std::path::Path::new(p)) { Ok(i) => i, Err(e) => { set_error(format!("{e:#}")); return std::ptr::null_mut() } };
    let n = size.clamp(64, 1024);
    let small = img.resize(n, n, image::imageops::FilterType::Triangle).to_rgb8();
    let mut buf = Vec::new();
    use image::ImageEncoder;
    if let Err(e) = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut buf, 80)
        .write_image(small.as_raw(), small.width(), small.height(), image::ExtendedColorType::Rgb8)
    {
        set_error(e);
        return std::ptr::null_mut();
    }
    out_string(base64(&buf))
}

/// AI detail on the original photo, saved as a 16-bit PNG at `out_path`: `mode` 0 = noise
/// reduction (`strength` 0..1), 2 = 2x bigger, 4 = 4x bigger; `fast` != 0 = the fast model. 0 = ok.
/// # Safety
/// `s` live; `out_path` a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_enhance(s: *const Session, mode: u32, strength: f32, fast: u32, out_path: *const c_char) -> i32 {
    let s = &*s;
    let Some(out) = in_str(out_path) else { set_error("null"); return -1 };
    let model: &dyn Fn(&Image) -> anyhow::Result<Image> = if fast != 0 { &crate::ml::upscale4_fast } else { &crate::ml::upscale4 };
    let res = match mode {
        0 => crate::enhance::denoise(&s.full, strength, model),
        m => crate::enhance::super_resolution(&s.full, m as usize, model),
    }
    .and_then(|img| io::save(&img, out, io::Format::Png16));
    match res {
        Ok(()) => 0,
        Err(e) => { set_error(format!("{e:#}")); -1 }
    }
}

/// Progress of the running enhance, 0..=1000.
#[unsafe(no_mangle)]
pub extern "C" fn acg_enhance_progress() -> u32 {
    crate::enhance::PROGRESS.load(std::sync::atomic::Ordering::Relaxed)
}

/// "Camera" profile of the RAW photo at `path` (opened in `s`): JSON CameraLook or "null".
/// # Safety
/// `s` live; `path` a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_camera_look(s: *const Session, path: *const c_char) -> *mut c_char {
    let s = &*s;
    let Some(p) = in_str(path) else { set_error("path: null"); return std::ptr::null_mut() };
    // Measured at open (same file); fall back to measuring now for another path.
    let look = if p == s.path { s.look.clone() } else { io::is_raw(std::path::Path::new(p)).then(|| crate::raw_look::camera_look(std::path::Path::new(p), &s.full)).flatten() };
    out_string(serde_json::to_string(&look).unwrap_or_else(|_| "null".into()))
}

/// Merge photos into one: `kind` 0 = HDR, 1 = panorama. `paths_json` = ["...", ...] in
/// shooting order; the result is saved as a 16-bit PNG at `out_path`. 0 = ok.
/// # Safety
/// Valid C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_merge(kind: u32, paths_json: *const c_char, out_path: *const c_char) -> i32 {
    let (Some(paths), Some(out)) = (in_str(paths_json), in_str(out_path)) else { set_error("null"); return -1 };
    let run = || -> anyhow::Result<()> {
        let paths: Vec<String> = serde_json::from_str(paths)?;
        anyhow::ensure!(paths.len() <= 12, "한 번에 12장까지 합칠 수 있어요");
        let frames = paths.iter().map(|p| io::load(std::path::Path::new(p))).collect::<anyhow::Result<Vec<_>>>()?;
        let focal35 = (|| {
            let f = std::fs::File::open(&paths[0]).ok()?;
            let ex = exif::Reader::new().read_from_container(&mut std::io::BufReader::new(f)).ok()?;
            ex.get_field(exif::Tag::FocalLengthIn35mmFilm, exif::In::PRIMARY)?.value.get_uint(0).map(|v| v as f32)
        })();
        let mut img = if kind == 0 { crate::merge::hdr(&frames)? } else { crate::merge::panorama(&frames, focal35)? };
        // Fit the brightest highlights (99.9th percentile) under white: 16 bits keep the shadows.
        let mut l: Vec<f32> = img.data.iter().step_by(13).map(|c| c[0].max(c[1]).max(c[2])).collect();
        let k = (l.len() * 999 / 1000).min(l.len() - 1);
        l.select_nth_unstable_by(k, f32::total_cmp);
        let top = l[k];
        if top > 1.0 {
            img.data.iter_mut().for_each(|p| *p = p.map(|v| (v / top).clamp(0.0, 1.0)));
        }
        io::save(&img, out, io::Format::Png16)
    };
    match run() {
        Ok(()) => 0,
        Err(e) => { set_error(format!("{e:#}")); -1 }
    }
}

/// Dust / blemish spots on the original photo: JSON [{u, v, r, du, dv}] (see spots::Spot).
/// # Safety
/// `s` live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_find_spots(s: *const Session, strength: f32) -> *mut c_char {
    let s = &*s;
    out_string(serde_json::to_string(&crate::spots::find(&s.full, strength, 60)).unwrap_or_else(|_| "[]".into()))
}

/// Auto upright for the photo as turned/flipped by `recipe_json`: {"angle", "vertical"}.
/// # Safety
/// `s` live; `recipe_json` a valid C string or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_auto_upright(s: *const Session, recipe_json: *const c_char) -> *mut c_char {
    let s = &*s;
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let oriented = crate::pipeline::geometry(&Recipe { rotate90: r.rotate90, flip_h: r.flip_h, flip_v: r.flip_v, ..Default::default() }, &s.preview);
    let (angle, vertical) = crate::upright::auto_upright(&oriented);
    out_string(serde_json::json!({ "angle": angle, "vertical": vertical }).to_string())
}

/// JSON photo statistics (for AI prompts and UI).
/// # Safety
/// `s` live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_analyze(s: *const Session) -> *mut c_char {
    let s = &*s;
    out_string(serde_json::to_string(&analysis::analyze(&s.view)).unwrap_or_default())
}

/// Load a .cube LUT file as a template recipe (JSON).
/// # Safety
/// `path` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_load_cube(path: *const c_char) -> *mut c_char {
    let Some(path) = in_str(path) else { set_error("invalid path"); return std::ptr::null_mut() };
    let text = match std::fs::read_to_string(path) { Ok(t) => t, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    match crate::lut::Lut3d::parse_cube(&text) {
        Ok(lut) => {
            let name = Path::new(path).file_stem().and_then(|s| s.to_str()).unwrap_or("LUT").to_string();
            out_string(Recipe { lut: Some(lut), lut_strength: 1.0, ..Recipe::named(&name) }.to_json())
        }
        Err(e) => { set_error(format!("{e:#}")); std::ptr::null_mut() }
    }
}

/// Folder of the lensfun lens database (XML files).
/// # Safety
/// `dir` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_set_lens_dir(dir: *const c_char) {
    if let Some(d) = in_str(dir) {
        crate::lensprofile::set_dir(Path::new(d));
    }
}

/// JSON {"name": lens, "on": bool} of the automatic lens correction, or "null".
/// # Safety
/// `s` live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_lens_info(s: *const Session) -> *mut c_char {
    let s = &*s;
    let v = s.lens.as_ref().map(|p| serde_json::json!({"name": p.name, "on": s.lens_on}));
    out_string(v.map_or("null".into(), |v| v.to_string()))
}

/// Turn the automatic lens correction on or off (re-reads the photo). 0 = ok.
/// # Safety
/// `s` live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_set_lens_correction(s: *mut Session, on: u32) -> i32 {
    let s = &mut *s;
    let on = on != 0 && s.lens.is_some();
    if on == s.lens_on {
        return 0;
    }
    let full = match io::load(&s.path) { Ok(i) => i, Err(e) => { set_error(format!("{e:#}")); return -1 } };
    s.full = match (&s.lens, on) { (Some(p), true) => crate::lensprofile::apply(&full, p), _ => full };
    s.preview = s.full.downscale(s.preview.width.max(s.preview.height));
    s.view = opening_view(&s.preview, io::is_raw(Path::new(&s.path)), &s.look);
    s.seg = None;
    s.pick = None;
    s.patches.clear();
    s.lens_on = on;
    0
}

/// Where the local AI model files are (the app downloads them there).
/// # Safety
/// `dir` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_set_model_dir(dir: *const c_char) {
    if let Some(d) = in_str(dir) {
        crate::ml::set_model_dir(d);
    }
}

/// Open a local AI model in the background so its first use is fast:
/// 0 = subject, 1 = sky, 2 = erase. Returns 0 on success.
#[unsafe(no_mangle)]
pub extern "C" fn acg_ml_warmup(kind: u32) -> i32 {
    use crate::ml::*;
    let name = match kind { 0 => SUBJECT, 1 => SKY, 3 => PICK_ENCODER, 4 => PICK_DECODER, _ => INPAINT };
    if !available(name) { return -1 }
    match warmup(name) { Ok(()) => 0, Err(e) => { set_error(format!("{e:#}")); -1 } }
}

/// JSON {"subject": bool, "sky": bool, "erase": bool}: which AI models are installed.
#[unsafe(no_mangle)]
pub extern "C" fn acg_models() -> *mut c_char {
    use crate::ml::*;
    out_string(serde_json::json!({
        "subject": available(SUBJECT), "sky": available(SKY), "erase": available(INPAINT),
        "pick_encoder": available(PICK_ENCODER), "pick_decoder": available(PICK_DECODER), "pick": available(PICK_ENCODER) && available(PICK_DECODER),
        "depth": available(DEPTH), "scene": available(SCENE), "face": available(FACE), "upscale": available(crate::ml::UPSCALE), "upscale_fast": available(crate::ml::UPSCALE_FAST),
        "search_vision": available(SEARCH_VISION), "search_text": available(SEARCH_TEXT), "search_tokenizer": available(SEARCH_TOKENIZER),
        "search": crate::search::model_available(), "ocr": crate::search::ocr::available(),
    }).to_string())
}

/// Overlay of mask `index` on the preview (RGBA, red with alpha = mask weight), for
/// showing where a mask acts. Pointer valid until the next thumbnail call.
/// # Safety
/// As `acg_render_preview`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_render_mask(s: *mut Session, recipe_json: *const c_char, index: u32, w: *mut u32, h: *mut u32) -> *const u8 {
    let s = &mut *s;
    let mut r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null() } };
    let i = index as usize;
    if i >= r.masks.len() { set_error("no such mask"); return std::ptr::null() }
    let mut layer = r.masks[i].clone();
    layer.amount = 1.0;
    r.masks.truncate(i);
    if let Err(e) = prepare(s, &Recipe { masks: vec![layer.clone()], ..r.clone() }) { set_error(e); return std::ptr::null() }
    let c = ctx(s, &r);
    let out = crate::pipeline::apply_ctx(&r, &s.preview, &c);
    let (ow, oh) = (out.width, out.height);
    let (sw, sh) = (s.preview.width as f32, s.preview.height as f32);
    let l = sw.max(sh);
    let map = crate::pipeline::source_uv(&r, s.preview.width, s.preview.height, ow, oh);
    let m = crate::mask::weights(&layer, ow, oh, (sw / l, sh / l), &map, &out.data, &c.seg);
    s.thumb.clear();
    s.thumb.extend_from_slice(&mask_overlay(&m, ow, oh));
    *w = ow as u32;
    *h = oh as u32;
    s.thumb.as_ptr()
}

/// Mask weights -> premultiplied RGBA overlay: a light red tint inside and a crisp white
/// outline along the edge, so the selected area stands out like a phone's object select.
/// (Flutter reads raw RGBA as premultiplied: straight color with low alpha would tint the
/// whole photo red.)
fn mask_overlay(m: &[f32], w: usize, h: usize) -> Vec<u8> {
    let at = |x: usize, y: usize| m[y * w + x].clamp(0.0, 1.0);
    let mut out = Vec::with_capacity(w * h * 4);
    let t = (w.max(h) / 500).max(1);
    for y in 0..h {
        for x in 0..w {
            let v = at(x, y);
            // Edge: inside and a neighbor (t px away) outside, at the 0.5 level.
            let inside = v >= 0.5;
            let edge = (x >= t && (at(x - t, y) >= 0.5) != inside)
                || (x + t < w && (at(x + t, y) >= 0.5) != inside)
                || (y >= t && (at(x, y - t) >= 0.5) != inside)
                || (y + t < h && (at(x, y + t) >= 0.5) != inside);
            if edge && inside {
                out.extend_from_slice(&[255, 255, 255, 255]);
            } else {
                let a = v * 0.5;
                let px = [255.0 * a, 64.0 * a, 96.0 * a, 255.0 * a].map(|c| (c + 0.5) as u8);
                out.extend_from_slice(&px);
            }
        }
    }
    out
}

fn base64(data: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut s = String::with_capacity(data.len().div_ceil(3) * 4);
    for c in data.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        s.push(T[(n >> 18) as usize & 63] as char);
        s.push(T[(n >> 12) as usize & 63] as char);
        s.push(if c.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
        s.push(if c.len() > 2 { T[n as usize & 63] as char } else { '=' });
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mask_overlay_is_clear_outside_and_outlined() {
        // Nothing selected: fully transparent (premultiplied), no red tint over the photo.
        assert!(mask_overlay(&[0.0; 16], 4, 4).iter().all(|&v| v == 0));
        // A selected square gets a white edge and a light tint inside.
        let mut m = vec![0.0f32; 100];
        for y in 3..7 { for x in 3..7 { m[y * 10 + x] = 1.0; } }
        let o = mask_overlay(&m, 10, 10);
        assert_eq!(&o[(3 * 10 + 3) * 4..(3 * 10 + 3) * 4 + 4], &[255, 255, 255, 255]);
        let c = &o[(4 * 10 + 4) * 4..(4 * 10 + 4) * 4 + 4];
        assert!(c[3] > 0 && c[0] <= c[3] && c[1] <= c[3]);
        assert_eq!(&o[0..4], &[0, 0, 0, 0]);
    }

    #[test]
    fn base64_known() {
        assert_eq!(base64(b"Man"), "TWFu");
        assert_eq!(base64(b"Ma"), "TWE=");
        assert_eq!(base64(b"M"), "TQ==");
    }

    #[test]
    fn session_roundtrip() {
        let dir = std::env::temp_dir().join("acg_ffi_test");
        std::fs::create_dir_all(&dir).unwrap();
        let src = dir.join("in.png");
        let mut img = Image::new(128, 96);
        for (i, p) in img.data.iter_mut().enumerate() {
            let v = (i % 128) as f32 / 128.0;
            *p = [v, 0.3, 1.0 - v];
        }
        io::save(&io::linear_to_display(&img), &src, io::Format::Png16).unwrap();
        let cpath = CString::new(src.to_str().unwrap()).unwrap();
        unsafe {
            let s = acg_open(cpath.as_ptr(), 64);
            assert!(!s.is_null());
            let (mut w, mut h) = (0u32, 0u32);
            let recipe = CString::new(presets::film().to_json()).unwrap();
            let px = acg_render_preview(s, recipe.as_ptr(), &mut w, &mut h);
            assert!(!px.is_null());
            assert_eq!((w, h), (64, 48));
            let c = acg_auto_candidates(s);
            let v: serde_json::Value = serde_json::from_str(CStr::from_ptr(c).to_str().unwrap()).unwrap();
            assert!(v["candidates"].as_array().unwrap().len() >= 5);
            acg_string_free(c);
            let m = acg_match_reference(s, std::ptr::null(), cpath.as_ptr(), 0.8);
            assert!(!m.is_null());
            acg_string_free(m);
            let out = CString::new(dir.join("out.tif").to_str().unwrap()).unwrap();
            assert_eq!(acg_export(s, recipe.as_ptr(), out.as_ptr(), 100), 0);
            acg_close(s);
        }
    }
}

/// Photo organizer: measure photos. `paths_json` is a JSON array of paths; `cache_dir`
/// (may be null) receives JPEG previews for TIFFs. Returns {"metrics":[...],"errors":[...]}.
/// # Safety
/// Strings must be valid C strings or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_cull_measure(paths_json: *const c_char, cache_dir: *const c_char) -> *mut c_char {
    let paths: Vec<String> = match in_str(paths_json).map(serde_json::from_str) {
        Some(Ok(p)) => p,
        _ => { set_error("paths: invalid JSON"); return std::ptr::null_mut() }
    };
    let (metrics, errors) = crate::cull::measure_all(&paths, in_str(cache_dir));
    out_string(serde_json::json!({ "metrics": metrics, "errors": errors }).to_string())
}

/// Photo organizer: group measured photos into bursts and pick the best frames.
/// Returns a JSON array of groups.
/// # Safety
/// `metrics_json` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_cull_group(metrics_json: *const c_char) -> *mut c_char {
    let ms: Vec<crate::cull::Metrics> = match in_str(metrics_json).map(serde_json::from_str) {
        Some(Ok(m)) => m,
        Some(Err(e)) => { set_error(format!("metrics: {e}")); return std::ptr::null_mut() }
        None => { set_error("metrics: null"); return std::ptr::null_mut() }
    };
    out_string(serde_json::to_string(&crate::cull::group(ms)).unwrap_or_default())
}

/// Finishing check for an automatic edit (see `polish`): fixes clipped highlights,
/// crushed shadows, over-saturated colors and unnatural skin. `base_json` is the
/// physical baseline the edit was built on (may be empty).
/// Returns `{"recipe": …, "notes": ["…"]}`.
/// # Safety
/// `s` live; strings valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_polish(s: *const Session, recipe_json: *const c_char, base_json: *const c_char) -> *mut c_char {
    let s = &*s;
    let r = match parse_recipe(recipe_json) { Ok(r) => r, Err(e) => { set_error(e); return std::ptr::null_mut() } };
    let base = match in_str(base_json) {
        Some(b) if !b.trim().is_empty() => match Recipe::from_json(b) { Ok(b) => Some(b), Err(e) => { set_error(e); return std::ptr::null_mut() } },
        _ => None,
    };
    let stats = analysis::analyze(&s.view);
    let (out, notes) = crate::polish::polish(&r, base.as_ref(), &s.preview, &stats);
    out_string(serde_json::json!({ "recipe": out, "notes": notes }).to_string())
}

/// Shooting info (EXIF) of a photo file as JSON (see photoinfo::PhotoInfo). Never fails:
/// a file without EXIF still gives its name, size and format.
/// # Safety
/// `path` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_photo_info(path: *const c_char) -> *mut c_char {
    let Some(p) = in_str(path) else { set_error("path: null"); return std::ptr::null_mut() };
    out_string(serde_json::to_string(&crate::photoinfo::read(Path::new(p))).unwrap_or_else(|_| "{}".into()))
}

/// Read the invisible watermark of a photo file: {"text": "..."} when it carries an ACG mark,
/// {"text": null} when not (or it was cropped). Null on a read error.
/// # Safety
/// `path` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_read_mark(path: *const c_char) -> *mut c_char {
    let Some(p) = in_str(path) else { set_error("path: null"); return std::ptr::null_mut() };
    match io::load_display(Path::new(p)) {
        Ok(img) => out_string(serde_json::json!({ "text": crate::watermark::read(&io::linear_to_display(&io::from_dynamic(&img))) }).to_string()),
        Err(e) => { set_error(format!("{e:#}")); std::ptr::null_mut() }
    }
}

/// Photo search: index photos (image embedding when the search model is installed, text
/// inside the photo via Windows OCR) into `index_dir`. Already indexed photos are skipped.
/// Returns {"indexed": n, "errors": [...]}.
/// # Safety
/// Strings must be valid C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_search_index(paths_json: *const c_char, index_dir: *const c_char) -> *mut c_char {
    let paths: Vec<String> = match in_str(paths_json).map(serde_json::from_str) {
        Some(Ok(p)) => p,
        _ => { set_error("paths: invalid JSON"); return std::ptr::null_mut() }
    };
    let Some(dir) = in_str(index_dir) else { set_error("index_dir: null"); return std::ptr::null_mut() };
    let (n, errors) = crate::search::index(&paths, Path::new(dir));
    out_string(serde_json::json!({ "indexed": n, "errors": errors }).to_string())
}

/// Photo search: similarity of every photo in `paths_json` to `query` (local model) plus
/// the text read inside each photo. Returns [{"path", "sim": float|null, "ocr", "indexed"}].
/// # Safety
/// Strings must be valid C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn acg_search_query(query: *const c_char, paths_json: *const c_char, index_dir: *const c_char) -> *mut c_char {
    let paths: Vec<String> = match in_str(paths_json).map(serde_json::from_str) {
        Some(Ok(p)) => p,
        _ => { set_error("paths: invalid JSON"); return std::ptr::null_mut() }
    };
    let (Some(q), Some(dir)) = (in_str(query), in_str(index_dir)) else { set_error("query: null"); return std::ptr::null_mut() };
    match crate::search::query(q, &paths, Path::new(dir)) {
        Ok(hits) => out_string(serde_json::to_string(&hits).unwrap_or_else(|_| "[]".into())),
        Err(e) => { set_error(format!("{e:#}")); std::ptr::null_mut() }
    }
}
