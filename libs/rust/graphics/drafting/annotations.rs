use core::borrow::Borrow;
use core::iter;

use kurbo::{Affine, Point, Shape, Vec2};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::{Anchor, Baseline};
use rasm_drawing::{Element, Placement, PositiveLength};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::errors::indexed;
use crate::graphics::{located, stroked};
use crate::legends::Legend;
use crate::marks::Mark;
use crate::symbols::Instance;
use crate::tables::Table;
use crate::terminators::Terminator;
use crate::text::{Label, Lettering, Note, Typesetter};
use crate::tolerances::FeatureControl;
use crate::{DraftingError, Graphics, dimensions, leaders, legends, marks, notation, symbols, tables, text};

// --- [TYPES] ---------------------------------------------------------------------------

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

impl Style {
    pub(crate) fn mask(&self, shape: impl Shape) -> Result<Region, DraftingError> { Region::new(shape, FillRule::NonZero, self.tolerance).map_err(DraftingError::from) }

    pub(crate) fn stroke(&self, shape: impl Shape) -> Result<Element, DraftingError> { stroked(shape.into_path(self.tolerance.get()), &self.pen, None) }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Content {
    Label(Label),
    Symbol(Instance),
    Control(FeatureControl),
}

impl Content {
    pub(crate) fn draw(
        &self,
        typesetter: &mut Typesetter,
        style: &Style,
        placement: Placement,
        at: Point,
        anchor: Anchor,
        baseline: Baseline,
        width: Option<PositiveFinite>,
    ) -> Result<Graphics, NEVec<DraftingError>> {
        match self {
            Self::Label(label) => label.draw(typesetter, style, at, Vec2::new(1.0, 0.0), anchor, baseline, iter::chain(width, label.max_advance).min(), label.frame),
            Self::Symbol(instance) => symbols::draw(typesetter, style, placement, instance, placement.inverse() * at, None),
            Self::Control(control) => control.draw(typesetter, style, placement, placement.inverse() * at).and_then(|frame| {
                let shift = at.y - frame.bounds(Affine::IDENTITY).center().y;
                frame.transformed(Affine::translate((0.0, shift)))
            }),
        }
    }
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

impl Annotation {
    pub fn render(&self, typesetter: &mut Typesetter, style: &Style, placement: Placement) -> Result<Graphics, NEVec<DraftingError>> {
        match self {
            Self::Note(Note { at, angle, anchor, baseline, label }) => {
                let (point, direction) = located(placement, *at, *angle);
                text::labelled(typesetter, style, label, point, direction, *anchor, *baseline)
            }
            Self::Dimension(dimension) => dimensions::draw(typesetter, style, placement, dimension),
            Self::FeatureControl(control) => control.draw(typesetter, style, placement, control.at),
            Self::Leader(leader) => leaders::draw(typesetter, style, placement, leader),
            Self::Mark(mark) => marks::draw(typesetter, style, placement, mark),
            Self::Symbol(instance) => symbols::draw(typesetter, style, placement, instance, instance.at, None),
            Self::Legend(legend) => legends::draw(typesetter, style, placement, legend),
            Self::Table(table) => tables::draw(typesetter, style, placement, table),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Drawing {
    pub graphics: Vec<Graphics>,
    pub mask: Region,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn draw<I>(typesetter: &mut Typesetter, style: &Style, placement: Placement, annotations: I) -> Result<Drawing, NEVec<DraftingError>>
where I: IntoIterator<Item: Borrow<Annotation>> {
    let graphics = indexed::<_, Vec<_>>(annotations.into_iter().map(|annotation| annotation.borrow().render(typesetter, style, placement)))?;
    let mask = Region::union(graphics.iter().flat_map(|drawn| &drawn.masks), style.tolerance).map_err(DraftingError::from)?;
    Ok(Drawing { graphics, mask })
}
