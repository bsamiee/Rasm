#![feature(array_try_map, cmp_minmax, default_field_values, integer_casts)]

use core::cmp;

use kurbo::{Point, Shape};
use rasm_bench::{Case, Refuse as _, Refused, digest, must};
use rasm_drawing::strokes::Pen;
use rasm_drawing::{Cmyk, Color, Element, Path};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [MODULES] -------------------------------------------------------------------------

mod drafting;
mod drawing;
mod views;

// --- [VALUES] --------------------------------------------------------------------------

const GRID: f64 = 16.0;
const INK: Color = Color::Cmyk(Cmyk { cyan: 0, magenta: 0, yellow: 0, black: 100 });
const ROW: u32 = 128;
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.001);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn stroke_paths(elements: &[Element]) -> impl Iterator<Item = &Path> + Clone {
    elements.iter().filter_map(|element| match element {
        Element::Stroke { path, .. } => Some(path),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    })
}

fn key(ends: [Point; 2]) -> Option<[u64; 4]> {
    let [first, second] = ends.try_map(|point| {
        [point.x, point.y].try_map(|value| {
            let grid = (value * GRID).round();
            ((value - grid / GRID).abs() <= 2.0 * TOLERANCE.get()).then_some((grid + 0.0).to_bits())
        })
    })?;
    let [[x0, y0], [x1, y1]] = cmp::minmax(first, second);
    Some([x0, y0, x1, y1])
}

fn ordered_keys<const N: usize>(keys: impl IntoIterator<Item = Option<[u64; N]>>, fact: &'static str) -> Result<Vec<[u64; N]>, Refused> {
    let mut keys = keys.into_iter().collect::<Option<Vec<_>>>().or_refuse(fact)?;
    keys.sort_unstable();
    Ok(keys)
}

fn key_digest<const N: usize>(keys: &[[u64; N]]) -> u64 { digest(keys.iter().flatten().map(|word| word.to_le_bytes())) }

// --- [FIXTURES] ------------------------------------------------------------------------

fn grid_origin(index: u32, pitch: f64) -> Point { Point::new(f64::from(index % ROW) * pitch, f64::from(index / ROW) * pitch) }

fn stroke(shape: impl Shape, pen: Pen) -> Element { Element::Stroke { path: must(Path::try_new(shape.into_path(TOLERANCE.get()))), pen, linetype: None } }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn cases() -> impl Iterator<Item = Case> { drawing::cases().chain(views::cases()).chain(drafting::cases()) }
