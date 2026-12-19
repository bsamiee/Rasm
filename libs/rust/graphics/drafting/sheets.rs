use core::iter;
use core::num::NonZero;
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use enum_map::{EnumMap, enum_map};
use imagesize::{ImageSize, blob_size};
use indexmap::IndexMap;
use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect, Shape, Size};
use linesweeper::BinaryOp;
use nonempty_collections::{IntoIteratorExt as _, NEVec};
use rasm_drawing::pages::{self, Destination, Link, Page};
use rasm_drawing::regions::{Region, boolean};
use rasm_drawing::{Content, Element, Placement, PositiveLength, Resolution, Side, Visibility, cleanup};
use strict_num::NormalizedF64;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::ratio::ratio;
use validated::Validated;

use crate::error::{validated, within};
use crate::symbols::Instance;
use crate::text::Typesetter;
use crate::{Annotation, DraftingError, Drawing, Geometry, Graphics, Lookup, Style, Subject, draw};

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
        let mut targets = HashMap::new();
        let duplicates = sheets
            .iter()
            .enumerate()
            .flat_map(|(index, (key, sheet))| sheet.viewports.iter().enumerate().map(move |(position, (name, viewport))| (index, key, position, name, viewport)))
            .map(|(index, sheet, position, name, viewport)| match targets.entry(name.clone()) {
                Entry::Vacant(entry) => {
                    entry.insert((
                        enum_map! {
                            Mention::Number => Arc::from((position + 1).to_string()),
                            Mention::Sheet => sheet.clone(),
                        },
                        Destination::Page { index, area: viewport.boundary.as_ref().map(Shape::bounding_box) },
                    ));
                    Ok(())
                }
                Entry::Occupied(entry) => Err(DraftingError::Duplicate { name: name.clone(), sheets: [entry.get().0[Mention::Sheet].clone(), sheet.clone()] }),
            })
            .collect::<Validated<(), _>>();
        let unresolved = |content: &BTreeMap<Arc<str>, Layer>| {
            content
                .iter()
                .flat_map(|(name, Layer { references, .. })| {
                    (!layers.contains_key(name)).then(|| DraftingError::Unknown { lookup: Lookup::Layer, name: name.clone() }).into_iter().chain(
                        references.iter().filter(|reference| !targets.contains_key(&reference.view)).map(|reference| DraftingError::Unknown { lookup: Lookup::Viewport, name: reference.view.clone() }),
                    )
                })
                .map(Err::<(), _>)
                .collect::<Validated<(), _>>()
        };
        let containers = sheets
            .iter()
            .map(|(key, sheet)| {
                within(
                    &Subject::Named { lookup: Lookup::Sheet, name: key.clone() },
                    iter::once(unresolved(&sheet.layers))
                        .chain(sheet.viewports.iter().map(|(name, viewport)| within(&Subject::Named { lookup: Lookup::Viewport, name: name.clone() }, unresolved(&viewport.layers).ok())))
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
    let visible_for = |usage| {
        EnumMap::from_fn(|channel| match (channel, usage) {
            (Usage::Print, Usage::Print) | (Usage::View, Usage::View) => Visibility::Visible,
            (Usage::Print, Usage::View) | (Usage::View, Usage::Print) => Visibility::Hidden,
        })
    };
    let usage_names = table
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
        })
        .collect::<Result<HashMap<_, _>, _>>()?;
    let order = table
        .iter()
        .flat_map(|(name, &states)| iter::once((name, states)).chain(usage_names.get(name).into_iter().flat_map(|names| names.iter().map(|(usage, channel_name)| (channel_name, visible_for(usage))))))
        .enumerate()
        .map(|(index, (name, states))| (name, (index, states)))
        .collect::<HashMap<_, _>>();
    let layered = |label: &Arc<str>, visibility: &EnumMap<Usage, Visibility>, elements: Vec<Element>| {
        (!elements.is_empty()).then(|| pages::Layer { name: label.clone(), print: visibility[Usage::Print], view: visibility[Usage::View], elements })
    };
    let rendered = |name: &Arc<str>, states: &EnumMap<Usage, Visibility>, print, view: Option<Vec<Element>>| match view {
        Some(view) if print != view => [layered(&usage_names[name][Usage::Print], &visible_for(Usage::Print), print), layered(&usage_names[name][Usage::View], &visible_for(Usage::View), view)],
        Some(_) | None => [layered(name, states, print), None],
    };
    let resolve = |Reference { view, mut marker, mentions }: Reference| -> Result<_, DraftingError> {
        let (texts, destination) = targets.get(&view).ok_or_else(|| DraftingError::Unknown { lookup: Lookup::Viewport, name: view.clone() })?;
        marker.slots.extend(mentions.into_iter().filter_map(|(mention, slot)| Some((slot?, texts[mention].clone()))));
        Ok((Annotation::Symbol(marker), destination.clone()))
    };
    let mut annotate = |style: &Style, placement: Placement, Layer { elements: model, annotations, references }: Layer| -> Result<_, NEVec<DraftingError>> {
        let (symbols, destinations) = references.into_iter().map(resolve).process_results(|links| links.unzip::<_, _, Vec<_>, Vec<_>>())?;
        let Drawing { graphics, mask } = draw(typesetter, style, placement, iter::chain(&annotations, &symbols))?;
        let links = graphics.iter().skip(annotations.len()).zip(destinations).map(|(annotation, destination)| Link { area: annotation.bounds(Affine::IDENTITY), destination }).collect::<Vec<_>>();
        let paper = graphics.into_iter().flat_map(|Graphics { elements, .. }| elements).collect::<Vec<_>>();
        Ok((model, paper, links, mask))
    };
    let mut drawn = |style: &Style, viewport: Option<&pages::Viewport>, layers: BTreeMap<Arc<str>, Layer>| -> Result<_, NEVec<DraftingError>> {
        let placement = viewport.map_or(Ok(Placement::default()), pages::affine).map_err(DraftingError::from)?;
        let boundary = viewport.and_then(|flat| flat.boundary.as_ref());
        let frame = boundary.map(Shape::bounding_box);
        let marked = layers
            .into_iter()
            .filter_map(|(key, layer)| table.get_full(&key).map(|(index, name, states)| (index, name, states, layer)))
            .sorted_by_key(|&(index, ..)| index)
            .map(|(_, name, states, layer)| {
                within(&Subject::Named { lookup: Lookup::Layer, name: name.clone() }, annotate(style, placement, layer)).map(|(model, paper, links, mask)| (name, states, model, paper, links, mask))
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        let masks = |usage| marked.iter().filter(move |(_, states, .., mask)| states[usage] == Visibility::Visible && !mask.contours.is_empty()).map(|(.., mask)| mask);
        let union = |usage| masks(usage).try_into_nonempty_iter().map(|masks| Region::union(masks, style.tolerance)).transpose().map_err(DraftingError::from);
        let on_paper = union(Usage::Print)?;
        let on_screen = (!masks(Usage::Print).eq(masks(Usage::View))).then(|| union(Usage::View)).transpose()?;
        let distinct = match (&on_paper, &on_screen) {
            (_, None) | (None, Some(None)) => false,
            (Some(left), Some(Some(right))) if left == right => false,
            (Some(left), Some(Some(right))) if left.bounding_box() == right.bounding_box() => !boolean(left, [right], BinaryOp::Xor, style.tolerance).map_err(DraftingError::from)?.contours.is_empty(),
            _ => true,
        };
        let trim = |region: Region| -> Result<_, DraftingError> {
            let region = region.transform(Placement::try_new(placement.inverse())?)?;
            let tolerance = StrictlyPositiveFinite::new(style.tolerance.get() / placement.determinant().abs().sqrt())?;
            Ok((region, tolerance))
        };
        let print_mask = on_paper.map(trim).transpose()?;
        let view_mask = match on_screen.filter(|_| distinct) {
            Some(region) => Some(region.map(trim).transpose()?),
            None => None,
        };
        let trims = enum_map! { Usage::Print => &print_mask, Usage::View => view_mask.as_ref().unwrap_or(&print_mask) };
        let clipped = |usage: Usage, elements: Vec<Element>| match trims[usage] {
            Some((region, tolerance)) => cleanup::clip(elements, region, Side::Outside, *tolerance).map_err(DraftingError::linework),
            None => Ok(elements),
        };
        marked
            .into_iter()
            .map(|(name, states, model, paper, links, _)| {
                let (printing, viewing) = match (states[Usage::Print], states[Usage::View]) {
                    (Visibility::Hidden, Visibility::Hidden) => (Ok(model), None),
                    (Visibility::Visible, Visibility::Hidden) => (clipped(Usage::Print, model), None),
                    (Visibility::Hidden, Visibility::Visible) => (clipped(Usage::View, model), None),
                    (Visibility::Visible, Visibility::Visible) if !distinct => (clipped(Usage::Print, model), None),
                    (Visibility::Visible, Visibility::Visible) => (clipped(Usage::Print, model.clone()), Some(clipped(Usage::View, model))),
                };
                let paper = match boundary {
                    Some(region) if !paper.is_empty() => vec![Element::Clip { region: region.clone(), keep: Side::Inside, elements: paper.into() }],
                    Some(_) | None => paper,
                };
                let linework = validated(printing).map2(validated(viewing.transpose()), |printing, viewing| (printing, viewing));
                within(&Subject::Named { lookup: Lookup::Layer, name: name.clone() }, linework.ok()).map(|(print, view)| (rendered(name, states, print, view), layered(name, states, paper), links))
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
                            let overlap = area.intersect(frame.unwrap_or(area));
                            (frame.is_none() || !overlap.is_zero_area()).then_some(Link { area: overlap, destination })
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
                            let &(index, states) = order.get(&name)?;
                            Some((index, pages::Layer { name, print: states[Usage::Print], view: states[Usage::View], elements: groups.into_iter().flatten().collect() }))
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
