use core::iter;
use core::num::NonZero;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use enum_map::{EnumMap, enum_map};
use imagesize::{ImageSize, blob_size};
use indexmap::IndexMap;
use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect, Shape, Size};
use linesweeper::BinaryOp;
use nonempty_collections::{IntoIteratorExt as _, IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::pages::{self, Destination, Link, Page};
use rasm_drawing::{Content, Element, Placement, PositiveLength, Region, Resolution, Side, Visibility, cleanup, regions};
use strict_num::NormalizedF64;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::ratio::ratio;
use validated::Validated;

use crate::symbols::Instance;
use crate::text::Typesetter;
use crate::{Annotation, DraftingError, Drawing, Geometry, Graphics, Lookup, Style, Subject, bounds, draw, validated, within};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum, derive_more::Display)]
pub enum Usage {
    Print,
    View,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum)]
pub enum Mention {
    Number,
    Sheet,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Sheet {
    pub size: Size,
    pub style: Arc<Style>,
    pub viewports: IndexMap<Arc<str>, Viewport>,
    pub layers: BTreeMap<Arc<str>, Layer> = BTreeMap::new(),
    pub links: Vec<Link> = Vec::new(),
    pub fields: BTreeMap<Arc<str>, Arc<str>> = BTreeMap::new(),
}

#[derive(Debug, Clone)]
pub struct Set {
    pub mut(self) layers: IndexMap<Arc<str>, EnumMap<Usage, Visibility>>,
    pub mut(self) sheets: IndexMap<Arc<str>, Sheet>,
    targets: HashMap<Arc<str>, (EnumMap<Mention, Arc<str>>, Destination)>,
}

impl Set {
    pub fn new(layers: IndexMap<Arc<str>, EnumMap<Usage, Visibility>>, sheets: IndexMap<Arc<str>, Sheet>) -> Result<Self, NEVec<DraftingError>> {
        let viewports = sheets
            .iter()
            .enumerate()
            .flat_map(|(index, (key, sheet))| {
                sheet.viewports.iter().enumerate().map(move |(position, (name, viewport))| {
                    (
                        Arc::clone(name),
                        (
                            enum_map! {
                                Mention::Number => Arc::from((position + 1).to_string()),
                                Mention::Sheet => Arc::clone(key),
                            },
                            Destination::Page { index, area: viewport.boundary.as_ref().map(Shape::bounding_box) },
                        ),
                    )
                })
            })
            .collect::<Vec<_>>();
        let targets = viewports.iter().rev().cloned().collect::<HashMap<_, _>>();
        let duplicates = viewports
            .iter()
            .filter_map(|(name, (mentions, _))| {
                let first = &targets[name].0[Mention::Sheet];
                (*first != mentions[Mention::Sheet]).then(|| DraftingError::Duplicate { name: Arc::clone(name), sheets: [Arc::clone(first), Arc::clone(&mentions[Mention::Sheet])] })
            })
            .map(Err::<(), _>)
            .collect::<Validated<(), _>>();
        let unresolved = |content: &BTreeMap<Arc<str>, Layer>| {
            content
                .iter()
                .flat_map(|(name, Layer { references, .. })| {
                    (!layers.contains_key(name)).then(|| DraftingError::Unknown { lookup: Lookup::Layer, name: Arc::clone(name) }).into_iter().chain(
                        references
                            .iter()
                            .filter(|reference| !targets.contains_key(&reference.view))
                            .map(|reference| DraftingError::Unknown { lookup: Lookup::Viewport, name: Arc::clone(&reference.view) }),
                    )
                })
                .map(Err::<(), _>)
                .collect::<Validated<(), _>>()
        };
        let containers = sheets
            .iter()
            .map(|(key, sheet)| {
                within(
                    &Subject::Named { lookup: Lookup::Sheet, name: Arc::clone(key) },
                    iter::once(unresolved(&sheet.layers))
                        .chain(sheet.viewports.iter().map(|(name, viewport)| within(&Subject::Named { lookup: Lookup::Viewport, name: Arc::clone(name) }, unresolved(&viewport.layers).ok())))
                        .collect::<Validated<(), _>>()
                        .ok(),
                )
            })
            .collect::<Validated<(), _>>();
        duplicates.map2(containers, |(), ()| Self { layers, sheets, targets }).ok()
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Fit {
    Contain(Rect),
    Density { origin: Point, density: Resolution },
}

#[derive(Debug, Clone)]
pub struct Viewport {
    pub placement: Placement,
    pub scale: pages::Scale,
    pub boundary: Option<Region> = None,
    pub layers: BTreeMap<Arc<str>, Layer> = BTreeMap::new(),
}

#[derive(Debug, Clone)]
pub struct Layer {
    pub elements: Vec<Element> = Vec::new(),
    pub annotations: Vec<Annotation> = Vec::new(),
    pub references: Vec<Reference> = Vec::new(),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Reference {
    pub view: Arc<str>,
    pub marker: Instance,
    pub mentions: EnumMap<Mention, Option<Arc<str>>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn raster(bytes: Arc<[u8]>, fit: Fit, unit: PositiveLength, opacity: NormalizedF64) -> Result<Element, DraftingError> {
    let size @ ImageSize { width, height } = blob_size(&bytes)?;
    let count = |pixels: usize| u32::try_from(pixels).ok().and_then(NonZero::new).map(|counted| f64::from(counted.get()));
    let (across, down) = count(width).zip(count(height)).ok_or(DraftingError::Raster(size))?;
    let extent = match fit {
        Fit::Contain(frame) => frame.abs().inscribed_rect_with_aspect_ratio(across / down),
        Fit::Density { origin, density } => {
            let per = (*unit * *density).get::<ratio>();
            Rect::from_origin_size(origin, (across / per, down / per))
        }
    };
    Ok(Element::Placed { content: Content::Raster(bytes), placement: Placement::try_new(Affine::map_unit_square(extent))?, opacity })
}

pub fn compose(typesetter: &mut Typesetter, set: Set) -> Result<Vec<Page>, NEVec<DraftingError>> {
    let Set { layers: table, sheets, targets } = set;
    let visible_for = |usage| EnumMap::from_fn(|channel| if channel == usage { Visibility::Visible } else { Visibility::Hidden });
    let usage_names = Iterator::try_collect::<HashMap<_, _>>(&mut table
        .iter()
        .filter(|(_, states)| states.values().all(|&state| state == Visibility::Visible))
        .scan(table.keys().map(|name| name.to_lowercase()).collect::<HashSet<_>>(), |occupied, (name, _)| {
            Some(
                EnumMap::from_fn(|usage| {
                    let base = format!("{name} ({usage})");
                    iter::once(base.clone())
                        .chain((2..=usize::MAX).map(|ordinal| format!("{base} {ordinal}")))
                        .find(|candidate| occupied.insert(candidate.to_lowercase()))
                        .map(Arc::<str>::from)
                        .ok_or(DraftingError::Geometry(Geometry::Domain))
                })
                .try_map(|_, derived| derived)
                .map(|derived| (name, derived)),
            )
        }))?;
    let order = table
        .iter()
        .flat_map(|(name, states)| iter::once((name, *states)).chain(usage_names.get(name).into_iter().flat_map(|names| names.iter().map(|(usage, channel_name)| (channel_name, visible_for(usage))))))
        .enumerate()
        .map(|(index, (name, states))| (name, (index, states)))
        .collect::<HashMap<_, _>>();
    let mut drawn = |style: &Style, viewport: Option<&pages::Viewport>, layers: BTreeMap<Arc<str>, Layer>| -> Result<_, NEVec<DraftingError>> {
        let placement = viewport.map_or(Ok(Placement::default()), pages::affine).map_err(DraftingError::from)?;
        let boundary = viewport.and_then(|flat| flat.boundary.as_ref());
        let frame = boundary.map(Shape::bounding_box);
        let marked = layers
            .into_iter()
            .filter_map(|(key, layer)| table.get_full(&key).map(|(index, name, states)| (index, name, states, layer)))
            .sorted_by_key(|&(index, ..)| index)
            .map(|(_, name, states, Layer { elements: model, annotations, references })| {
                let drawing = references
                    .into_iter()
                    .map(|Reference { view, marker, mentions }| -> Result<_, DraftingError> {
                        let (texts, destination) = targets.get(&view).ok_or_else(|| DraftingError::Unknown { lookup: Lookup::Viewport, name: Arc::clone(&view) })?;
                        Ok((
                            Annotation::Symbol(Instance {
                                slots: marker.slots.into_iter().chain(mentions.into_iter().filter_map(|(mention, slot)| slot.map(|slot| (slot, Arc::clone(&texts[mention]))))).collect(),
                                ..marker
                            }),
                            destination.clone(),
                        ))
                    })
                    .process_results(|linked| linked.unzip::<_, _, Vec<_>, Vec<_>>())
                    .map_err(NEVec::from)
                    .and_then(|(symbols, destinations)| draw(typesetter, style, placement, iter::chain(&annotations, &symbols)).map(|drawn| (drawn, destinations)));
                within(&Subject::Named { lookup: Lookup::Layer, name: Arc::clone(name) }, drawing).map(|(Drawing { graphics, mask }, destinations)| {
                    let links =
                        graphics.iter().skip(annotations.len()).zip(destinations).map(|(graphics, destination)| Link { area: bounds(graphics, Affine::IDENTITY), destination }).collect::<Vec<_>>();
                    (name, states, model, graphics.into_iter().flat_map(|Graphics { elements, .. }| elements).collect::<Vec<_>>(), links, mask)
                })
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        let trims = EnumMap::from_fn(|usage| {
            marked
                .iter()
                .filter(|(_, states, .., mask)| states[usage] == Visibility::Visible && !mask.contours.is_empty())
                .map(|(.., mask)| mask)
                .try_into_nonempty_iter()
                .map(|masks| -> Result<_, DraftingError> {
                    let region = regions::boolean(&Region::default(), masks, BinaryOp::Union, style.tolerance)?.transform(Placement::try_new(placement.inverse())?)?;
                    let tolerance = StrictlyPositiveFinite::new(style.tolerance.get() / placement.determinant().abs().sqrt())?;
                    Ok((region, tolerance))
                })
                .transpose()
        })
        .try_map(|_, trim| trim)?;
        marked
            .into_iter()
            .map(|(name, states, model, paper, links, _)| {
                let clipped = |usage: Usage, elements: Vec<Element>| match &trims[usage] {
                    Some((region, tolerance)) => cleanup::clip(elements, region, Side::Outside, *tolerance).map_err(|errors| errors.into_nonempty_iter().map(DraftingError::from).collect()),
                    None => Ok(elements),
                };
                let layer = |label: &Arc<str>, visibility: &EnumMap<Usage, Visibility>, elements: Vec<Element>| {
                    (!elements.is_empty()).then(|| pages::Layer { name: Arc::clone(label), print: visibility[Usage::Print], view: visibility[Usage::View], elements })
                };
                let distributed = |printing: Vec<Element>, viewing: Vec<Element>| match (printing, viewing) {
                    (shared, other) if shared == other => vec![layer(name, states, shared)],
                    (print, view) => [(Usage::Print, print), (Usage::View, view)].into_iter().map(|(usage, elements)| layer(&usage_names[name][usage], &visible_for(usage), elements)).collect(),
                };
                let linework = match (states[Usage::Print], states[Usage::View]) {
                    (Visibility::Hidden, Visibility::Hidden) => Ok(vec![layer(name, states, model)]),
                    (Visibility::Visible, Visibility::Hidden) => clipped(Usage::Print, model).map(|elements| vec![layer(name, states, elements)]),
                    (Visibility::Hidden, Visibility::Visible) => clipped(Usage::View, model).map(|elements| vec![layer(name, states, elements)]),
                    (Visibility::Visible, Visibility::Visible) if trims[Usage::Print] == trims[Usage::View] => clipped(Usage::Print, model).map(|elements| vec![layer(name, states, elements)]),
                    (Visibility::Visible, Visibility::Visible) => validated(clipped(Usage::Print, model.clone())).map2(validated(clipped(Usage::View, model)), distributed).ok(),
                };
                within(&Subject::Named { lookup: Lookup::Layer, name: Arc::clone(name) }, linework).map(|linework| {
                    let paper = match boundary {
                        Some(region) if !paper.is_empty() => vec![Element::Clip { region: region.clone(), keep: Side::Inside, elements: paper.into() }],
                        Some(_) | None => paper,
                    };
                    (linework, layer(name, states, paper), links)
                })
            })
            .collect::<Validated<(Vec<_>, Vec<_>, Vec<Vec<_>>), _>>()
            .ok()
            .map(|(model, paper, links)| {
                (
                    model.into_iter().flatten().flatten().collect::<Vec<_>>(),
                    paper.into_iter().flatten().collect::<Vec<_>>(),
                    links
                        .into_iter()
                        .flatten()
                        .filter_map(|Link { area, destination }| {
                            frame.map_or(Some(area), |frame| Some(area.intersect(frame)).filter(|clipped| !clipped.is_zero_area())).map(|area| Link { area, destination })
                        })
                        .collect::<Vec<_>>(),
                )
            })
    };
    sheets
        .into_iter()
        .map(|(key, Sheet { size, style, viewports: placed, layers: content, links, fields })| {
            let paper = validated(drawn(&style, None, content));
            let viewed = placed
                .into_iter()
                .map(|(name, Viewport { placement, scale, boundary, layers: model })| {
                    let flat = pages::Viewport { boundary, placement, scale, layers: Vec::new() };
                    within(
                        &Subject::Named { lookup: Lookup::Viewport, name },
                        drawn(&style, Some(&flat), model).map(|(linework, framed, linked)| (pages::Viewport { layers: linework, ..flat }, framed, linked)),
                    )
                })
                .collect::<Validated<Vec<_>, _>>();
            let page = paper.map2(viewed, |(linework, annotation, derived), views| {
                let (flat, framed, linked) = views.into_iter().collect::<(Vec<_>, Vec<_>, Vec<_>)>();
                Page {
                    size,
                    unit: style.unit,
                    viewports: flat,
                    layers: framed
                        .into_iter()
                        .flatten()
                        .chain(linework)
                        .chain(annotation)
                        .map(|pages::Layer { name, elements, .. }| (name, elements))
                        .into_group_map()
                        .into_iter()
                        .filter_map(|(name, groups)| {
                            order.get(&name).map(|&(index, states)| {
                                (index, pages::Layer { name, print: states[Usage::Print], view: states[Usage::View], elements: groups.into_iter().flatten().collect() })
                            })
                        })
                        .sorted_by_key(|&(index, _)| index)
                        .map(|(_, layer)| layer)
                        .collect(),
                    links: iter::chain(links, linked.into_iter().flatten()).chain(derived).collect(),
                    fields,
                }
            });
            within(&Subject::Named { lookup: Lookup::Sheet, name: key }, page.ok())
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}
