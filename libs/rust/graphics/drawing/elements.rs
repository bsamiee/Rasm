use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use stacksafe::StackSafe;
use strict_num::NormalizedF64;

use crate::hatches::Pattern;
use crate::regions::Region;
use crate::strokes::{Linetype, Pen};
use crate::text::{GlyphRun, Text};
use crate::{Path, Placement};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Side {
    Inside,
    Outside,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Target {
    Model,
    Drafting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, enum_map::Enum)]
pub enum Visibility {
    Visible,
    Hidden,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Cmyk {
    pub cyan: u8,
    pub magenta: u8,
    pub yellow: u8,
    pub black: u8,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Color {
    Srgb(OpaqueColor<Srgb>),
    Cmyk(Cmyk),
    Spot { name: Arc<str>, tint: u8, alternate: Cmyk },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Content {
    Svg(Arc<[u8]>),
    Raster(Arc<[u8]>),
    Pdf { bytes: Arc<[u8]>, page: usize },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Element {
    Stroke {
        path: Path,
        pen: Pen,
        linetype: Option<Linetype>,
    },
    Fill {
        region: Region,
        color: Color,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Hatch {
        region: Region,
        pattern: Pattern,
        placement: Placement,
        pen: Pen,
    },

    Text {
        text: Text,
        color: Color,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Glyphs {
        run: GlyphRun,
        color: Color,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },

    Placed {
        content: Content,
        placement: Placement,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Clip {
        region: Region,
        keep: Side,
        elements: StackSafe<Vec<Self>>,
    },
}
