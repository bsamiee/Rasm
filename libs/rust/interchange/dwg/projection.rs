use core::cell::RefCell;
use core::cmp::Ordering;
use core::ops::ControlFlow;
use core::{iter, mem};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use acadrust::entities::{
    AttributeEntity, EntityType, HatchPatternLine, HorizontalAlignment, Insert, MText, Text, TextHorizontalAlignment, TextVerticalAlignment, VerticalAlignment, Viewport, WipeoutClipType,
};
use acadrust::objects::{KnownXRecordKind, ObjectType, XRecordValue};
use acadrust::plot_style::PlotStyleTable;
use acadrust::tables::{Layer, LayerFlags};
use acadrust::types::{Matrix3, Transform};
use acadrust::{CadDocument, Color, Handle, LineWeight, Transparency, Vector3};
use color::{OpaqueColor, Srgb};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, Circle, Line, PathEl, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use parlance::{FontFamilyName, GenericFamily};
use rasm_drawing::hatches::{Descriptor, Family, FamilyError, Pattern};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{Alignment, Dash, Dashes, DashesError, Linetype, Pen};
use rasm_drawing::{Element, LineworkError, Path, Placement, PositiveLength, Side, Target, Visibility, pages};
use strict_num::NormalizedF64;
use typed_floats::InvalidNumber;
use typed_floats::tf64::{NonNaNFinite, PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length, Ratio};
use uom::si::length::millimeter;
use uom::si::ratio::{percent, ratio};
use validated::Validated;

use crate::{CadError, Refusal, Subject, Unit, curves, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Projection {
    pub tolerance: StrictlyPositiveFinite,
    pub unit: Option<Unit> = None,

    pub plot_styles: Vec<PlotStyleTable> = Vec::new(),
    pub lineweight: Option<Length> = None,

    pub families: Cow<'static, [FontFamilyName<'static>]> = Cow::Borrowed(&[FontFamilyName::Generic(GenericFamily::SansSerif)]),
}

impl Projection {
    pub fn layers(&self, document: &mut CadDocument) -> Result<(PositiveLength, Vec<pages::Layer>), NEVec<CadError>> {
        let unit = self.insertion_unit(document)?;
        let model = document.header.model_space_block_handle;
        let sheet = document.objects.values().find_map(|object| match object {
            ObjectType::Layout(layout) if layout.block_record == model => Some(layout.plot_style_sheet.as_str()),
            _ => None,
        });
        let context = Context {
            frame: Affine::IDENTITY,
            unit,
            order: &DrawOrder::new(document),
            table: sheet.and_then(|sheet| self.plot_styles.iter().find(|table| table.name.eq_ignore_ascii_case(sheet))),
            viewport: None,
            drafting: None,
            view_height: document.vports.get("*Active").map_or(document.header.model_space_extents_max.y - document.header.model_space_extents_min.y, |active| active.view_height),
        };
        projected(document, model, &context, self).map(|layers| (unit, layers))
    }

    pub(crate) fn insertion_unit(&self, document: &CadDocument) -> Result<PositiveLength, NEVec<CadError>> {
        let code = document.header.insertion_units;
        let unit = self.unit.map_or_else(|| Unit::try_from(code), Ok)?;
        PositiveLength::try_new(Length::from(unit)).map_err(|source| NEVec::new(CadError::UnitLength { code, source }))
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct Context<'source> {
    pub(crate) frame: Affine,
    pub(crate) unit: PositiveLength,

    pub(crate) order: &'source DrawOrder,
    pub(crate) table: Option<&'source PlotStyleTable>,

    pub(crate) viewport: Option<&'source Viewport>,
    pub(crate) drafting: Option<f64>,
    pub(crate) view_height: f64,
}

#[derive(Debug)]
pub(crate) struct DrawOrder(HashMap<Handle, Vec<Handle>>);

impl DrawOrder {
    pub(crate) fn new(document: &CadDocument) -> Self {
        let tables = document
            .objects
            .values()
            .filter_map(|object| match object {
                ObjectType::SortEntitiesTable(table) => Some((table.block_owner_handle, table)),
                _ => None,
            })
            .collect::<HashMap<_, _>>();
        Self(
            document
                .block_records
                .iter()
                .map(|record| {
                    let handles = match tables.get(&record.handle) {
                        Some(table) => record.entity_handles.iter().copied().sorted_by_cached_key(|&handle| table.effective_sort_handle(handle)).collect(),
                        None => record.entity_handles.clone(),
                    };
                    (record.handle, handles)
                })
                .collect(),
        )
    }

