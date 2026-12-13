use core::iter;
use core::num::NonZero;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use acadrust::entities::{Entity as _, EntityType, Viewport, ViewportStatusFlags};
use acadrust::objects::{Dictionary, Layout, ObjectType, PlotPaperUnits, PlotRotation};
use acadrust::sheet_set::{CUSTOM_SHEET_PROP, LayoutReference, SheetSetDatabase, custom_properties, set_custom_property};
use acadrust::tables::normalize_name;
use acadrust::{CadDocument, Handle, Vector3};
use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::pages::{self, Page};
use rasm_drawing::{Placement, PositiveLength, Region};
use strum::VariantNames as _;
use uom::si::f64::Length;
use uom::si::length::millimeter;
use uom::si::ratio::ratio;
use validated::Validated;

use crate::linework::{self, Authoring, Context, Projection, curves};
use crate::{CadError, Operation, Refusal, Subject, Unit};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(strum::IntoStaticStr, strum::VariantNames)]
enum SheetField {
    Number,
    Title,
    #[strum(serialize = "Desc")]
    Description,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFERENCE: &str = "Layout";

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn pages(document: &mut CadDocument, projection: &Projection, sheets: Option<(&SheetSetDatabase, &str)>) -> Result<Vec<(Arc<str>, Page)>, NEVec<CadError>> {
    let model = linework::insertion_unit(document, projection)?;
    let space = document.header.model_space_block_handle;
    let millimeters = PositiveLength::try_new(Length::from(Unit::Millimeters)).ok();
    document
        .objects
        .values()
        .filter_map(|object| match object {
            ObjectType::Layout(layout) if layout.block_record != space => Some(layout.clone()),
            _ => None,
        })
        .sorted_by_key(|layout| layout.tab_order)
        .map(|layout| -> Result<_, NEVec<CadError>> {
            let (printed, unit) = match PlotPaperUnits::from_code(layout.plot_paper_units) {
                PlotPaperUnits::Inches => Some(Unit::Inches),
                PlotPaperUnits::Millimeters => Some(Unit::Millimeters),
                PlotPaperUnits::Pixels => None,
            }
            .zip(millimeters)
            .ok_or_else(|| NEVec::new(CadError::Refused { subject: Subject::Record { handle: layout.handle, kind: "LAYOUT" }, reason: Refusal::Units }))?;
            let factor = (*model / *unit).get::<ratio>();
            let turn = (0..PlotRotation::from_code(layout.plot_rotation).to_code()).fold(Affine::IDENTITY, |turned, _| Affine::new([0.0, 1.0, -1.0, 0.0, 0.0, 0.0]) * turned);
            let plotted = turn.transform_rect_bbox(Rect::from_origin_size(Point::ORIGIN, (layout.paper_width, layout.paper_height)));
            let paper = Context {
                frame: Affine::translate((-plotted.x0, plotted.y1))
                    * Affine::FLIP_Y
                    * turn
                    * Affine::translate((layout.plot_margin_left + layout.plot_origin_x, layout.plot_margin_bottom + layout.plot_origin_y))
                    * Affine::scale((Length::from(printed) / *unit).get::<ratio>() * layout.plot_scale_numerator / layout.plot_scale_denominator),
                unit,
                table: projection.plot_styles.iter().find(|table| table.name.eq_ignore_ascii_case(&layout.plot_style_sheet)),
                viewport: None,
                drafting: None,
                view_height: layout.max_extents.1 - layout.min_extents.1,
            };
            let block = document.block_records.iter().find(|record| record.handle == layout.block_record).map(|record| record.name.clone());
            let ports = block
                .iter()
                .flat_map(|block| document.entities_in_block(block))
                .filter_map(|entity| match entity {
                    EntityType::Viewport(viewport) if viewport.id > 1 && viewport.is_on() => Some(viewport.clone()),
                    _ => None,
                })
                .collect::<Vec<_>>();
            let sheet = sheets
                .and_then(|(database, drawing)| database.sheet_for(drawing, Some(&layout.name)))
                .filter(|sheet| sheet.named(REFERENCE).and_then(|reference| reference.prop("Name")).is_some_and(|name| name.eq_ignore_ascii_case(&layout.name)));
            let fields = sheet.map_or_default(|sheet| {
                SheetField::VARIANTS
                    .iter()
                    .filter_map(|&field| sheet.prop(field).map(|value| (Arc::from(field), Arc::from(value))))
                    .chain(custom_properties(sheet).into_iter().map(|(field, value, _)| (Arc::from(field), Arc::from(value))))
                    .collect()
            });
            let drawn = block.map_or_else(|| Ok(Vec::new()), |block| linework::projected(document, &block, &paper, projection)).map_or_else(Validated::Fail, Validated::Good);
            let viewports = ports
                .iter()
                .map(|viewport| {
                    let subject = Subject::Record { handle: viewport.common.handle, kind: viewport.entity_type() };
                    let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
                    let mapped = match viewport.view_direction {
                        Vector3 { x: 0.0, y: 0.0, z } if z > 0.0 => Placement::try_new(
                            paper.frame
                                * Affine::translate((viewport.center.x, viewport.center.y))
                                * Affine::scale(viewport.scale())
                                * Affine::translate((-viewport.view_center.x, -viewport.view_center.y))
                                * Affine::rotate(viewport.twist_angle)
                                * Affine::translate((-viewport.view_target.x, -viewport.view_target.y))
                                * Affine::scale(factor.recip()),
                        )
                        .map_err(misshapen),
                        Vector3 { .. } => Err(CadError::Refused { subject: subject.clone(), reason: Refusal::View }),
                    }
                    .and_then(|mapped| {
                        let geometric = mapped.determinant().abs().sqrt();
                        let nearest = |proportion: f64| NonZero::new(proportion.round().to_int_saturating()).unwrap_or(NonZero::<u32>::MIN);
                        let scale = match document.viewport_annotation_scale(viewport.common.handle).and_then(|handle| document.objects.get(&handle)) {
                            Some(ObjectType::Scale(stated))
                                if (stated.paper_units / stated.drawing_units - geometric).abs() <= f64::EPSILON * 64.0 * geometric
                                    && let [Some(paper_units), Some(drawing_units)] = [stated.paper_units, stated.drawing_units]
                                        .map(|value| NonZero::new(value.to_int_saturating::<u32>()).filter(|whole| f64::from(whole.get()).total_cmp(&value).is_eq())) =>
                                pages::Scale { paper: paper_units, model: drawing_units },
                            _ => pages::Scale { paper: nearest(geometric), model: nearest(geometric.recip()) },
                        };
                        Placement::try_new(*mapped * Affine::scale(f64::from(scale.model.get()) / f64::from(scale.paper.get()))).map(|placement| (placement, scale)).map_err(misshapen)
                    });
                    let boundary = match document.get_entity(viewport.clip_boundary_handle) {
                        Some(clip) => curves::path(clip, paper.frame, projection.tolerance)
                            .and_then(|outline| outline.ok_or(Refusal::Unsupported))
                            .map_err(|reason| CadError::Refused { subject: Subject::Record { handle: clip.common().handle, kind: clip.as_entity().entity_type() }, reason }),
                        None => Ok(Rect::from_center_size((viewport.center.x, viewport.center.y), (viewport.width, viewport.height)).path_elements(0.0).map(|element| paper.frame * element).collect()),
                    }
                    .and_then(|outline| Region::new(outline, FillRule::NonZero, projection.tolerance).map_err(misshapen));
                    let inner = Context {
                        frame: Affine::scale(factor),
                        viewport: Some(viewport),
                        drafting: document.header.paper_space_linetype_scaling.then(|| paper.frame.determinant().abs().sqrt()),
                        view_height: viewport.view_height,
                        ..paper
                    };
                    let layers = linework::projected(document, "*Model_Space", &inner, projection).map_or_else(Validated::Fail, Validated::Good);
                    Validated::from(mapped).map3(Validated::from(boundary), layers, |(placement, scale), boundary, layers| pages::Viewport { boundary: Some(boundary), placement, scale, layers })
                })
                .collect::<Validated<Vec<_>, _>>();
            drawn.map2(viewports, |layers, viewports| (Arc::<str>::from(layout.name), Page { size: plotted.size(), unit, viewports, layers, fields, .. })).ok()
        })
        .map(|page| page.map_or_else(Validated::Fail, Validated::Good))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

pub fn drawing(pages: Vec<(Arc<str>, Page)>, authoring: &Authoring) -> Result<CadDocument, NEVec<CadError>> {
    let mut document = linework::authored(authoring);
    let insertion = Length::from(authoring.unit);
    let mut distinct = Vec::<(pages::Layer, PositiveLength)>::new();
    let mut candidates = HashMap::<_, Vec<usize>>::new();
    let mut indexed = |layer: (pages::Layer, PositiveLength)| {
        let positions = candidates.entry((Arc::clone(&layer.0.name), layer.0.print, layer.0.view)).or_default();
        positions.iter().copied().find(|&position| distinct[position] == layer).unwrap_or_else(|| {
            let position = distinct.len();
            distinct.push(layer);
            positions.push(position);
            position
        })
    };
    let sheets = pages
        .into_iter()
        .map(|(key, Page { size, unit, viewports, layers, .. })| {
            viewports
                .into_iter()
                .enumerate()
                .map(|(index, viewport)| {
                    let misshapen = |source| CadError::Geometry { subject: Subject::Viewport { layout: Arc::clone(&key), index }, source };
                    match pages::affine(&viewport) {
                        Ok(affine) => viewport
                            .layers
                            .into_iter()
                            .map(|layer| {
                                rasm_drawing::rebase(layer.elements, affine).map_or_else(
                                    |errors| Validated::Fail(errors.into_nonempty_iter().map(misshapen).collect()),
                                    |elements| Validated::Good(indexed((pages::Layer { elements, ..layer }, unit))),
                                )
                            })
                            .collect::<Validated<HashSet<_>, _>>()
                            .map(|shown| (viewport.boundary, affine, shown)),
                        Err(source) => Validated::fail(misshapen(source)),
                    }
                })
                .collect::<Validated<Vec<_>, _>>()
                .map(|viewports| (key, size, unit, layers, viewports))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    let first = document.block_records.iter().find(|record| record.is_paper_space()).map(|record| record.layout);
    iter::zip(&sheets, iter::chain([first], iter::repeat(None)))
        .map(|((key, size, unit, ..), existing)| -> Result<(), CadError> {
            let (factor, millimeters) = ((insertion / **unit).get::<ratio>(), (**unit).get::<millimeter>());
            let handle = existing.map_or_else(|| document.add_layout(key).map_err(|source| CadError::Drawing { operation: Operation::Layout(Arc::clone(key)), source }), Ok)?;
            let renamed = [document.header.acad_layout_dict_handle, handle]
                .into_iter()
                .filter_map(|owner| document.objects.remove(&owner).map(|object| (owner, object)))
                .map(|(owner, object)| match object {
                    ObjectType::Dictionary(layouts) => (
                        owner,
                        ObjectType::Dictionary(Dictionary {
                            entries: layouts.entries.into_iter().map(|(name, entry)| (if entry == handle { key.to_string() } else { name }, entry)).collect(),
                            ..layouts
                        }),
                    ),
                    ObjectType::Layout(layout) => (
                        owner,
                        ObjectType::Layout(Layout {
                            name: key.to_string(),
                            paper_width: size.width * millimeters,
                            paper_height: size.height * millimeters,
                            max_limits: (size.width / factor, size.height / factor),
                            plot_paper_units: PlotPaperUnits::Millimeters.to_code(),
                            plot_scale_numerator: insertion.get::<millimeter>(),
                            plot_scale_denominator: 1.0,
                            ..layout
                        }),
                    ),
                    other => (owner, other),
                })
                .collect::<Vec<_>>();
            document.objects.extend(renamed);
            Ok(())
        })
        .collect::<Validated<(), _>>()
        .ok()?;
    let taken = distinct.iter().map(|(layer, _)| normalize_name(&layer.name)).collect::<HashSet<_>>();
    let handles = distinct
        .into_iter()
        .scan((taken, HashSet::new()), |(taken, seen), (layer, unit)| {
            Some((
                pages::Layer {
                    name: if seen.insert(normalize_name(&layer.name)) {
                        layer.name
                    } else {
                        (2..=usize::MAX).map(|repeat| Arc::from(format!("{} {repeat}", layer.name))).find(|name| taken.insert(normalize_name(name))).unwrap_or(layer.name)
                    },
                    ..layer
                },
                unit,
            ))
        })
        .chunk_by(|(_, unit)| *unit)
        .into_iter()
        .map(|(unit, run)| linework::written(&mut document, "Model", run.map(|(layer, _)| layer).collect(), unit, authoring))
        .flatten_ok()
        .collect::<Result<Vec<_>, _>>()?;
    sheets
        .into_iter()
        .map(|(key, size, unit, layers, viewports)| {
            let factor = (insertion / *unit).get::<ratio>();
            let flip = Affine::translate((0.0, size.height)) * Affine::FLIP_Y;
            let drawn = layers
                .into_iter()
                .map(|layer| {
                    Placement::try_new(flip)
                        .map_err(NEVec::new)
                        .and_then(|flip| rasm_drawing::transform(layer.elements, flip))
                        .map_err(|errors| {
                            errors.into_nonempty_iter().map(|source| CadError::Geometry { subject: Subject::Layer { space: Arc::clone(&key), layer: Arc::clone(&layer.name) }, source }).collect()
                        })
                        .map(|elements| pages::Layer { elements, ..layer })
                        .map_or_else(Validated::Fail, Validated::Good)
                })
                .collect::<Validated<Vec<_>, _>>()
                .ok()
                .and_then(|layers| linework::written(&mut document, &key, layers, unit, authoring))
                .map_or_else(Validated::Fail, Validated::Good);
            let paper = Affine::scale(factor.recip()) * flip;
            let ports = viewports
                .into_iter()
                .enumerate()
                .filter_map(|(index, (boundary, affine, shown))| {
                    let refused = |reason| CadError::Refused { subject: Subject::Viewport { layout: Arc::clone(&key), index }, reason };
                    let authored = |source| CadError::Drawing { operation: Operation::Layout(Arc::clone(&key)), source };
                    let mapped = paper * *affine * Affine::scale(factor);
                    let [across, up, sideways, upright, _, _] = mapped.as_coeffs();
                    let (scale, twist) = (Vec2::new(across, up).hypot(), up.atan2(across));
                    let reach = f64::EPSILON * 64.0 * scale;
                    let similar = scale.is_normal() && (across - upright).abs() <= reach && (up + sideways).abs() <= reach;
                    match boundary.as_ref().map(Region::contours) {
                        Some([_, _, ..]) => Some(Err(refused(Refusal::Boundary))),
                        _ if !similar => Some(Err(refused(Refusal::View))),
                        Some([]) => None,
                        Some([contour]) => Some(Ok(boundary.as_ref().and_then(Region::as_rect).map_or_else(|| (contour.path.bounding_box(), Some(&contour.path)), |bounds| (bounds, None)))),
                        None => Some(Ok((Rect::from_origin_size(Point::ORIGIN, size), None))),
                    }
                    .map(|outlined| {
                        let (bounds, outline) = outlined?;
                        let id = i16::try_from(index + 2).map_err(|source| refused(Refusal::from(source)))?;
                        let frame = paper.transform_rect_bbox(bounds);
                        let center = frame.center();
                        let clip = outline
                            .map(|outline| <[EntityType; 1]>::try_from(curves::curves(&(paper * outline))).map_err(|Vec { .. }| refused(Refusal::Boundary)))
                            .transpose()?
                            .map(|[entity]| document.add_entity_to_layout(entity, &key).map_err(authored))
                            .transpose()?;
                        let view = Affine::rotate(twist) * mapped.inverse() * center;
                        document
                            .add_entity_to_layout(
                                EntityType::Viewport(Box::new(
                                    Viewport {
                                        id,
                                        status: ViewportStatusFlags { non_rectangular_clipping: clip.is_some(), ..ViewportStatusFlags::default_on() },
                                        view_center: Vector3::new(view.x, view.y, 0.0),
                                        twist_angle: twist,
                                        frozen_layers: iter::zip(0.., &handles).filter(|(position, _)| !shown.contains(position)).map(|(_, &handle)| handle).collect(),
                                        clip_boundary_handle: clip.unwrap_or(Handle::NULL),
                                        ..Viewport::with_size(Vector3::new(center.x, center.y, 0.0), frame.width(), frame.height())
                                    }
                                    .with_scale(scale),
                                )),
                                &key,
                            )
                            .map(|_| ())
                            .map_err(authored)
                    })
                })
                .collect::<Validated<(), _>>();
            drawn.map2(ports, |_, ()| ())
        })
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| document)
}

#[must_use]
pub fn set(document: &CadDocument, name: &str, drawing: &str, pages: &[(Arc<str>, Page)]) -> SheetSetDatabase {
    let mut database = SheetSetDatabase::new(name, "");
    let parent = database.sheet_set().id().to_owned();
    let layouts = match document.objects.get(&document.header.acad_layout_dict_handle) {
        Some(ObjectType::Dictionary(layouts)) => Some(layouts),
        _ => None,
    };
    pages
        .iter()
        .map(|(key, page)| {
            (
                [SheetField::Number, SheetField::Title, SheetField::Description].map(|field| page.fields.get(<&str>::from(field)).map(AsRef::as_ref)),
                LayoutReference { file_name: drawing.to_owned(), name: key.to_string(), handle: layouts.and_then(|layouts| layouts.get(key)).map_or_default(|handle| format!("{handle:X}")) },
                page,
            )
        })
        .for_each(|([number, title, description], reference, page)| {
            database
                .add_sheet(&parent, number.unwrap_or_default(), title.unwrap_or_default(), description.unwrap_or_default())
                .filter(|sheet| database.set_layout_reference(sheet, REFERENCE, &reference))
                .and_then(|sheet| database.find_mut(&sheet))
                .into_iter()
                .for_each(|element| {
                    page.fields.iter().filter(|(field, _)| !SheetField::VARIANTS.contains(&&***field)).for_each(|(field, value)| set_custom_property(element, field, value, CUSTOM_SHEET_PROP));
                });
        });
    database
}
