use core::range::Range;
use std::sync::Arc;

use kurbo::Vec2;
use linebender_resource_handle::FontData;
use parlance::{FontFamily, FontFeature, FontVariation};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use typed_floats::{as_const, tf32};
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::{Placement, Target};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Anchor {
    Start,
    Middle,
    End,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Baseline {
    Top,
    Middle,
    Alphabetic,
    Bottom,
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(const_fn, validate(finite, greater_or_equal = 1.0, less_or_equal = 1000.0), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct FontWeight(f32);

impl FontWeight {
    pub const NORMAL: Self = Self::try_new(parlance::FontWeight::NORMAL.value()).ok().unwrap();
}

#[nutype::nutype(validate(predicate = |slant: &Angle| (-Angle::HALF_TURN / 2.0..=Angle::HALF_TURN / 2.0).contains(slant)), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct Slant(Angle);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum FontStyle {
    Normal,
    Italic,
    Oblique { angle: Option<Slant> },
}

impl From<FontStyle> for parlance::FontStyle {
    fn from(value: FontStyle) -> Self {
        match value {
            FontStyle::Normal => Self::Normal,
            FontStyle::Italic => Self::Italic,
            FontStyle::Oblique { angle } => Self::Oblique(angle.map(|slant| slant.into_inner().get::<degree>().cast::<f32>())),
        }
    }
}

impl From<FontWeight> for parlance::FontWeight {
    fn from(value: FontWeight) -> Self { Self::new(value.into_inner()) }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Text {
    pub content: Arc<str>,
    pub family: FontFamily<'static>,
    pub size: StrictlyPositiveFinite,
    pub placement: Placement,
    pub weight: FontWeight = FontWeight::NORMAL,
    pub width: tf32::StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::NORMAL.ratio()),
    pub style: FontStyle = FontStyle::Normal,
    pub anchor: Anchor = Anchor::Start,
    pub baseline: Baseline = Baseline::Alphabetic,
    pub max_advance: Option<PositiveFinite> = None,
    pub line_height: Option<PositiveFinite> = None,
    pub features: Vec<FontFeature> = Vec::new(),
    pub spans: Vec<Span> = Vec::new(),
    pub target: Target = Target::Model,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Span {
    pub range: Range<usize>,
    pub weight: Option<FontWeight> = None,
    pub style: Option<FontStyle> = None,
    pub features: Vec<FontFeature> = Vec::new(),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Glyph {
    pub id: u32,
    pub cluster: Range<usize>,
    pub advance: Vec2,
    pub offset: Vec2,
}

#[derive(Debug, Clone, PartialEq)]
pub struct GlyphRun {
    pub font: FontData,
    pub family: Arc<str>,
    pub size: StrictlyPositiveFinite,
    pub variations: Arc<[FontVariation]>,
    pub glyphs: Vec<Glyph>,
    pub text: Arc<str>,
    pub placement: Placement,
    pub target: Target,
}