    fn handles(&self, owner: Handle) -> &[Handle] { self.0.get(&owner).map_or(&[], Vec::as_slice) }
}

enum Expansion<'entity> {
    Parts(Vec<EntityType>),
    Reference(Either<&'entity Insert, &'entity str>),
}

struct Traversal<'document> {
    document: &'document mut CadDocument,
    order: &'document DrawOrder,
    chain: HashSet<Handle>,
    layers: Vec<pages::Layer>,
}

#[derive(Clone, Copy)]
struct Appearance<'entity> {
    layer: &'entity str,
    color: Color,
    weight: LineWeight,
    transparency: Transparency,
    linetype: LinetypeSource<'entity>,
}

#[derive(Clone, Copy)]
enum LinetypeSource<'entity> {
    Layer,
    Block,
    Named(&'entity str, Option<Handle>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn projected(drawing: &mut CadDocument, space: Handle, context: &Context<'_>, projection: &Projection) -> Result<Vec<pages::Layer>, NEVec<CadError>> {
    fn dashes(segments: impl IntoIterator<Item = f64>, scale: f64) -> Result<Option<(Dashes, f64)>, DashesError> {
        let runs = segments.into_iter().chunk_by(|&length| length >= 0.0);
        let mut runs = runs.into_iter().map(|(on, lengths)| (on, lengths.map(|length| length.abs() * scale).sum::<f64>())).collect::<Vec<_>>();
        let offset = match runs.as_mut_slice() {
            [] | [(true, _)] => Ok(None),
            [(false, _)] => Err(DashesError::PredicateViolated),
            [(false, lead), .., (false, tail)] => {
                let offset = -*lead;
                *tail += *lead;
                Ok(Some((1, offset)))
            }
            [(false, lead), .., (true, _)] => Ok(Some((1, -*lead))),
            [(true, head), .., (true, tail)] => {
                *head += *tail;
                Ok(Some((0, *tail)))
            }
            [(true, _), .., (false, _)] => Ok(Some((0, 0.0))),
        }?;
        offset
            .map(|(start, phase)| {
                runs.rotate_left(start);
                let count = runs.len() - usize::from(runs.len() % 2 != 0);
                NEVec::try_from_vec(runs.into_iter().take(count).map(|(_, length)| length).collect()).ok_or(DashesError::PredicateViolated).and_then(Dashes::try_new).map(|dashes| (dashes, phase))
            })
            .transpose()
    }

    #[stacksafe::stacksafe]
    fn walked(
        drew: &impl for<'shape> Fn(
            &mut CadDocument,
            &'shape EntityType,
            &mut [pages::Layer],
            &Subject,
            &Transform,
            Appearance<'_>,
        ) -> Result<ControlFlow<Expansion<'shape>, Option<pages::Layer>>, NEVec<CadError>>,
        walk: &mut Traversal<'_>,
        inherited: Option<&Subject>,
        parent: Option<Appearance<'_>>,
        frame: &Transform,
        entities: impl IntoIterator<Item = Either<Handle, EntityType>>,
    ) -> Validated<(), CadError> {
        entities
            .into_iter()
            .map(|entity| {
                let entity = match entity {
                    Either::Left(handle) => walk.document.get_entity_arc(handle).map(Either::Left),
                    Either::Right(entity) => Some(Either::Right(entity)),
                };
                entity.map_or(Validated::Good(()), |entity| {
                    let entity: &EntityType = entity.as_ref().either(Arc::as_ref, core::convert::identity);
                    let common = entity.common();
                    let own = Subject::Record { handle: common.handle, kind: entity.as_entity().entity_type() };
                    let subject = inherited.unwrap_or(&own);
                    let linetype = match common.linetype.as_str() {
                        name if name.eq_ignore_ascii_case("ByBlock") => parent.map_or(LinetypeSource::Block, |parent| parent.linetype),
                        name if name.is_empty() || name.eq_ignore_ascii_case("ByLayer") => LinetypeSource::Layer,
                        name => LinetypeSource::Named(name, common.linetype_handle),
                    };
                    let appearance = Appearance {
                        layer: parent.filter(|_| common.layer == "0").map_or(common.layer.as_str(), |parent| parent.layer),
                        color: parent.filter(|_| common.color == Color::ByBlock).map_or(common.color, |parent| parent.color),
                        weight: parent.filter(|_| common.line_weight == LineWeight::ByBlock).map_or(common.line_weight, |parent| parent.weight),
                        transparency: parent.filter(|_| common.transparency.is_by_block()).map_or(common.transparency, |parent| parent.transparency),
                        linetype,
                    };
                    let shown = match (entity, parent) {
                        (EntityType::AttributeDefinition(definition), Some(_)) =>
                            definition.is_constant().then(|| Cow::Owned(EntityType::AttributeEntity(AttributeEntity::from_definition(definition, Some(definition.default_value.clone()))))),
                        _ => Some(Cow::Borrowed(entity)),
                    };
                    let outcome = shown.as_deref().map_or(Ok(ControlFlow::Continue(None)), |shape| drew(walk.document, shape, &mut walk.layers, subject, frame, appearance));
                    match outcome {
                        Ok(ControlFlow::Continue(Some(added))) => {
                            match walk.layers.last_mut() {
                                Some(last) if (&last.name, last.print, last.view) == (&added.name, added.print, added.view) => last.elements.extend(added.elements),
                                _ => walk.layers.push(added),
                            }
                            Validated::Good(())
                        }
                        Ok(ControlFlow::Continue(None)) => Validated::Good(()),
                        Ok(ControlFlow::Break(Expansion::Parts(parts))) => walked(drew, walk, Some(subject), parent, frame, parts.into_iter().map(Either::Right)),
                        Ok(ControlFlow::Break(Expansion::Reference(reference))) => {
                            let dimension;
                            let insert = match reference {
                                Either::Left(insert) => insert,
                                Either::Right(name) => {
                                    dimension = Insert::new(name, Vector3::ZERO);
                                    &dimension
                                }
                            };
                            let refusing = |reason| NEVec::new(CadError::Refused { subject: subject.clone(), reason });
                            let order = walk.order;
                            let entered = (|| {
                                let record = walk.document.block_records.get(&insert.block_name).ok_or_else(|| refusing(Refusal::Undefined))?;
                                (!walk.chain.contains(&record.handle)).then_some(()).ok_or_else(|| refusing(Refusal::Cycle))?;
                                let members = order.handles(record.handle);
                                let points = match insert {
                                    insert if insert.is_minsert() => Either::Left(insert.array_points().into_iter()),
                                    insert => Either::Right(iter::once(insert.insert_point)),
                                };
                                (points.len() != 0 || members.iter().all(|&handle| walk.document.get_entity(handle).is_none())).then_some(()).ok_or_else(|| refusing(Refusal::Unsupported))?;
                                let base = match walk.document.get_entity(record.block_entity_handle) {
                                    Some(EntityType::Block(block)) => block.base_point,
                                    _ => record.base_point,
                                };
                                Ok((record.handle, members, points, base))
                            })();
                            match entered {
                                Err(errors) => Validated::Fail(errors),
                                Ok((handle, members, points, base)) => {
                                    walk.chain.insert(handle);
                                    let local = insert.get_transform() * Transform::from_translation(-base);
                                    let axes = Matrix3::arbitrary_axis(insert.normal);
                                    let placed = points
                                        .into_iter()
                                        .map(|at| {
                                            let frame = *frame * Transform::from_translation(axes * (at - insert.insert_point)) * local;
                                            walked(drew, walk, Some(subject), Some(appearance), &frame, members.iter().copied().map(Either::Left))
                                        })
                                        .collect::<Validated<(), _>>();
                                    walk.chain.remove(&handle);
                                    let attributes = insert.attributes.iter().cloned().map(EntityType::AttributeEntity).map(Either::Right);
                                    placed.map2(walked(drew, walk, Some(subject), Some(appearance), frame, attributes), |(), ()| ())
                                }
                            }
                        }
                        Err(errors) => Validated::Fail(errors),
                    }
                })
            })
            .collect()
    }

    let attributed = |attribute: &AttributeEntity| Text {
        value: attribute.value.clone(),
        insertion_point: attribute.insertion_point,
        alignment_point: Some(attribute.alignment_point),
        height: attribute.height,
        rotation: attribute.rotation,
        width_factor: attribute.width_factor,
        oblique_angle: attribute.oblique_angle,
        style: attribute.text_style.clone(),
        horizontal_alignment: match attribute.horizontal_alignment {
            HorizontalAlignment::Left => TextHorizontalAlignment::Left,
            HorizontalAlignment::Center => TextHorizontalAlignment::Center,
            HorizontalAlignment::Right => TextHorizontalAlignment::Right,
            HorizontalAlignment::Aligned => TextHorizontalAlignment::Aligned,
            HorizontalAlignment::Middle => TextHorizontalAlignment::Middle,
            HorizontalAlignment::Fit => TextHorizontalAlignment::Fit,
        },
        vertical_alignment: match attribute.vertical_alignment {
            VerticalAlignment::Baseline => TextVerticalAlignment::Baseline,
            VerticalAlignment::Bottom => TextVerticalAlignment::Bottom,
            VerticalAlignment::Middle => TextVerticalAlignment::Middle,
            VerticalAlignment::Top => TextVerticalAlignment::Top,
        },
        normal: attribute.normal,
        generation_flags: attribute.text_generation_flags,
        ..Text::new()
    };

    let overrides = RefCell::new(HashMap::new());
    let overridden = |document: &CadDocument, layer: &Layer, kind: KnownXRecordKind| -> Option<XRecordValue> {
        let viewport = context.viewport?;
        overrides
            .borrow_mut()
            .entry((layer.handle, mem::discriminant(&kind)))
            .or_insert_with(|| document.layer_viewport_overrides(layer.handle, kind).into_iter().find_map(|(handle, value)| (handle == viewport.common.handle).then_some(value)))
            .clone()
    };

    let plotted = |document: &CadDocument, color: Color, layer: &Layer| -> (OpaqueColor<Srgb>, Option<f64>) {
        let resolved = match color {
            Color::ByLayer => overridden(document, layer, KnownXRecordKind::LayerViewportColorOverride).as_ref().and_then(XRecordValue::as_i32).map_or(layer.color, Color::from_true_color_value),
            Color::None | Color::ByBlock => Color::WHITE,
            Color::Index(_) | Color::Rgb { .. } => color,
        };
        let (index, object) = match resolved {
            Color::Rgb { r, g, b } => (None, OpaqueColor::from_rgb8(r, g, b)),
            Color::Index(index) if resolved == Color::WHITE => (Some(index), OpaqueColor::BLACK),
            Color::Index(index) => (Some(index), resolved.rgb().map_or(OpaqueColor::BLACK, |(r, g, b)| OpaqueColor::from_rgb8(r, g, b))),
            Color::ByLayer | Color::ByBlock | Color::None => (None, OpaqueColor::BLACK),
        };
        let (plotted, width, screening) = match context.table {
            Some(table)
                if table.is_stb
                    && let Some(entry) = table.named_entries.get(&layer.plot_style) =>
            {
                let factor = match table {
                    PlotStyleTable { apply_factor: true, scale_factor, .. } => scale_factor.max(0.0),
                    _ => 1.0,
                };
                (
                    entry.color.map(|[r, g, b]| OpaqueColor::from_rgb8(r, g, b)),
                    match entry.lineweight {
                        0 | u8::MAX => None,
                        style => table.lineweights.get(usize::from(style - 1)),
                    }
                    .map(|weight| weight * factor),
                    f32::from(entry.screening.min(100)) / 100.0,
                )
            }
            None | Some(PlotStyleTable { is_stb: true, .. }) => (None, None, 1.0),
            Some(table) => index.map_or((None, None, 1.0), |aci| (table.resolve_color(aci).map(OpaqueColor::new), table.resolve_lineweight(aci), table.resolve_screening(aci))),
        };
        let ink = plotted.unwrap_or(object);
        (
            match screening {
                1.0 => ink,
                screened => OpaqueColor::WHITE.lerp_rect(ink, screened),
            },
            width.map(f64::from),
        )
    };

    let plot_pen = |document: &CadDocument, common: Appearance<'_>, layer: &Layer| -> Result<Pen, Refusal> {
        let (color, stated) = plotted(document, common.color, layer);
        let weight = match common.weight {
            LineWeight::ByLayer => overridden(document, layer, KnownXRecordKind::LayerViewportLineweightOverride)
                .as_ref()
                .and_then(XRecordValue::as_i32)
                .map(i16::try_from)
                .transpose()?
                .map_or(layer.line_weight, LineWeight::from_value),
            LineWeight::ByBlock | LineWeight::Default | LineWeight::Value(_) => common.weight,
        };
        let transparency = match common.transparency {
            Transparency::ByLayer => overridden(document, layer, KnownXRecordKind::LayerViewportAlphaOverride)
                .as_ref()
                .and_then(XRecordValue::as_i32)
                .and_then(|alpha| Transparency::from_layer_alpha_value(alpha.cast_unsigned()))
                .unwrap_or(layer.transparency),
            Transparency::ByBlock | Transparency::Explicit(_) => common.transparency,
        };
        let width = stated.or_else(|| weight.millimeters()).map(Length::new::<millimeter>).or(projection.lineweight).unwrap_or_else(|| Length::new::<millimeter>(0.25));
        let width = PositiveFinite::new((width / *context.unit).get::<ratio>())
            .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| Refusal::Unsupported)?;
        NormalizedF64::new(1.0 - transparency.as_percent()).map(|opacity| Pen { width, color: rasm_drawing::Color::Srgb(color), opacity, .. }).ok_or(Refusal::Unsupported)
    };

    let linetype = |document: &CadDocument, common: Appearance<'_>, layer: &Layer, scale: f64| -> Result<Option<Linetype>, Refusal> {
        let by_handle = |handle| document.line_types.iter().find(|entry| entry.handle == handle);
        let stated = match common.linetype {
            LinetypeSource::Block => None,
            LinetypeSource::Named(name, handle) => document.line_types.get(name).or_else(|| handle.and_then(by_handle)),
            LinetypeSource::Layer => overridden(document, layer, KnownXRecordKind::LayerViewportLinetypeOverride)
                .as_ref()
                .and_then(XRecordValue::as_handle)
                .and_then(by_handle)
                .or_else(|| document.line_types.get(&layer.line_type)),
        };
        let (factor, target) = context.drafting.map_or_else(|| (context.frame.determinant().abs().sqrt(), Target::Model), |paper| (paper, Target::Drafting));
        let dashed = match stated {
            Some(entry) if entry.is_complex() => Err(Refusal::Linetype),
            Some(entry) => dashes(entry.elements.iter().map(|dash| dash.length), document.header.linetype_scale * scale * factor).map_err(|DashesError::PredicateViolated| Refusal::Linetype),
            None => Ok(None),
        }?;
        dashed
            .map(|(dashes, offset)| {
                NonNaNFinite::new(offset)
                    .map(|dash_offset| Linetype { dashes, alignment: Alignment::Start { dash_offset }, target })
                    .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| Refusal::Linetype)
            })
            .transpose()
    };

    let family = |(index, line): (usize, &HatchPatternLine)| -> Result<Family, LineworkError> {
        let dashed = dashes(line.dash_lengths.iter().copied(), 1.0).map_err(|DashesError::PredicateViolated| LineworkError::Scaled(Dash::Array))?;
        let delta = (Affine::rotate(-line.angle) * Point::new(line.offset.x, line.offset.y)).to_vec2();
        let shift = dashed.as_ref().map_or_default(|&(_, offset)| offset);
        Family::try_new(Descriptor {
            angle: Angle::new::<radian>(line.angle),
            origin: Point::new(line.base_point.x, line.base_point.y) - Vec2::from_angle(line.angle) * shift,
            delta,
            dashes: dashed.map(|(dashes, _)| dashes),
        })
        .map_err(|FamilyError::PredicateViolated| LineworkError::Spacing { family: index, spacing: delta.y })
    };

    let mut walk = Traversal { document: drawing, order: context.order, chain: HashSet::from([space]), layers: Vec::new() };
    walked(
        &|document, entity, earlier, subject, frame, appearance| {
            let common = entity.common();
            let layer = document.layers.get(appearance.layer).map_or_else(|| Cow::Owned(Layer::new(appearance.layer)), Cow::Borrowed);
            let tolerance = projection.tolerance;
            let print = match (layer.is_plottable, layer.name.as_str()) {
                (true, layer_name) if !layer_name.eq_ignore_ascii_case("DEFPOINTS") => Visibility::Visible,
                _ => Visibility::Hidden,
            };
            let view = match layer.flags {
                LayerFlags { off: true, .. } => Visibility::Hidden,
                _ => Visibility::Visible,
            };
            let piece = |elements| ControlFlow::Continue(Some(pages::Layer { name: Arc::from(layer.name.as_str()), print, view, elements }));
            let refusing = |reason| CadError::Refused { subject: subject.clone(), reason };
            let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };

            let penned = || Validated::from(plot_pen(document, appearance, &layer).map_err(refusing));
            let stroked = |outline: BezPath| {
                Validated::from(Path::try_new(outline).map_err(LineworkError::from).map_err(misshapen))
                    .map3(penned(), Validated::from(linetype(document, appearance, &layer, common.linetype_scale).map_err(refusing)), |path, pen, linetype| {
                        piece(vec![Element::Stroke { path, pen, linetype }])
                    })
                    .ok()
            };
            let filled = |region: Region| penned().map(|pen| piece(vec![Element::Fill { region, color: pen.color, opacity: pen.opacity }])).ok();
            let lettered = |shape: Either<&Text, &MText>| -> Result<_, NEVec<CadError>> {
                let (text::Lettering { text, background }, pen) = text::lifted(shape, &document.text_styles, &projection.families, frame, tolerance, subject)
                    .map_or_else(Validated::Fail, Validated::Good)
                    .map2(penned(), |lettering, pen| (lettering, pen))
                    .ok()?;
                Ok(piece(
                    iter::chain(
                        background.map(|(region, color)| Element::Fill { region, color: rasm_drawing::Color::Srgb(plotted(document, color, &layer).0), opacity: pen.opacity }),
                        iter::once(Element::Text { text, color: pen.color, opacity: pen.opacity }),
                    )
                    .collect(),
                ))
            };
            let outlined = || curves::path(entity, frame, tolerance).map_err(|reason| refusing(reason).into()).and_then(|outline| outline.map_or(Ok(ControlFlow::Continue(None)), stroked));
            let expanded = |entities: Vec<EntityType>| match entities {
                [] => Err(refusing(Refusal::Unsupported).into()),
                entities => Ok(ControlFlow::Break(Expansion::Parts(entities))),
            };
            let polygon = |corners: &[Vector3], projected: &dyn Fn(Vector3) -> Point| {
                let mut points = corners.iter().copied().map(projected);
                Region::new(iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).collect::<BezPath>(), FillRule::NonZero, tolerance).map_err(|source| misshapen(source).into())
            };
            let projected = |vertex| {
                let located = frame.apply(vertex);
                Point::new(located.x, located.y)
            };
            let hatched = |hatch: &acadrust::entities::Hatch| {
                let plane = curves::ocs(frame, hatch.normal, hatch.elevation);
                (plane, Validated::from(curves::boundary(hatch, plane, tolerance, subject)))
            };

            let hidden = layer.flags.frozen || common.invisible || context.viewport.is_some_and(|viewport| viewport.frozen_layers.contains(&layer.handle));
            match entity {
                _ if hidden => Ok(ControlFlow::Continue(None)),
                EntityType::LwPolyline(_) | EntityType::Polyline2D(_) =>
                    curves::polyline(entity, frame, tolerance).map_err(misshapen)?.map_or_else(|| Err(refusing(Refusal::Unsupported).into()), |shape| shape.either(stroked, filled)),
                EntityType::Text(text) => lettered(Either::Left(text)),
                EntityType::MText(mtext) => lettered(Either::Right(&**mtext)),
                EntityType::AttributeEntity(attribute) if !attribute.is_visible() => Ok(ControlFlow::Continue(None)),
                EntityType::AttributeEntity(attribute) => attribute.embedded_mtext.as_deref().map_or_else(|| lettered(Either::Left(&attributed(attribute))), |mtext| lettered(Either::Right(mtext))),
                EntityType::AttributeDefinition(definition) => lettered(Either::Left(&attributed(&AttributeEntity::from_definition(definition, Some(definition.tag.clone()))))),
                EntityType::Hatch(hatch) if hatch.gradient_color.is_enabled() => Err(refusing(Refusal::Gradient).into()),
                EntityType::Hatch(hatch) if hatch.is_solid => hatched(hatch).1.map2(penned(), |region, pen| piece(vec![Element::Fill { region, color: pen.color, opacity: pen.opacity }])).ok(),
                EntityType::Hatch(hatch) => {
                    let (plane, boundary) = hatched(hatch);
                    let (region, pen, placement, families) = boundary
                        .map4(
                            penned(),
                            Validated::from(Placement::try_new(plane).map_err(misshapen)),
                            hatch.pattern.lines.iter().enumerate().map(|line| family(line).map_err(misshapen)).collect::<Validated<Vec<_>, _>>(),
                            |region, pen, placement, families| (region, pen, placement, families),
                        )
                        .ok()?;
                    Ok(NEVec::try_from_vec(families)
                        .map_or_else(|| ControlFlow::Continue(None), |families| piece(vec![Element::Hatch { region, pattern: Pattern { families, target: Target::Model }, placement, pen }])))
                }
                EntityType::Solid(solid) => {
                    let plane = curves::ocs(frame, solid.normal, solid.first_corner.z);
                    polygon(&solid.boundary_corners(), &|corner| plane * Point::new(corner.x, corner.y)).and_then(filled)
                }
                EntityType::Point(marker) => {
                    let header = &document.header;
                    let viewed = |share: f64| context.view_height * Ratio::new::<percent>(share).get::<ratio>();
                    let stated = header.point_display_size;
                    let size = match stated.partial_cmp(&0.0) {
                        Some(Ordering::Greater) => stated,
                        Some(Ordering::Less) => viewed(-stated),
                        Some(Ordering::Equal) | None => viewed(5.0),
                    };
                    let plane = curves::plane(frame, Vector3::UNIT_Z, marker.location);
                    let (half, mode, local) = (size / 2.0, header.point_display_mode, tolerance.get() / plane.spectral_norm());
                    let (right, up, diagonal, antidiagonal) = (Vec2::new(half, 0.0), Vec2::new(0.0, half), Vec2::new(half, half), Vec2::new(half, -half));
                    let figure: &[(Vec2, Vec2)] = match mode.rem_euclid(32) {
                        0 => &[(Vec2::ZERO, Vec2::ZERO)],
                        2 => &[(-right, right), (-up, up)],
                        3 => &[(-diagonal, diagonal), (-antidiagonal, antidiagonal)],
                        4 => &[(Vec2::ZERO, up)],
                        _ => &[],
                    };
                    let circle = ((mode & 32) != 0).then(|| Circle::new(Point::ORIGIN, half).path_elements(local));
                    let square = ((mode & 64) != 0).then(|| Rect::from_center_size(Point::ORIGIN, (size, size)).path_elements(local));
                    let elements = figure
                        .iter()
                        .flat_map(|&(from, to)| Line::new(from.to_point(), to.to_point()).path_elements(local))
                        .chain(circle.into_iter().flatten())
                        .chain(square.into_iter().flatten())
                        .map(|element| plane * element)
                        .collect::<BezPath>();
                    match elements.elements() {
                        [] => Ok(ControlFlow::Continue(None)),
                        [_, ..] => stroked(elements),
                    }
                }
                EntityType::Wipeout(wipeout) => {
                    let region = match wipeout.clip_type {
                        WipeoutClipType::Rectangular => polygon(&wipeout.corners(), &projected),
                        WipeoutClipType::Polygonal => polygon(&wipeout.world_boundary_vertices(), &projected),
                    }?;
                    earlier.iter_mut().for_each(|shown| {
                        let elements = mem::take(&mut shown.elements).into();
                        shown.elements.push(Element::Clip { region: region.clone(), keep: Side::Outside, elements });
                    });
                    Ok(ControlFlow::Continue(None))
                }
                EntityType::Insert(insert) => Ok(ControlFlow::Break(Expansion::Reference(Either::Left(insert)))),
                EntityType::Dimension(dimension) if document.block_records.contains(&dimension.base().block_name) =>
                    Ok(ControlFlow::Break(Expansion::Reference(Either::Right(&dimension.base().block_name)))),
                EntityType::Dimension(_) | EntityType::MLine(_) | EntityType::MultiLeader(_) => expanded(document.explode_entity(entity)),
                EntityType::Light(_) | EntityType::Viewport(_) | EntityType::Block(_) | EntityType::BlockEnd(_) | EntityType::Seqend(_) => Ok(ControlFlow::Continue(None)),
                EntityType::Helix(_) | EntityType::Polyline(_) | EntityType::Polyline3D(_) => outlined(),
                _ => match entity.explode() {
                    [] => outlined(),
                    parts => expanded(parts),
                },
            }
        },
        &mut walk,
        None,
        None,
        &curves::transform(context.frame),
        context.order.handles(space).iter().copied().map(Either::Left),
    )
    .ok()
    .map(|()| walk.layers)
}
