#![feature(array_try_map, cmp_minmax, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, float_conversions, integer_casts, mut_restriction)]

use core::borrow::Borrow;

use kurbo::{Affine, Point, Vec2};
use nonempty_collections::NEVec;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::{Anchor, Baseline};
use rasm_drawing::{Placement, PositiveLength};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::error::indexed;
use crate::graphics::transformed;
use crate::legends::Legend;
use crate::marks::Mark;
use crate::symbols::Instance;
use crate::tables::Table;
use crate::terminators::Terminator;
use crate::text::{Label, Lettering, Note, Typesetter};
use crate::tolerances::FeatureControl;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Style {
    pub pen: Pen,
    pub lettering: Lettering,
    pub gap: PositiveFinite,
    pub linear: notation::Linear,
    pub angular: notation::Angular,
    pub dimension: dimensions::Style,
    pub leader: leaders::Style,
    pub arrow: Terminator,
    pub unit: PositiveLength,
    pub tolerance: StrictlyPositiveFinite,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Content {
    Label(Label),
    Symbol(Instance),
    Control(FeatureControl),
}

#[derive(Debug, Clone)]
pub enum Annotation {
    Note(Note),
    Dimension(dimensions::Dimension),
    FeatureControl(FeatureControl),
    Leader(leaders::Leader),
    Mark(Box<Mark>),
    Symbol(Instance),
    Legend(Legend),
    Table(Box<Table>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Drawing {
    pub graphics: Vec<Graphics>,
    pub mask: Region,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn draw<I>(typesetter: &mut Typesetter, style: &Style, placement: Placement, annotations: I) -> Result<Drawing, NEVec<DraftingError>>
where I: IntoIterator<Item: Borrow<Annotation>> {
    let graphics = indexed::<_, Vec<_>, _>(annotations.into_iter().map(|annotation| match annotation.borrow() {
        Annotation::Note(note) => text::draw(typesetter, style, placement, note),
        Annotation::Dimension(dimension) => dimensions::draw(typesetter, style, placement, dimension),
        Annotation::FeatureControl(control) => tolerances::draw(typesetter, style, placement, control, control.at),
        Annotation::Leader(leader) => leaders::draw(typesetter, style, placement, leader),
        Annotation::Mark(mark) => marks::draw(typesetter, style, placement, mark),
        Annotation::Symbol(instance) => symbols::draw(typesetter, style, placement, instance, instance.at, None),
        Annotation::Legend(legend) => legends::draw(typesetter, style, placement, legend),
        Annotation::Table(table) => tables::draw(typesetter, style, placement, table),
    }))?;
    let mask = Region::union(graphics.iter().flat_map(|drawn| &drawn.masks), style.tolerance).map_err(DraftingError::from)?;
    Ok(Drawing { graphics, mask })
}

pub(crate) fn drawn(typesetter: &mut Typesetter, style: &Style, placement: Placement, content: &Content, at: Point, anchor: Anchor, baseline: Baseline) -> Result<Graphics, NEVec<DraftingError>> {
    let base = || placement.inverse() * at;
    match content {
        Content::Label(label) => text::labelled(typesetter, style, label, at, Vec2::new(1.0, 0.0), anchor, baseline),
        Content::Symbol(instance) => symbols::draw(typesetter, style, placement, instance, base(), None),
        Content::Control(control) => tolerances::draw(typesetter, style, placement, control, base()).and_then(|frame| {
            let middle = frame.bounds(Affine::IDENTITY).center().y;
            transformed(frame, Affine::translate((0.0, at.y - middle)))
        }),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod dimensions;
mod error;
mod graphics;
pub mod leaders;
pub mod legends;
pub mod marks;
pub mod notation;
mod paths;
pub mod sheets;
pub mod symbols;
pub mod tables;
pub mod terminators;
pub mod text;
pub mod tolerances;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use error::{Defect, DraftingError, Feature, Geometry, Lookup, Subject};
pub use graphics::Graphics;
