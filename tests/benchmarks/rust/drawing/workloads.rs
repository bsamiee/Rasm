use core::cmp;

use kurbo::Point;
use rasm_bench::Case;
use rasm_drawing::{Cmyk, Color, Element, Path};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.001);
const GRID: f64 = 16.0;
const INK: Color = Color::Cmyk(Cmyk { cyan: 0, magenta: 0, yellow: 0, black: 100 });

// --- [OPERATIONS] ----------------------------------------------------------------------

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

fn stroke_paths(elements: &[Element]) -> impl Iterator<Item = &Path> {
    elements.iter().filter_map(|element| match element {
        Element::Stroke { path, .. } => Some(path),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod drafting;
mod drawing;
mod drawing_views;

pub(crate) fn cases() -> impl Iterator<Item = Case> { drawing::cases().chain(drawing_views::cases()).chain(drafting::cases()) }
