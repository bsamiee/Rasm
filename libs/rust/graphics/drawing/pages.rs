use core::num::NonZero;
use std::collections::BTreeMap;
use std::sync::Arc;

use kurbo::{Affine, Rect, Size};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use stacksafe::StackSafe;
use validated::Validated;

use crate::coordinates::Mapping;
use crate::regions::Region;
use crate::{Element, LineworkError, Placement, PositiveLength, Side, Visibility};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Scale {
    pub paper: NonZero<u32>,
    pub model: NonZero<u32>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Layer {
    pub name: Arc<str>,
    pub print: Visibility = Visibility::Visible,
    pub view: Visibility = Visibility::Visible,
    pub elements: Vec<Element>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Viewport {
    pub boundary: Option<Region>,
    pub placement: Placement,
    pub scale: Scale,
    pub layers: Vec<Layer>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Destination {
    Uri(Arc<str>),
    Page { index: usize, area: Option<Rect> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Link {
    pub area: Rect,
    pub destination: Destination,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Page {
    pub size: Size,
    pub unit: PositiveLength,

    pub viewports: Vec<Viewport> = Vec::new(),
    pub layers: Vec<Layer> = Vec::new(),
    pub links: Vec<Link> = Vec::new(),

    pub fields: BTreeMap<Arc<str>, Arc<str>> = BTreeMap::new(),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn paper(viewport: Viewport) -> Result<Vec<Layer>, NEVec<LineworkError>> {
    let mapping = Mapping::new(affine(&viewport)?);
    let Viewport { boundary, layers, .. } = viewport;
    layers
        .into_iter()
        .map(|Layer { name, print, view, elements }| {
            let placed = match mapping {
                Some(mapping) => mapping.elements(elements).ok(),
                None => Ok(elements),
            };
            match placed {
                Ok(placed) => Ok(Layer {
                    name,
                    print,
                    view,
                    elements: match &boundary {
                        Some(region) => vec![Element::Clip { region: region.clone(), keep: Side::Inside, elements: placed.into() }],
                        None => placed,
                    },
                }),
                Err(errors) => Err(LineworkError::Layer { name, errors: errors.into_nonempty_iter().map(StackSafe::new).collect() }),
            }
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

pub fn affine(viewport: &Viewport) -> Result<Placement, LineworkError> {
    Placement::try_new(*viewport.placement * Affine::scale(f64::from(viewport.scale.paper.get()) / f64::from(viewport.scale.model.get())))
}
