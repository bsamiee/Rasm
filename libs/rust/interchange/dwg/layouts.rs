use core::iter;
use core::num::NonZero;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use acadrust::entities::{Entity as _, EntityType, Viewport, ViewportStatusFlags};
use acadrust::objects::{ObjectType, PlotPaperUnits, PlotRotation};
use acadrust::sheet_set::{CUSTOM_SHEET_PROP, LayoutReference, SheetSetDatabase, custom_properties, path_key, set_custom_property};
use acadrust::tables::normalize_name;
use acadrust::{CadDocument, DxfError, Handle, Vector3};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::pages::{self, Page};
use rasm_drawing::regions::Region;
use rasm_drawing::{Placement, PositiveLength};
use strum::VariantNames as _;
use uom::si::f64::Length;
use uom::si::length::millimeter;
use uom::si::ratio::ratio;
use validated::Validated;

use crate::curves::NOISE;
use crate::projection::{Context, DrawOrder, Projection, projected};
use crate::{Authoring, CadError, Operation, Refusal, Subject, Unit, curves};

// --- [VALUES] --------------------------------------------------------------------------

const REFERENCE: &str = "Layout";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(strum::IntoStaticStr, strum::VariantNames)]
enum SheetField {
    Number,
    Title,
    #[strum(serialize = "Desc")]
    Description,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn project_pages(document: &mut CadDocument, projection: &Projection, sheets: Option<(&SheetSetDatabase, &str)>) -> Result<Vec<(Arc<str>, Page)>, NEVec<CadError>> {
    let model = projection.insertion_unit(document)?;
    let space = document.header.model_space_block_handle;
    let order = DrawOrder::new(document);
    let millimeters = PositiveLength::try_new(Length::from(Unit::Millimeters)).ok();
    let nearest = |proportion: f64| NonZero::new(proportion.round().to_int_saturating()).unwrap_or(NonZero::<u32>::MIN);
    let whole = |value: f64| NonZero::new(value.to_int_saturating::<u32>()).filter(|integer| f64::from(integer.get()).total_cmp(&value).is_eq());

    let mut matched_sheets = HashMap::new();
    sheets.into_iter().for_each(|(database, drawing)| {
        let drawing = path_key(drawing);
        let belongs = |reference: &&acadrust::sheet_set::Element| reference.prop("FileName").is_some_and(|name| path_key(name) == drawing) || path_key(&database.resolve_file(reference)) == drawing;
        database.sheets().into_iter().filter_map(|sheet| sheet.named(REFERENCE).filter(belongs).map(|reference| (sheet, reference))).for_each(|(sheet, reference)| {
            let identity = match reference.prop("AcDbHandle").map(|code| u64::from_str_radix(code.trim_start_matches("0x"), 16)) {
                Some(Ok(value)) => Some(Either::Left(Handle::new(value))),
                Some(Err(_)) | None => None,
            };
            let name = reference.prop("Name").map(|name| Either::Right(name.to_ascii_uppercase()));
            iter::chain(identity, name).for_each(|key| {
                matched_sheets.entry(key).or_insert(sheet);
            });
        });
    });

    let layouts = document
        .objects
        .iter()
        .filter_map(|(&handle, object)| match object {
            ObjectType::Layout(layout) if layout.block_record != space => Some((layout.tab_order, handle)),
            _ => None,
        })
        .sorted_by_key(|&(tab, _)| tab);
    layouts
        .map(|(_, layout_handle)| -> Result<_, NEVec<CadError>> {
            let layout = match document.objects.get(&layout_handle) {
                Some(ObjectType::Layout(layout)) => Ok(layout),
                _ => Err(CadError::Drawing { operation: Operation::Read, source: DxfError::Custom(format!("missing layout {layout_handle}")) }),
            }?;
            let name = Arc::<str>::from(layout.name.as_str());
            let owner = layout.block_record;
            let (printed, unit) = match PlotPaperUnits::from_code(layout.plot_paper_units) {
                PlotPaperUnits::Inches => Some(Unit::Inches),
                PlotPaperUnits::Millimeters => Some(Unit::Millimeters),
                PlotPaperUnits::Pixels => None,
            }
            .zip(millimeters)
            .ok_or_else(|| CadError::Refused { subject: Subject::Record { handle: layout.handle, kind: "LAYOUT" }, reason: Refusal::Units })?;
            let factor = (*model / *unit).get::<ratio>();
            let turn = match PlotRotation::from_code(layout.plot_rotation) {
                PlotRotation::None => Affine::IDENTITY,
                PlotRotation::Degrees90 => Affine::new([0.0, 1.0, -1.0, 0.0, 0.0, 0.0]),
                PlotRotation::Degrees180 => Affine::scale(-1.0),
                PlotRotation::Degrees270 => Affine::new([0.0, -1.0, 1.0, 0.0, 0.0, 0.0]),
            };
            let plotted = turn.transform_rect_bbox(Rect::from_origin_size(Point::ORIGIN, (layout.paper_width, layout.paper_height)));
            let paper = Context {
                frame: Affine::translate((-plotted.x0, plotted.y1))
                    * Affine::FLIP_Y
                    * turn
                    * Affine::translate((layout.plot_margin_left + layout.plot_origin_x, layout.plot_margin_bottom + layout.plot_origin_y))
                    * Affine::scale(Unit::Millimeters.coordinates(Length::from(printed)) * layout.plot_scale_numerator / layout.plot_scale_denominator),
                unit,
                order: &order,
                table: projection.plot_styles.iter().find(|table| table.name.eq_ignore_ascii_case(&layout.plot_style_sheet)),
                viewport: None,
                drafting: None,
                view_height: layout.max_extents.1 - layout.min_extents.1,
            };

            let ports = document
                .block_records
                .iter()
                .find(|record| record.handle == layout.block_record)
                .into_iter()
                .flat_map(|record| &record.entity_handles)
                .filter_map(|&handle| match document.get_entity(handle) {
                    Some(EntityType::Viewport(viewport)) if viewport.id > 1 && viewport.is_on() => document.get_entity_arc(handle),
                    _ => None,
                })
                .collect::<Vec<_>>();

            let sheet = matched_sheets.get(&Either::Left(layout_handle)).or_else(|| matched_sheets.get(&Either::Right(name.to_ascii_uppercase())));
            let fields = sheet.map_or_default(|sheet| {
                SheetField::VARIANTS
                    .iter()
                    .filter_map(|&field| Some((field, sheet.prop(field)?)))
                    .map(|(field, value)| (Arc::from(field), Arc::from(value)))
                    .chain(custom_properties(sheet).into_iter().map(|(field, value, _)| (Arc::from(field), Arc::from(value))))
                    .collect()
            });

            let drawn = projected(document, owner, &paper, projection).map_or_else(Validated::Fail, Validated::Good);
            let viewports = ports
                .iter()
                .filter_map(|entity| match entity.as_ref() {
                    EntityType::Viewport(viewport) => Some(viewport.as_ref()),
                    _ => None,
                })
                .map(|viewport| {
                    let subject = Subject::Record { handle: viewport.common.handle, kind: viewport.entity_type() };
                    let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
                    let mapped = paper.frame
                        * Affine::translate((viewport.center.x, viewport.center.y))
                        * Affine::scale(viewport.scale())
                        * Affine::translate((-viewport.view_center.x, -viewport.view_center.y))
                        * Affine::rotate(viewport.twist_angle)
                        * Affine::translate((-viewport.view_target.x, -viewport.view_target.y))
                        * Affine::scale(factor.recip());
                    let geometric = mapped.determinant().abs().sqrt();
                    let scale = match document.viewport_annotation_scale(viewport.common.handle).and_then(|handle| document.objects.get(&handle)) {
                        Some(ObjectType::Scale(stated))
                            if almost::equal_with(stated.paper_units / stated.drawing_units, geometric, NOISE)
                                && let [Some(paper_units), Some(drawing_units)] = [stated.paper_units, stated.drawing_units].map(whole) =>
                            pages::Scale { paper: paper_units, model: drawing_units },
                        _ => pages::Scale { paper: nearest(geometric), model: nearest(geometric.recip()) },
                    };
                    let scaled = Placement::try_new(mapped * Affine::scale(f64::from(scale.model.get()) / f64::from(scale.paper.get())));
                    let placed = match viewport.view_direction {
                        Vector3 { x: 0.0, y: 0.0, z } if z > 0.0 => Placement::try_new(mapped).and(scaled).map_err(misshapen),
                        Vector3 { .. } => Err(CadError::Refused { subject: subject.clone(), reason: Refusal::View }),
                    };
                    let boundary = match document
                        .get_entity(viewport.clip_boundary_handle)
                        .map(|clip| (clip, curves::path(clip, &curves::transform(paper.frame), projection.tolerance).transpose().unwrap_or(Err(Refusal::Unsupported))))
                    {
                        Some((_, Ok(outline))) => Ok(outline),
                        Some((clip, Err(reason))) => Err(CadError::Refused { subject: Subject::Record { handle: clip.common().handle, kind: clip.as_entity().entity_type() }, reason }),
                        None => Ok(paper.frame * Rect::from_center_size((viewport.center.x, viewport.center.y), (viewport.width, viewport.height)).to_path(0.0)),
                    }
                    .and_then(|outline| Region::new(outline, FillRule::NonZero, projection.tolerance).map_err(misshapen));
                    let inner = Context {
                        frame: Affine::scale(factor),
                        viewport: Some(viewport),
                        drafting: document.header.paper_space_linetype_scaling.then(|| paper.frame.determinant().abs().sqrt()),
                        view_height: viewport.view_height,
                        ..paper
                    };
                    let layers = projected(document, space, &inner, projection).map_or_else(Validated::Fail, Validated::Good);
                    Validated::from(placed).map3(Validated::from(boundary), layers, |placement, boundary, layers| pages::Viewport { boundary: Some(boundary), placement, scale, layers })
                })
                .collect::<Validated<Vec<_>, _>>();
            drawn.map2(viewports, |layers, viewports| (name, Page { size: plotted.size(), unit, viewports, layers, fields, .. })).ok()
        })
        .map(|page| page.map_or_else(Validated::Fail, Validated::Good))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

pub fn author_pages(pages: Vec<(Arc<str>, Page)>, authoring: &Authoring) -> Result<CadDocument, NEVec<CadError>> {
    let mut document = authoring.document();
    document.header.paper_space_linetype_scaling = false;
    let insertion = Length::from(authoring.unit);

    let mut distinct = Vec::<(pages::Layer, PositiveLength)>::new();
    let mut candidates = HashMap::<_, Vec<usize>>::new();
    let mut indexed = |layer: (pages::Layer, PositiveLength)| {
        let positions = candidates.entry((layer.0.name.clone(), layer.0.print, layer.0.view)).or_default();
        positions.iter().copied().find(|&position| distinct[position] == layer).unwrap_or_else(|| {
            let position = distinct.len();
            distinct.push(layer);
            positions.push(position);
            position
        })
    };
    let mut rebased = |key: &Arc<str>, unit, (index, viewport): (usize, pages::Viewport)| {
        let misshapen = |source| CadError::Geometry { subject: Subject::Viewport { layout: key.clone(), index }, source };
        let mut geometry = |affine, layer: pages::Layer| {
            rasm_drawing::rebase(layer.elements, affine)
                .map_or_else(|errors| Validated::Fail(errors.into_nonempty_iter().map(misshapen).collect()), |elements| Validated::Good(indexed((pages::Layer { elements, ..layer }, unit))))
        };
        match pages::affine(&viewport) {
            Ok(affine) => viewport.layers.into_iter().map(|layer| geometry(affine, layer)).collect::<Validated<HashSet<_>, _>>().map(|shown| (index, viewport.boundary, affine, shown)),
            Err(source) => Validated::Fail(NEVec::new(misshapen(source))),
        }
    };
    let sheets = pages
        .into_iter()
        .map(|(key, Page { size, unit, viewports, layers, .. })| {
            viewports.into_iter().enumerate().map(|viewport| rebased(&key, unit, viewport)).collect::<Validated<Vec<_>, _>>().map(|ports| (key, size, unit, layers, ports))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;

    let model = document.header.model_space_block_handle;
    let default_paper = document.header.paper_space_block_handle;
    let first = document.block_records.iter().find(|record| record.handle == default_paper).map(|record| record.layout);
    let dictionary = document.header.acad_layout_dict_handle;
    let first_layout = match (first.zip(sheets.first()), document.objects.get_mut(&dictionary)) {
        (Some((handle, (key, ..))), Some(ObjectType::Dictionary(layouts))) => Some((handle, key, layouts)),
        _ => None,
    };
    first_layout.into_iter().for_each(|(handle, key, layouts)| {
        layouts.entries.iter_mut().filter(|(_, entry)| *entry == handle).for_each(|(name, _)| key.as_ref().clone_into(name));
    });
    let owners = iter::zip(&sheets, iter::chain([first], iter::repeat(None)))
        .map(|((key, size, unit, ..), existing)| -> Result<Handle, CadError> {
            let authored = |source| CadError::Drawing { operation: Operation::Layout(key.clone()), source };
            let handle = existing.map_or_else(|| document.add_layout(key).map_err(authored), Ok)?;
            match document.objects.get_mut(&handle) {
                Some(ObjectType::Layout(layout)) => {
                    let factor = (insertion / **unit).get::<ratio>();
                    let millimeters = (**unit).get::<millimeter>();
                    key.as_ref().clone_into(&mut layout.name);
                    layout.paper_width = size.width * millimeters;
                    layout.paper_height = size.height * millimeters;
                    layout.max_limits = (size.width / factor, size.height / factor);
                    layout.plot_paper_units = PlotPaperUnits::Millimeters.to_code();
                    layout.plot_scale_numerator = insertion.get::<millimeter>();
                    layout.plot_scale_denominator = 1.0;
                    Ok(layout.block_record)
                }
                _ => Err(authored(DxfError::Custom(format!("layout {handle} has no block record")))),
            }
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;

    let taken = distinct.iter().map(|(layer, _)| normalize_name(&layer.name)).collect::<HashSet<_>>();
    let handles = distinct
        .into_iter()
        .scan((taken, HashSet::new()), |(taken, seen), (layer, unit)| {
            Some((
                pages::Layer {
                    name: match layer.name {
                        name if seen.insert(normalize_name(&name)) => name,
                        name => (2..=usize::MAX).map(|repeat| Arc::from(format!("{name} {repeat}"))).find(|name| taken.insert(normalize_name(name))).unwrap_or(name),
                    },
                    ..layer
                },
                unit,
            ))
        })
        .chunk_by(|(_, unit)| *unit)
        .into_iter()
        .map(|(unit, run)| authoring.write_layers(&mut document, (model, "Model"), run.map(|(layer, _)| layer), unit))
        .flatten_ok()
        .collect::<Result<Vec<_>, _>>()?;

    iter::zip(sheets, owners)
        .map(|((key, size, unit, layers, viewports), owner)| {
            let factor = (insertion / *unit).get::<ratio>();
            let flip = Affine::translate((0.0, size.height)) * Affine::FLIP_Y;
            let refused = |index, reason| CadError::Refused { subject: Subject::Viewport { layout: key.clone(), index }, reason };
            let authored = |source| CadError::Drawing { operation: Operation::Layout(key.clone()), source };
            let write_clip = |target: &mut CadDocument, outline: &BezPath, index| {
                let mut entities = curves::curves(outline);
                match (entities.next(), entities.next()) {
                    (Some(mut entity), None) => {
                        entity.common_mut().invisible = true;
                        entity.common_mut().owner_handle = owner;
                        target.add_entity(entity).map_err(authored)
                    }
                    _ => Err(refused(index, Refusal::Boundary)),
                }
            };

            let drawn = layers
                .into_iter()
                .map(|layer| {
                    let misshapen = |source| CadError::Geometry { subject: Subject::Layer { space: key.clone(), layer: layer.name.clone() }, source };
                    Placement::try_new(flip)
                        .map_err(NEVec::new)
                        .and_then(|flip| rasm_drawing::transform(layer.elements, flip))
                        .map_err(|errors| errors.into_nonempty_iter().map(misshapen).collect())
                        .map(|elements| pages::Layer { elements, ..layer })
                        .map_or_else(Validated::Fail, Validated::Good)
                })
                .collect::<Validated<Vec<_>, _>>()
                .ok()
                .and_then(|layers| authoring.write_layers(&mut document, (owner, &key), layers, unit))
                .map_or_else(Validated::Fail, Validated::Good);

            let paper = Affine::scale(factor.recip()) * flip;
            let ports = viewports
                .into_iter()
                .filter_map(|(index, boundary, affine, shown)| {
                    let mapped = paper * *affine * Affine::scale(factor);
                    let [across, up, sideways, upright, _, _] = mapped.as_coeffs();
                    let (scale, twist) = (Vec2::new(across, up).hypot(), up.atan2(across));
                    let reach = NOISE * scale;
                    let similar = scale.is_normal() && (across - upright).abs() <= reach && (up + sideways).abs() <= reach;
                    let outlined = match boundary.as_ref().map(|region| &*region.contours) {
                        Some([_, _, ..]) => Some(Err(refused(index, Refusal::Boundary))),
                        _ if !similar => Some(Err(refused(index, Refusal::View))),
                        Some([]) => None,
                        Some([_]) if let Some(bounds) = boundary.as_ref().and_then(Region::as_rect) => Some(Ok((bounds, None))),
                        Some([contour]) => Some(Ok((contour.path.bounding_box(), Some(paper * &contour.path)))),
                        None => Some(Ok((Rect::from_origin_size(Point::ORIGIN, size), None))),
                    }?;
                    Some((outlined, index, mapped, scale, twist, shown))
                })
                .map(|(outlined, index, mapped, scale, twist, shown)| -> Result<(), CadError> {
                    let (bounds, outline) = outlined?;
                    let id = i16::try_from(index + 2).map_err(|source| refused(index, Refusal::from(source)))?;
                    let frame = paper.transform_rect_bbox(bounds);
                    let center = frame.center();
                    let clip = outline.as_ref().map(|outline| write_clip(&mut document, outline, index)).transpose()?;
                    let view = Affine::rotate(twist) * mapped.inverse() * center;
                    document
                        .add_entity_to_layout(
                            EntityType::Viewport(Box::new(
                                Viewport {
                                    id,
                                    status: ViewportStatusFlags { non_rectangular_clipping: clip.is_some(), ..ViewportStatusFlags::default_on() },
                                    view_center: Vector3::new(view.x, view.y, 0.0),
                                    twist_angle: twist,
                                    frozen_layers: handles.iter().copied().enumerate().filter_map(|(position, handle)| (!shown.contains(&position)).then_some(handle)).collect(),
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
                .collect::<Validated<(), _>>();
            drawn.map2(ports, |_, ()| ())
        })
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| document)
}

#[must_use]
pub fn sheet_set(document: &CadDocument, name: &str, drawing: &str, pages: &[(Arc<str>, Page)]) -> SheetSetDatabase {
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
