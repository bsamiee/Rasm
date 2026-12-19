use core::borrow::Borrow;
use core::cell::RefCell;
use core::cmp::Ordering;
use core::iter;
use core::ops::ControlFlow;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use acadrust::entities::{
    AttributeEntity, EntityCommon, EntityType, HatchPatternLine, HorizontalAlignment, Insert, MText, Text, TextHorizontalAlignment, TextVerticalAlignment, VerticalAlignment, Viewport, WipeoutClipType,
};
use acadrust::objects::{KnownXRecordKind, ObjectType, XRecordValue};
use acadrust::plot_style::PlotStyleTable;
use acadrust::tables::{Layer, normalize_name};
use acadrust::types::Transform;
use acadrust::{CadDocument, Color, Handle, LineWeight, Transparency, Vector3};
use color::{OpaqueColor, Srgb};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, Circle, PathEl, Point, Rect, Shape as _, Vec2};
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
            table: sheet.and_then(|sheet| self.plot_styles.iter().find(|table| table.name.eq_ignore_ascii_case(sheet))),
            viewport: None,
            drafting: None,
            view_height: document.vports.get("*Active").map_or(document.header.model_space_extents_max.y - document.header.model_space_extents_min.y, |active| active.view_height),
        };
        projected(document, "*Model_Space", &context, self).map(|layers| (unit, layers))
    }

    pub(crate) fn insertion_unit(&self, document: &CadDocument) -> Result<PositiveLength, NEVec<CadError>> {
        let code = document.header.insertion_units;
        self.unit.or_else(|| Unit::from_repr(code)).and_then(|unit| PositiveLength::try_new(Length::from(unit)).ok()).ok_or(CadError::Unit { code }).map_err(NEVec::new)
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct Context<'source> {
    pub(crate) frame: Affine,
    pub(crate) unit: PositiveLength,
    pub(crate) table: Option<&'source PlotStyleTable>,
    pub(crate) viewport: Option<&'source Viewport>,
    pub(crate) drafting: Option<f64>,
    pub(crate) view_height: f64,
}

struct Expansion<E = EntityType> {
    entities: Vec<E>,
    name: Option<String>,
}

