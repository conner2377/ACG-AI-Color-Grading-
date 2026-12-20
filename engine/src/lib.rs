//! photo-grade engine: non-destructive, high-precision color grading core.
//!
//! All processing happens in 32-bit float. Edits are described by a [`Recipe`]
//! (pure parameters), so presets, auto-grading, reference matching and AI
//! requests all produce recipes that apply losslessly at full resolution.

pub mod adapt;
pub mod analysis;
pub mod color;
pub mod cull;
pub mod enhance;
pub mod erase;
pub mod ffi;
pub mod io;
pub mod local;
pub mod lut;
pub mod mask;
pub mod matching;
pub mod lensblur;
pub mod merge;
pub mod ml;
pub mod spots;
pub mod upright;
pub mod watermark;
pub mod pipeline;
pub mod photoinfo;
pub mod polish;
pub mod presets;
pub mod lensprofile;
pub mod raw_look;
pub mod recipe;
pub mod search;

pub use pipeline::{apply, Image};
pub use recipe::Recipe;
