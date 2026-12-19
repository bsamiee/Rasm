use core::borrow::Borrow;
use std::sync::Arc;

use color::OpaqueColor;
use kurbo::{Line, PathSeg};
use linebender_resource_handle::Blob;
use nonempty_collections::NEVec;
use parlance::{FontFamily, GenericFamily};
use rasm_drafting::notation::{Decimal, Increment, Subdivision};
use rasm_drafting::symbols::{Base, Definition};
use rasm_drafting::terminators::{Arrowhead, Head, IncludedAngle, Terminator};
use rasm_drafting::text::{Lettering, Typesetter};
use rasm_drafting::{Annotation, DraftingError, Drawing, Graphics, Style, draw, leaders};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::GlyphRun;
use rasm_drawing::{Color, Element, Path, Placement, PositiveLength};
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::millimeter;

use crate::errors::Failure;

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Drafting {
    pub(super) typesetter: Typesetter,
    pub(super) style: Style,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Drafting {
    pub(super) fn new() -> Result<Self, Failure> {
        let blobs = typst_assets::fonts().map(|data| Blob::new(Arc::new(data)));
        let generics = [(GenericFamily::Serif, Arc::from("Libertinus Serif")), (GenericFamily::SansSerif, Arc::from("Libertinus Serif")), (GenericFamily::Monospace, Arc::from("DejaVu Sans Mono"))];
        Ok(Self { typesetter: Typesetter::new(blobs, generics, [])?, style: default_style()? })
    }

    pub(super) fn draw(&mut self, annotations: impl IntoIterator<Item: Borrow<Annotation>>) -> Result<Drawing, NEVec<DraftingError>> {
        draw(&mut self.typesetter, &self.style, Placement::default(), annotations)
    }

    pub(super) fn draw_one(&mut self, annotation: Annotation) -> Result<(Vec<Element>, Region), Failure> {
        let Drawing { graphics, mask } = self.draw([annotation])?;
        let [Graphics { elements, .. }] = graphics.try_into().map_err(Failure::Graphics)?;
        Ok((elements, mask))
    }

    pub(super) fn define(&mut self, svg: &[u8], base: &Base) -> Result<Definition, NEVec<DraftingError>> { Definition::new(&mut self.typesetter, svg, base, self.style.unit, self.style.tolerance) }
}

pub(super) fn stroke_path(element: &Element) -> Option<&Path> {
    match element {
        Element::Stroke { path, .. } => Some(path),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

pub(super) fn fill_region(element: &Element) -> Option<&Region> {
    match element {
        Element::Fill { region, .. } => Some(region),
        Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

pub(super) fn glyph_run(element: &Element) -> Option<&GlyphRun> {
    match element {
        Element::Glyphs { run, .. } => Some(run),
        Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

pub(super) fn first_line(path: &Path) -> Option<Line> {
    match path.segments().next()? {
        PathSeg::Line(line) => Some(line),
        PathSeg::Quad(_) | PathSeg::Cubic(_) => None,
    }
}

pub(super) fn glyph_texts(elements: &[Element]) -> impl Iterator<Item = &str> { elements.iter().filter_map(glyph_run).map(|run| run.text.as_ref()) }

pub(super) fn black_pen(width: PositiveFinite) -> Pen { Pen { width, color: Color::Srgb(OpaqueColor::BLACK), .. } }

pub(super) fn default_style() -> Result<Style, Failure> {
    let pen = black_pen(as_const!(PositiveFinite, 0.25));
    let head = Head::Arrow { angle: IncludedAngle::try_new(Angle::new::<degree>(20.0))?, arrowhead: Arrowhead::Filled };
    let terminator = Terminator { size: as_const!(PositiveFinite, 2.5), head, pen: pen.clone() };
    let lettering = Lettering { family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 2.5), color: pen.color.clone(), .. };
    let linear = rasm_drafting::notation::Linear::Decimal {
        unit: rasm_drafting::notation::Unit::<Length>::new::<millimeter>(),
        decimal: Decimal { increment: Increment::try_new(rust_decimal::Decimal::new(1, 1))?, .. },
        ..
    };
    let angular = rasm_drafting::notation::Angular::Sexagesimal { subdivision: Subdivision::Minute, decimal: Decimal { increment: Increment::try_new(rust_decimal::Decimal::ONE)?, .. } };
    Ok(Style {
        pen,
        lettering,
        gap: as_const!(PositiveFinite, 0.75),
        linear,
        angular,
        dimension: rasm_drafting::dimensions::Style { terminator: terminator.clone(), overshoot: as_const!(PositiveFinite, 1.5), .. },
        leader: leaders::Style { terminator: terminator.clone(), landing: as_const!(PositiveFinite, 3.0) },
        arrow: terminator,
        unit: PositiveLength::try_new(Length::new::<millimeter>(1.0))?,
        tolerance: as_const!(StrictlyPositiveFinite, 1.0e-3),
    })
}
