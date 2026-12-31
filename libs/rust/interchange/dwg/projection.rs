use core::cell::RefCell;
use core::cmp::Ordering;
use core::iter;
use core::mem::{self, Discriminant};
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
use kurbo::{Affine, BezPath, Circle, Line, Point, Rect, Shape as _, Vec2};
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

// --- [CONTEXT]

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
            projection: self,
            frame: Affine::IDENTITY,
            unit,
            order: &DrawOrder::new(document),
            table: sheet.and_then(|sheet| self.plot_styles.iter().find(|table| table.name.eq_ignore_ascii_case(sheet))),
            viewport: None,
            drafting: None,
            view_height: document.vports.get("*Active").map_or(document.header.model_space_extents_max.y - document.header.model_space_extents_min.y, |active| active.view_height),
        };
        context.project(document, model).map(|layers| (unit, layers)).ok()
    }

    pub(crate) fn insertion_unit(&self, document: &CadDocument) -> Result<PositiveLength, NEVec<CadError>> {
        let code = document.header.insertion_units;
        let unit = self.unit.map_or_else(|| Unit::try_from(code), Ok)?;
        PositiveLength::try_new(Length::from(unit)).map_err(|source| NEVec::new(CadError::UnitLength { code, source }))
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct Context<'source> {
    pub(crate) projection: &'source Projection,
    pub(crate) frame: Affine,
    pub(crate) unit: PositiveLength,

    pub(crate) order: &'source DrawOrder,
    pub(crate) table: Option<&'source PlotStyleTable>,

    pub(crate) viewport: Option<&'source Viewport>,
    pub(crate) drafting: Option<f64>,
    pub(crate) view_height: f64,
}

impl Context<'_> {
    pub(crate) fn project(&self, document: &mut CadDocument, space: Handle) -> Validated<Vec<pages::Layer>, CadError> {
        let mut walk = Traversal { document, context: self, overrides: RefCell::default(), chain: HashSet::from([space]), layers: Vec::new() };
        walk.block(space, None, None, &curves::transform(self.frame)).map(|()| walk.layers)
    }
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

// --- [TRAVERSAL]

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

struct Traversal<'document> {
    document: &'document mut CadDocument,
    context: &'document Context<'document>,
    overrides: RefCell<HashMap<(Handle, Discriminant<KnownXRecordKind>), Option<XRecordValue>>>,
    chain: HashSet<Handle>,
    layers: Vec<pages::Layer>,
}