pub(crate) fn projected(drawing: &mut CadDocument, space: &str, context: &Context<'_>, projection: &Projection) -> Result<Vec<pages::Layer>, NEVec<CadError>> {
    fn dashes(segments: impl IntoIterator<Item = f64>, scale: f64) -> Result<Option<(Dashes, f64)>, DashesError> {
        let runs = segments.into_iter().chunk_by(|&length| length >= 0.0);
        let runs = runs.into_iter().map(|(on, lengths)| (on, lengths.map(|length| length.abs() * scale).sum())).collect::<Vec<_>>();
        let rotated = |(wrapped, lead): (&[(bool, f64)], &[(bool, f64)])| {
            let aligned = iter::chain(lead, wrapped).chunk_by(|&&(on, _)| on);
            let pattern = aligned.into_iter().map(|(_, lengths)| lengths.map(|&(_, length)| length).sum()).collect();
            let offset = lead.iter().map(|&(on, length)| if on { length } else { -length }).sum();
            NEVec::try_from_vec(pattern).map(|pattern| Dashes::try_new(pattern).map(|dashes| (dashes, offset))).transpose()
        };
        match &runs {
            [] | [(true, _)] => Ok(None),
            [(false, _)] => Err(DashesError::PredicateViolated),
            [(false, _), ..] => rotated(runs.split_at(1)),
            [(true, _), .., (true, _)] => rotated(runs.split_at(runs.len() - 1)),
            [(true, _), .., (false, _)] => rotated(runs.split_at(runs.len())),
        }
    }
    #[stacksafe::stacksafe]
    fn walked(
        drew: &impl Fn(&mut CadDocument, &EntityType, &mut [pages::Layer], &HashSet<String>, &Subject) -> Result<ControlFlow<Expansion, Option<pages::Layer>>, NEVec<CadError>>,
        drawing: &mut CadDocument,
        chain: &mut HashSet<String>,
        inherited: Option<&Subject>,
        layers: &mut Vec<pages::Layer>,
        Expansion { entities, name }: Expansion<impl Borrow<EntityType>>,
    ) -> Validated<(), CadError> {
        chain.extend(name.clone());
        let result = entities
            .iter()
            .map(Borrow::borrow)
            .map(|entity: &EntityType| {
                let own = Subject::Record { handle: entity.common().handle, kind: entity.as_entity().entity_type() };
                let subject = inherited.unwrap_or(&own);
                match drew(drawing, entity, layers, chain, subject) {
                    Ok(ControlFlow::Continue(Some(added))) => {
                        match layers.last_mut() {
                            Some(last) if (&last.name, last.print, last.view) == (&added.name, added.print, added.view) => last.elements.extend(added.elements),
                            _ => layers.push(added),
                        }
                        Validated::Good(())
                    }
                    Ok(ControlFlow::Continue(None)) => Validated::Good(()),
                    Ok(ControlFlow::Break(expansion)) => walked(drew, drawing, chain, Some(subject), layers, expansion),
                    Err(errors) => Validated::Fail(errors),
                }
            })
            .collect();
        name.into_iter().for_each(|name| {
            chain.remove(&name);
        });
        result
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
    let sort_tables = drawing
        .objects
        .iter()
        .filter_map(|(&handle, object)| match object {
            ObjectType::SortEntitiesTable(table) => Some((table.block_owner_handle, handle)),
            _ => None,
        })
        .collect::<HashMap<_, _>>();
    let ordered = |document: &CadDocument, record: &acadrust::tables::BlockRecord| {
        let handles = record.entity_handles.iter().copied();
        match sort_tables.get(&record.handle).and_then(|handle| document.objects.get(handle)) {
            Some(ObjectType::SortEntitiesTable(table)) => Either::Left(handles.sorted_by_key(|&handle| table.effective_sort_handle(handle))),
            _ => Either::Right(handles),
        }
        .collect::<Vec<_>>()
    };

    let overrides = RefCell::new(HashMap::<Handle, Vec<(KnownXRecordKind, Option<XRecordValue>)>>::new());
    let overridden = |document: &CadDocument, layer: &Layer, kind: KnownXRecordKind| -> Option<XRecordValue> {
        let viewport = context.viewport?;
        let mut overrides = overrides.borrow_mut();
        let layer_overrides = overrides.entry(layer.handle).or_default();
        match layer_overrides.iter().find(|(cached, _)| *cached == kind) {
            Some((_, value)) => value.clone(),
            None => {
                let value = document.layer_viewport_overrides(layer.handle, kind).into_iter().find_map(|(handle, value)| (handle == viewport.common.handle).then_some(value));
                layer_overrides.push((kind, value.clone()));
                value
            }
        }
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
                let factor = if table.apply_factor { table.scale_factor.max(0.0) } else { 1.0 };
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

    let plot_pen = |document: &CadDocument, common: &EntityCommon, layer: &Layer| -> Result<Pen, Refusal> {
        let (color, stated) = plotted(document, common.color, layer);
        let weight = match common.line_weight {
            LineWeight::ByLayer => overridden(document, layer, KnownXRecordKind::LayerViewportLineweightOverride)
                .as_ref()
                .and_then(XRecordValue::as_i32)
                .map(i16::try_from)
                .transpose()?
                .map_or(layer.line_weight, LineWeight::from_value),
            LineWeight::ByBlock | LineWeight::Default | LineWeight::Value(_) => common.line_weight,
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

    let linetype = |document: &CadDocument, common: &EntityCommon, layer: &Layer| -> Result<Option<Linetype>, Refusal> {
        let stated = match &common.linetype {
            name if name.eq_ignore_ascii_case("ByBlock") => None,
            name if !name.is_empty() && !name.eq_ignore_ascii_case("ByLayer") => document.line_types.get(name),
            _ if let Some(handle) = overridden(document, layer, KnownXRecordKind::LayerViewportLinetypeOverride).as_ref().and_then(XRecordValue::as_handle) =>
                document.line_types.iter().find(|entry| entry.handle == handle).or_else(|| document.line_types.get(&layer.line_type)),
            _ => document.line_types.get(&layer.line_type),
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

    let inserted = |document: &CadDocument, chain: &HashSet<String>, insert: &Insert| -> Result<Expansion, Refusal> {
        let block_key = normalize_name(&insert.block_name);
        let record = document.block_records.get(&insert.block_name).ok_or(Refusal::Undefined).and_then(|record| (!chain.contains(&block_key)).then_some(record).ok_or(Refusal::Cycle))?;
        let base = match document.get_entity(record.block_entity_handle) {
            Some(EntityType::Block(block)) => block.base_point,
            _ => record.base_point,
        };
        let translation = Transform::from_translation(-base);
        let block = ordered(document, record)
            .into_iter()
            .filter_map(|handle| document.get_entity(handle).cloned())
            .map(|mut member| {
                member.as_entity_mut().apply_transform(&translation);
                member
            })
            .collect::<Vec<_>>();
        let parts = match (insert.explode(&block), &block) {
            ([], [_, ..]) => Err(Refusal::Unsupported),
            (parts, _) => Ok(parts),
        }?;
        let entities = parts
            .into_iter()
            .filter_map(|part| match part {
                EntityType::AttributeDefinition(definition) if definition.is_constant() =>
                    Some(EntityType::AttributeEntity(AttributeEntity::from_definition(&definition, Some(definition.default_value.clone())))),
                EntityType::AttributeDefinition(_) => None,
                shown => Some(shown),
            })
            .chain(insert.attributes.iter().cloned().map(EntityType::AttributeEntity))
            .collect();
        Ok(Expansion { entities, name: Some(block_key) })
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

    let drew = |document: &mut CadDocument,
                entity: &EntityType,
                earlier: &mut [pages::Layer],
                chain: &HashSet<String>,
                subject: &Subject|
     -> Result<ControlFlow<Expansion, Option<pages::Layer>>, NEVec<CadError>> {
        let common = entity.common();
        let layer = document.layers.get(&common.layer).map_or_else(|| Cow::Owned(Layer::new(common.layer.clone())), Cow::Borrowed);
        let (frame, tolerance) = (context.frame, projection.tolerance);
        let name = Arc::<str>::from(layer.name.as_str());
        let print = match (layer.is_plottable, layer.name.as_str()) {
            (true, layer_name) if !layer_name.eq_ignore_ascii_case("DEFPOINTS") => Visibility::Visible,
            _ => Visibility::Hidden,
        };
        let view = if layer.flags.off { Visibility::Hidden } else { Visibility::Visible };
        let piece = |elements| ControlFlow::Continue(Some(pages::Layer { name: name.clone(), print, view, elements }));
        let refusing = |reason| CadError::Refused { subject: subject.clone(), reason };
        let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
        let penned = || Validated::from(plot_pen(document, common, &layer).map_err(refusing));
        let stroked = |outline: BezPath| {
            Validated::from(Path::try_new(outline).map_err(LineworkError::from).map_err(misshapen))
                .map3(penned(), Validated::from(linetype(document, common, &layer).map_err(refusing)), |path, pen, linetype| piece(vec![Element::Stroke { path, pen, linetype }]))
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
        let polygon = |corners: &[Vector3], plane: Affine| {
            let mut points = corners.iter().map(|corner| plane * Point::new(corner.x, corner.y));
            Region::new(iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).collect::<BezPath>(), FillRule::NonZero, tolerance).map_err(|source| misshapen(source).into())
        };
        let hidden = layer.flags.frozen || common.invisible || context.viewport.is_some_and(|viewport| viewport.frozen_layers.contains(&layer.handle));
        match entity {
            _ if hidden => Ok(ControlFlow::Continue(None)),
            EntityType::LwPolyline(_) | EntityType::Polyline2D(_) | EntityType::Polyline(_) | EntityType::Polyline3D(_) => {
                let converted = curves::lightweight(entity).ok_or_else(|| refusing(Refusal::Unsupported))?;
                curves::polyline(&converted, frame, tolerance).map_err(|source| misshapen(source).into()).and_then(|shape| shape.either(stroked, filled))
            }
            EntityType::Text(text) => lettered(Either::Left(text)),
            EntityType::MText(mtext) => lettered(Either::Right(&**mtext)),
            EntityType::AttributeEntity(attribute) if !attribute.is_visible() => Ok(ControlFlow::Continue(None)),
            EntityType::AttributeEntity(attribute) => attribute.embedded_mtext.as_deref().map_or_else(|| lettered(Either::Left(&attributed(attribute))), |mtext| lettered(Either::Right(mtext))),
            EntityType::AttributeDefinition(definition) => lettered(Either::Left(&attributed(&AttributeEntity::from_definition(definition, Some(definition.tag.clone()))))),
            EntityType::Hatch(hatch) if hatch.gradient_color.is_enabled() => Err(refusing(Refusal::Gradient).into()),
            EntityType::Hatch(hatch) if hatch.is_solid =>
                Validated::from(curves::boundary(hatch, frame, tolerance, subject)).map2(penned(), |region, pen| piece(vec![Element::Fill { region, color: pen.color, opacity: pen.opacity }])).ok(),
            EntityType::Hatch(hatch) => {
                let (region, pen, placement, families) = Validated::from(curves::boundary(hatch, frame, tolerance, subject))
                    .map4(
                        penned(),
                        Validated::from(Placement::try_new(frame * curves::ocs(hatch.normal, hatch.elevation)).map_err(misshapen)),
                        hatch.pattern.lines.iter().enumerate().map(|line| family(line).map_err(misshapen)).collect::<Validated<Vec<_>, _>>(),
                        |region, pen, placement, families| (region, pen, placement, families),
                    )
                    .ok()?;
                Ok(NEVec::try_from_vec(families)
                    .map_or_else(|| ControlFlow::Continue(None), |families| piece(vec![Element::Hatch { region, pattern: Pattern { families, target: Target::Model }, placement, pen }])))
            }
            EntityType::Solid(solid) =>
                polygon(&[solid.first_corner, solid.second_corner, solid.fourth_corner, solid.third_corner], frame * curves::ocs(solid.normal, solid.first_corner.z)).and_then(filled),
            EntityType::Point(marker) => {
                let header = &document.header;
                let viewed = |share: f64| context.view_height * Ratio::new::<percent>(share).get::<ratio>();
                let stated = header.point_display_size;
                let size = match stated.partial_cmp(&0.0) {
                    Some(Ordering::Greater) => stated,
                    Some(Ordering::Less) => viewed(-stated),
                    Some(Ordering::Equal) | None => viewed(5.0),
                };
                let (center, half, mode, local) = (Point::new(marker.location.x, marker.location.y), size / 2.0, header.point_display_mode, tolerance.get() / frame.spectral_norm());
                let line = |from: Vec2, to: Vec2| Some([PathEl::MoveTo(center + from), PathEl::LineTo(center + to)]);
                let figure = match mode.rem_euclid(32) {
                    0 => [line(Vec2::ZERO, Vec2::ZERO), None],
                    2 => [line(Vec2::new(-half, 0.0), Vec2::new(half, 0.0)), line(Vec2::new(0.0, -half), Vec2::new(0.0, half))],
                    3 => [line(Vec2::new(-half, -half), Vec2::new(half, half)), line(Vec2::new(-half, half), Vec2::new(half, -half))],
                    4 => [line(Vec2::ZERO, Vec2::new(0.0, half)), None],
                    i16::MIN..=-1 | 1 | 5..=i16::MAX => [None, None],
                };
                let circle = ((mode & 32) != 0).then(|| Circle::new(center, half).path_elements(local));
                let square = ((mode & 64) != 0).then(|| Rect::from_center_size(center, (size, size)).path_elements(local));
                let elements =
                    iter::chain(figure.into_iter().flatten().flatten(), circle.into_iter().flatten()).chain(square.into_iter().flatten()).map(|element| frame * element).collect::<BezPath>();
                match elements.elements() {
                    [] => Ok(ControlFlow::Continue(None)),
                    [_, ..] => stroked(elements),
                }
            }
            EntityType::Wipeout(wipeout) => {
                let region = match wipeout.clip_type {
                    WipeoutClipType::Rectangular => polygon(&wipeout.corners(), frame),
                    WipeoutClipType::Polygonal => polygon(&wipeout.world_boundary_vertices(), frame),
                }?;
                earlier.iter_mut().for_each(|shown| {
                    let elements = core::mem::take(&mut shown.elements).into();
                    shown.elements.push(Element::Clip { region: region.clone(), keep: Side::Outside, elements });
                });
                Ok(ControlFlow::Continue(None))
            }
            EntityType::Insert(insert) => Ok(ControlFlow::Break(inserted(document, chain, insert).map_err(refusing)?)),
            EntityType::Dimension(dimension) if document.block_records.contains(&dimension.base().block_name) => {
                let mut insert = Insert::new(dimension.base().block_name.clone(), Vector3::ZERO);
                insert.common = dimension.base().common.clone();
                Ok(ControlFlow::Break(inserted(document, chain, &insert).map_err(refusing)?))
            }
            EntityType::Dimension(_)
            | EntityType::MLine(_)
            | EntityType::MultiLeader(_)
            | EntityType::Leader(_)
            | EntityType::Table(_)
            | EntityType::Mesh(_)
            | EntityType::PolyfaceMesh(_)
            | EntityType::PolygonMesh(_)
            | EntityType::Region(_)
            | EntityType::Solid3D(_)
            | EntityType::Body(_)
            | EntityType::Surface(_) => match document.explode_entity(entity) {
                [] => Err(refusing(Refusal::Unsupported).into()),
                parts => Ok(ControlFlow::Break(Expansion { entities: parts, name: None })),
            },
            EntityType::Light(_) | EntityType::Viewport(_) | EntityType::Block(_) | EntityType::BlockEnd(_) | EntityType::Seqend(_) => Ok(ControlFlow::Continue(None)),
            _ => outlined(),
        }
    };

    let entities = drawing.block_records.get(space).into_iter().flat_map(|record| ordered(drawing, record)).filter_map(|handle| drawing.get_entity_arc(handle)).collect();
    let space = Expansion { entities, name: Some(normalize_name(space)) };
    let mut layers = Vec::new();
    walked(&drew, drawing, &mut HashSet::new(), None, &mut layers, space).ok().map(|()| layers)
}
