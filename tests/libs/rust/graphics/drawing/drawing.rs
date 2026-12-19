#![feature(array_try_map, cmp_minmax, default_field_values, deref_patterns)]

use std::sync::Arc;

use color::OpaqueColor;
use errors::Failure;
use kurbo::{Line, Point, Shape as _, Vec2};
use linebender_resource_handle::{Blob, FontData};
use nonempty_collections::nev;
use rasm_drawing::hatches::{Descriptor, Family, Pattern};
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::{Glyph, GlyphRun};
use rasm_drawing::{Color, Path, Placement, Target};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::ConstZero as _;
use uom::si::f64::Angle;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-4);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn line_path(start: impl Into<Point>, end: impl Into<Point>) -> Result<Path, linesweeper::Error> { Path::try_new(Line::new(start, end).to_path(TOLERANCE.get())) }

const fn srgb(rgb: [f32; 3]) -> Color { Color::Srgb(OpaqueColor::new(rgb)) }

fn pen(rgb: [f32; 3]) -> Pen { Pen { width: as_const!(PositiveFinite, 0.25), color: srgb(rgb), .. } }

fn horizontal_pattern(target: Target) -> Result<Pattern, Failure> {
    let family = Family::try_new(Descriptor { angle: Angle::ZERO, origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?;
    Ok(Pattern { families: nev![family], target })
}

fn sample_glyph_run(target: Target, placement: Placement) -> GlyphRun {
    GlyphRun {
        font: FontData::new(Blob::from(Vec::new()), 0),
        family: Arc::from("fixture"),
        size: as_const!(StrictlyPositiveFinite, 3.5),
        variations: Arc::from([]),
        glyphs: vec![Glyph { id: 17, cluster: (0..1).into(), advance: Vec2::new(2.0, 0.0), offset: Vec2::ZERO }],
        text: Arc::from("A"),
        placement,
        target,
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cleanup;
mod errors;
mod hatches;
mod pages;
mod primitives;
mod regions;
mod strokes;
mod views;