impl Traversal<'_> {
    fn block(&mut self, owner: Handle, subject: Option<&Subject>, parent: Option<Appearance<'_>>, frame: &Transform) -> Validated<(), CadError> {
        let order = self.context.order;
        order
            .handles(owner)
            .iter()
            .filter_map(|&handle| self.document.get_entity_arc(handle).map(|entity| self.visit(&entity, subject, parent, frame)))
            .map(|result| result.map_or_else(Validated::Fail, Validated::Good))
            .collect()
    }

    fn insert(&mut self, insert: &Insert, subject: &Subject, appearance: Appearance<'_>, frame: &Transform) -> Result<(), NEVec<CadError>> {
        let refused = |reason| CadError::Refused { subject: subject.clone(), reason };
        let record = self.document.block_records.get(&insert.block_name).ok_or_else(|| refused(Refusal::Undefined))?;
        let handle = record.handle;
        (!self.chain.contains(&handle)).then_some(()).ok_or_else(|| refused(Refusal::Cycle))?;
        let points = match insert {
            insert if insert.is_minsert() => Either::Left(insert.array_points().into_iter()),
            insert => Either::Right(iter::once(insert.insert_point)),
        };
        (points.len() != 0 || self.context.order.handles(handle).iter().all(|&member| self.document.get_entity(member).is_none())).then_some(()).ok_or_else(|| refused(Refusal::Unsupported))?;
        let base = match self.document.get_entity(record.block_entity_handle) {
            Some(EntityType::Block(block)) => block.base_point,
            _ => record.base_point,
        };
        let local = insert.get_transform() * Transform::from_translation(-base);
        let axes = Matrix3::arbitrary_axis(insert.normal);
        self.chain.insert(handle);
        let placed = points
            .map(|at| {
                let frame = *frame * Transform::from_translation(axes * (at - insert.insert_point)) * local;
                self.block(handle, Some(subject), Some(appearance), &frame)
            })
            .collect::<Validated<(), _>>();
        self.chain.remove(&handle);
        let attributes = insert
            .attributes
            .iter()
            .cloned()
            .map(|attribute| self.visit(&EntityType::AttributeEntity(attribute), Some(subject), Some(appearance), frame))
            .map(|result| result.map_or_else(Validated::Fail, Validated::Good))
            .collect::<Validated<(), _>>();
        placed.map2(attributes, |(), ()| ()).ok()
    }

    #[stacksafe::stacksafe]
    fn visit(&mut self, entity: &EntityType, inherited: Option<&Subject>, parent: Option<Appearance<'_>>, frame: &Transform) -> Result<(), NEVec<CadError>> {
        let context = self.context;
        let projection = context.projection;
        let document = &mut *self.document;
        let common = entity.common();
        let own = Subject::Record { handle: common.handle, kind: entity.as_entity().entity_type() };
        let subject = inherited.unwrap_or(&own);
        let appearance = Appearance {
            layer: parent.filter(|_| common.layer == "0").map_or(common.layer.as_str(), |parent| parent.layer),
            color: parent.filter(|_| common.color == Color::ByBlock).map_or(common.color, |parent| parent.color),
            weight: parent.filter(|_| common.line_weight == LineWeight::ByBlock).map_or(common.line_weight, |parent| parent.weight),
            transparency: parent.filter(|_| common.transparency.is_by_block()).map_or(common.transparency, |parent| parent.transparency),
            linetype: match common.linetype.as_str() {
                name if name.eq_ignore_ascii_case("ByBlock") => parent.map_or(LinetypeSource::Block, |parent| parent.linetype),
                name if name.is_empty() || name.eq_ignore_ascii_case("ByLayer") => LinetypeSource::Layer,
                name => LinetypeSource::Named(name, common.linetype_handle),
            },
        };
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
        let emit = |layers: &mut Vec<pages::Layer>, element| match layers.last_mut() {
            Some(last) if last.name.as_ref() == layer.name.as_str() && (last.print, last.view) == (print, view) => last.elements.push(element),
            _ => layers.push(pages::Layer { name: Arc::from(layer.name.as_str()), print, view, elements: vec![element] }),
        };
        let refusing = |reason| CadError::Refused { subject: subject.clone(), reason };
        let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };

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

        let overridden = |kind: KnownXRecordKind| -> Option<XRecordValue> {
            let viewport = context.viewport?;
            self.overrides
                .borrow_mut()
                .entry((layer.handle, mem::discriminant(&kind)))
                .or_insert_with(|| document.layer_viewport_overrides(layer.handle, kind).into_iter().find_map(|(handle, value)| (handle == viewport.common.handle).then_some(value)))
                .clone()
        };

        let plotted = |color: Color| -> (OpaqueColor<Srgb>, Option<f64>) {
            let resolved = match color {
                Color::ByLayer => overridden(KnownXRecordKind::LayerViewportColorOverride).as_ref().and_then(XRecordValue::as_i32).map_or(layer.color, Color::from_true_color_value),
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

        let plot_pen = || -> Result<Pen, Refusal> {
            let (color, stated) = plotted(appearance.color);
            let weight = match appearance.weight {
                LineWeight::ByLayer => overridden(KnownXRecordKind::LayerViewportLineweightOverride)
                    .as_ref()
                    .and_then(XRecordValue::as_i32)
                    .map(i16::try_from)
                    .transpose()?
                    .map_or(layer.line_weight, LineWeight::from_value),
                LineWeight::ByBlock | LineWeight::Default | LineWeight::Value(_) => appearance.weight,
            };
            let transparency = match appearance.transparency {
                Transparency::ByLayer => overridden(KnownXRecordKind::LayerViewportAlphaOverride)
                    .as_ref()
                    .and_then(XRecordValue::as_i32)
                    .and_then(|alpha| Transparency::from_layer_alpha_value(alpha.cast_unsigned()))
                    .unwrap_or(layer.transparency),
                Transparency::ByBlock | Transparency::Explicit(_) => appearance.transparency,
            };
            let width = stated.or_else(|| weight.millimeters()).map(Length::new::<millimeter>).or(projection.lineweight).unwrap_or_else(|| Length::new::<millimeter>(0.25));
            let width = PositiveFinite::new((width / *context.unit).get::<ratio>())
                .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| Refusal::Unsupported)?;
            NormalizedF64::new(1.0 - transparency.as_percent()).map(|opacity| Pen { width, color: rasm_drawing::Color::Srgb(color), opacity, .. }).ok_or(Refusal::Unsupported)
        };

        let linetype = || -> Result<Option<Linetype>, Refusal> {
            let by_handle = |handle| document.line_types.iter().find(|entry| entry.handle == handle);
            let stated = match appearance.linetype {
                LinetypeSource::Block => None,
                LinetypeSource::Named(name, handle) => document.line_types.get(name).or_else(|| handle.and_then(by_handle)),
                LinetypeSource::Layer =>
                    overridden(KnownXRecordKind::LayerViewportLinetypeOverride).as_ref().and_then(XRecordValue::as_handle).and_then(by_handle).or_else(|| document.line_types.get(&layer.line_type)),
            };
            let (factor, target) = context.drafting.map_or_else(|| (context.frame.determinant().abs().sqrt(), Target::Model), |paper| (paper, Target::Drafting));
            let dashed = match stated {
                Some(entry) if entry.is_complex() => Err(Refusal::Linetype),
                Some(entry) =>
                    dashes(entry.elements.iter().map(|dash| dash.length), document.header.linetype_scale * common.linetype_scale * factor).map_err(|DashesError::PredicateViolated| Refusal::Linetype),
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

        let penned = || Validated::from(plot_pen().map_err(refusing));
        let stroked = |layers: &mut Vec<_>, outline| {
            Validated::from(Path::try_new(outline).map_err(LineworkError::from).map_err(misshapen))
                .map3(penned(), Validated::from(linetype().map_err(refusing)), |path, pen, linetype| emit(layers, Element::Stroke { path, pen, linetype }))
                .ok()
        };
        let filled =
            |layers: &mut Vec<_>, region: Validated<Region, CadError>| region.map2(penned(), |region, pen| emit(layers, Element::Fill { region, color: pen.color, opacity: pen.opacity })).ok();
        let lettered = |layers: &mut Vec<_>, shape: Either<&Text, &MText>| {
            text::lifted(shape, &document.text_styles, &projection.families, frame, tolerance, subject)
                .map_or_else(Validated::Fail, Validated::Good)
                .map2(penned(), |text::Lettering { text, background }, pen| {
                    background.into_iter().for_each(|(region, color)| emit(layers, Element::Fill { region, color: rasm_drawing::Color::Srgb(plotted(color).0), opacity: pen.opacity }));
                    emit(layers, Element::Text { text, color: pen.color, opacity: pen.opacity });
                })
                .ok()
        };
        let attribute = |layers: &mut Vec<_>, attribute: &AttributeEntity| match attribute.embedded_mtext.as_deref() {
            _ if !attribute.is_visible() => Ok(()),
            Some(mtext) => lettered(layers, Either::Right(mtext)),
            None => lettered(layers, Either::Left(&attributed(attribute))),
        };
        let outlined = |layers: &mut Vec<_>| curves::path(entity, frame, tolerance).map_err(|reason| refusing(reason).into()).and_then(|outline| outline.map_or(Ok(()), |path| stroked(layers, path)));
        let expanded = |walk: &mut Self, entities: &[EntityType]| match entities {
            [] => Err(refusing(Refusal::Unsupported).into()),
            entities =>
                entities.iter().map(|part| walk.visit(part, Some(subject), parent, frame)).map(|result| result.map_or_else(Validated::Fail, Validated::Good)).collect::<Validated<(), _>>().ok(),
        };
        let polygon = |outline: Option<BezPath>| Region::new(outline.unwrap_or_default(), FillRule::NonZero, tolerance).map_err(misshapen);
        let hatched = |hatch: &acadrust::entities::Hatch| {
            let plane = curves::ocs(frame, hatch.normal, hatch.elevation);
            (plane, Validated::from(curves::boundary(hatch, plane, tolerance, subject)))
        };

        let hidden = layer.flags.frozen || common.invisible || context.viewport.is_some_and(|viewport| viewport.frozen_layers.contains(&layer.handle));
        let layers = &mut self.layers;
        match entity {
            _ if hidden => Ok(()),
            EntityType::LwPolyline(_) | EntityType::Polyline2D(_) => match curves::polyline(entity, frame, tolerance).map_err(misshapen)? {
                Some(Either::Left(path)) => stroked(layers, path),
                Some(Either::Right(region)) => filled(layers, Validated::Good(region)),
                None => Err(refusing(Refusal::Unsupported).into()),
            },
            EntityType::Text(text) => lettered(layers, Either::Left(text)),
            EntityType::MText(mtext) => lettered(layers, Either::Right(mtext)),
            EntityType::AttributeEntity(value) => attribute(layers, value),
            EntityType::AttributeDefinition(definition) if parent.is_none() => lettered(layers, Either::Left(&attributed(&AttributeEntity::from_definition(definition, Some(definition.tag.clone()))))),
            EntityType::AttributeDefinition(definition) if definition.is_constant() => attribute(layers, &AttributeEntity::from_definition(definition, Some(definition.default_value.clone()))),
            EntityType::Hatch(hatch) if hatch.gradient_color.is_enabled() => Err(refusing(Refusal::Gradient).into()),
            EntityType::Hatch(hatch) if hatch.is_solid => filled(layers, hatched(hatch).1),
            EntityType::Hatch(hatch) => {
                let (plane, boundary) = hatched(hatch);
                boundary
                    .map4(
                        penned(),
                        Validated::from(Placement::try_new(plane).map_err(misshapen)),
                        hatch.pattern.lines.iter().enumerate().map(|line| family(line).map_err(misshapen)).collect::<Validated<Vec<_>, _>>(),
                        |region, pen, placement, families| {
                            NEVec::try_from_vec(families)
                                .map(|families| Element::Hatch { region, pattern: Pattern { families, target: Target::Model }, placement, pen })
                                .into_iter()
                                .for_each(|element| emit(layers, element));
                        },
                    )
                    .ok()
            }
            EntityType::Solid(solid) => {
                let plane = curves::ocs(frame, solid.normal, solid.first_corner.z);
                let corners = solid.boundary_corners().into_iter().map(|corner| plane * curves::point(corner));
                let region = polygon(curves::connected(corners, true))?;
                filled(layers, Validated::Good(region))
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
                    [] => Ok(()),
                    [_, ..] => stroked(layers, elements),
                }
            }
            EntityType::Wipeout(wipeout) => {
                let corners = match wipeout.clip_type {
                    WipeoutClipType::Rectangular => Either::Left(wipeout.corners().into_iter()),
                    WipeoutClipType::Polygonal => Either::Right(wipeout.world_boundary_vertices().into_iter()),
                };
                let region = polygon(curves::connected(corners.map(|vertex| curves::point(frame.apply(vertex))), true))?;
                layers.iter_mut().for_each(|shown| {
                    let elements = mem::take(&mut shown.elements).into();
                    shown.elements.push(Element::Clip { region: region.clone(), keep: Side::Outside, elements });
                });
                Ok(())
            }
            EntityType::Insert(insert) => self.insert(insert, subject, appearance, frame),
            EntityType::Dimension(dimension)
                if document.block_records.get(&dimension.base().block_name).is_some_and(|record| record.entity_handles.iter().any(|&handle| document.get_entity(handle).is_some())) =>
            {
                let base = dimension.base();
                self.insert(&Insert::new(&base.block_name, base.insertion_point), subject, appearance, frame)
            }
            EntityType::Dimension(_) | EntityType::MLine(_) | EntityType::MultiLeader(_) => {
                let parts = document.explode_entity(entity);
                expanded(self, &parts)
            }
            EntityType::AttributeDefinition(_) | EntityType::Light(_) | EntityType::Viewport(_) | EntityType::Block(_) | EntityType::BlockEnd(_) | EntityType::Seqend(_) => Ok(()),
            EntityType::Helix(_) | EntityType::Polyline(_) | EntityType::Polyline3D(_) => outlined(layers),
            _ => match entity.explode() {
                [] => outlined(layers),
                parts => expanded(self, &parts),
            },
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            let (pairs, _) = runs.as_chunks::<2>();
            NEVec::try_from_vec(pairs.iter().flatten().map(|&(_, length)| length).collect()).ok_or(DashesError::PredicateViolated).and_then(Dashes::try_new).map(|dashes| (dashes, phase))
        })
        .transpose()
}
