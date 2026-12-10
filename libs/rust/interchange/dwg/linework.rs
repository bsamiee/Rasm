use core::borrow::Borrow;
use core::cmp::Ordering;
use core::ops::ControlFlow;
use core::{iter, mem};
use std::borrow::Cow;
use std::collections::HashSet;
use std::sync::Arc;

use acadrust::entities::{
    AttributeEntity, EntityCommon, EntityType, Hatch, HatchPattern, HatchPatternLine, HatchPatternType, HorizontalAlignment, Insert, MText, Text, TextHorizontalAlignment, TextVerticalAlignment,
    VerticalAlignment, Viewport, WipeoutClipType,
};
use acadrust::objects::{KnownXRecordKind, ObjectType, XRecordValue};
use acadrust::plot_style::PlotStyleTable;
use acadrust::tables::{Layer, LayerFlags, LineType, LineTypeElement, TextStyle, normalize_name};
use acadrust::types::Transform;
use acadrust::{CadDocument, Color, DxfVersion, Handle, LineWeight, Transparency, Vector2, Vector3};
use color::{OpaqueColor, Rgba8, Srgb};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, Circle, PathEl, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use rasm_drawing::{
    Alignment, Dash, Dashes, DashesError, Descriptor, Element, Family, FamilyError, Linetype, LineworkError, Path, Pattern, Pen, Placement, PositiveLength, Region, Side, Target, Visibility, Width,
    WidthError, cleanup, pages,
};
use strict_num::NormalizedF64;
use typed_floats::InvalidNumber;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};
use uom::si::f64::{Length, Ratio};
use uom::si::length::millimeter;
use uom::si::ratio::{percent, ratio};
use validated::Validated;

use crate::{CadError, Operation, Refusal, Subject, Unit};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Projection {
    pub tolerance: StrictlyPositiveFinite,
    pub unit: Option<Unit> = None,
    pub plot_styles: Vec<PlotStyleTable> = Vec::new(),
    pub lineweight: Option<Length> = None,
    pub families: Cow<'static, [FontFamilyName<'static>]> = Cow::Borrowed(&[FontFamilyName::Generic(GenericFamily::SansSerif)]),
}

#[derive(Debug, Clone, Copy)]
pub struct Authoring {
    pub tolerance: StrictlyPositiveFinite,
    pub unit: Unit = Unit::Millimeters,
    pub version: DxfVersion = DxfVersion::AC1032,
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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn layers(document: &mut CadDocument, projection: &Projection) -> Result<(PositiveLength, Vec<pages::Layer>), NEVec<CadError>> {
    let unit = insertion_unit(document, projection)?;
    let model = document.header.model_space_block_handle;
    let sheet = document.objects.values().find_map(|object| match object {
        ObjectType::Layout(layout) if layout.block_record == model => Some(layout.plot_style_sheet.as_str()),
        _ => None,
    });
    let context = Context {
        frame: Affine::IDENTITY,
        unit,
        table: sheet.and_then(|sheet| projection.plot_styles.iter().find(|table| table.name.eq_ignore_ascii_case(sheet))),
        viewport: None,
        drafting: None,
        view_height: document.vports.get("*Active").map_or(document.header.model_space_extents_max.y - document.header.model_space_extents_min.y, |active| active.view_height),
    };
    projected(document, "*Model_Space", &context, projection).map(|layers| (unit, layers))
}

pub fn drawing(layers: Vec<pages::Layer>, unit: PositiveLength, authoring: &Authoring) -> Result<CadDocument, NEVec<CadError>> {
    let mut document = authored(authoring);
    written(&mut document, "Model", layers, unit, authoring).map(|_| document)
}

pub(crate) fn insertion_unit(document: &CadDocument, projection: &Projection) -> Result<PositiveLength, NEVec<CadError>> {
    let code = document.header.insertion_units;
    projection.unit.or_else(|| Unit::from_repr(code)).and_then(|unit| PositiveLength::try_new(Length::from(unit)).ok()).ok_or(CadError::Unit { code }).map_err(NEVec::new)
}

#[must_use]
pub(crate) fn authored(authoring: &Authoring) -> CadDocument {
    let mut document = CadDocument::with_version(authoring.version);
    document.header.insertion_units = authoring.unit as i16;
    document.header.measurement = match authoring.unit {
        Unit::Millimeters
        | Unit::Centimeters
        | Unit::Meters
        | Unit::Kilometers
        | Unit::Angstroms
        | Unit::Nanometers
        | Unit::Microns
        | Unit::Decimeters
        | Unit::Dekameters
        | Unit::Hectometers
        | Unit::Gigameters => 1,
        Unit::Inches
        | Unit::Feet
        | Unit::Miles
        | Unit::Microinches
        | Unit::Mils
        | Unit::Yards
        | Unit::AstronomicalUnits
        | Unit::LightYears
        | Unit::Parsecs
        | Unit::UsSurveyFeet
        | Unit::UsSurveyInches
        | Unit::UsSurveyYards
        | Unit::UsSurveyMiles => 0,
    };
    document
}

pub(crate) fn projected(drawing: &mut CadDocument, space: &str, context: &Context<'_>, projection: &Projection) -> Result<Vec<pages::Layer>, NEVec<CadError>> {
    fn dashes(lengths: impl IntoIterator<Item = f64>, scale: f64) -> Result<Option<(Dashes, f64)>, DashesError> {
        let runs = lengths
            .into_iter()
            .map(|length| (length >= 0.0, length.abs() * scale))
            .coalesce(|(left_on, left), (right_on, right)| (left_on == right_on).then_some((left_on, left + right)).ok_or(((left_on, left), (right_on, right))))
            .collect::<Vec<_>>();
        let rotated = |(wrapped, lead): (&[(bool, f64)], &[(bool, f64)])| {
            let pattern = iter::chain(lead, wrapped)
                .copied()
                .coalesce(|(left_on, left), (right_on, right)| (left_on == right_on).then_some((left_on, left + right)).ok_or(((left_on, left), (right_on, right))))
                .map(|(_, length)| length)
                .collect();
            NEVec::try_from_vec(pattern).map(|pattern| Dashes::try_new(pattern).map(|dashes| (dashes, lead.iter().fold(0.0, |offset, (_, length)| offset + length)))).transpose()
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
        drew: &impl Fn(&mut CadDocument, &EntityType, &mut Vec<pages::Layer>, &HashSet<String>, &Subject) -> Result<ControlFlow<Expansion, Vec<pages::Layer>>, NEVec<CadError>>,
        drawing: &mut CadDocument,
        chain: &mut HashSet<String>,
        inherited: Option<&Subject>,
        initial: Validated<Vec<pages::Layer>, CadError>,
        Expansion { entities, name }: Expansion<impl Borrow<EntityType>>,
    ) -> Validated<Vec<pages::Layer>, CadError> {
        chain.extend(name.clone());
        let layers = entities.iter().map(Borrow::borrow).fold(initial, |mut layers, entity: &EntityType| {
            let own = Subject::Record { handle: entity.common().handle, kind: entity.as_entity().entity_type() };
            let subject = inherited.unwrap_or(&own);
            let earlier = match &mut layers {
                Validated::Good(layers) => layers,
                Validated::Fail(_) => &mut Vec::new(),
            };
            match drew(drawing, entity, earlier, chain, subject) {
                Ok(ControlFlow::Continue(more)) => layers.map2(Validated::Good(more), |mut layers, more| {
                    let last = layers.pop();
                    layers.extend(last.into_iter().chain(more).coalesce(|last, added| match (last, added) {
                        (mut last, added) if (&last.name, last.print, last.view) == (&added.name, added.print, added.view) => {
                            last.elements.extend(added.elements);
                            Ok(last)
                        }
                        pair => Err(pair),
                    }));
                    layers
                }),
                Ok(ControlFlow::Break(expansion)) => walked(drew, drawing, chain, Some(subject), layers, expansion),
                Err(errors) => layers.map2(Validated::Fail(errors), |layers, ()| layers),
            }
        });
        if let Some(name) = &name {
            chain.remove(name);
        }
        layers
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
    let ordered = |document: &CadDocument, block: &str| -> Vec<Arc<EntityType>> {
        let record = document.block_records.get(block);
        let entities = record.into_iter().flat_map(|record| &record.entity_handles).filter_map(|&handle| document.get_entity_arc(handle));
        let table = document.objects.values().find_map(|object| match object {
            ObjectType::SortEntitiesTable(table) if record.is_some_and(|record| record.handle == table.block_owner_handle) => Some(table),
            _ => None,
        });
        match table {
            Some(table) => entities.sorted_by_key(|entity| table.effective_sort_handle(entity.common().handle)).collect(),
            None => entities.collect(),
        }
    };

    let overridden = |document: &CadDocument, layer: &Layer, kind: KnownXRecordKind| -> Option<XRecordValue> {
        context.viewport.and_then(|viewport| document.layer_viewport_overrides(layer.handle, kind).into_iter().find_map(|(handle, value)| (handle == viewport.common.handle).then_some(value)))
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
            None => (None, None, 1.0),
            Some(table) if table.is_stb => table.named_entries.get(&layer.plot_style).map_or((None, None, 1.0), |entry| {
                (
                    entry.color.map(|[r, g, b]| OpaqueColor::from_rgb8(r, g, b)),
                    match entry.lineweight {
                        0 | u8::MAX => None,
                        style if table.apply_factor => table.lineweights.get(usize::from(style - 1)).map(|weight| weight * table.scale_factor.max(0.0)),
                        style => table.lineweights.get(usize::from(style - 1)).copied(),
                    },
                    f32::from(entry.screening.min(100)) / 100.0,
                )
            }),
            Some(table) => index.map_or((None, None, 1.0), |aci| (table.resolve_color(aci).map(OpaqueColor::new), table.resolve_lineweight(aci), table.resolve_screening(aci))),
        };
        let ink = plotted.unwrap_or(object);
        (match screening {
            1.0 => ink,
            screened => OpaqueColor::WHITE.lerp_rect(ink, screened),
        }, width.map(f64::from))
    };

    let drew = |document: &mut CadDocument,
                entity: &EntityType,
                earlier: &mut Vec<pages::Layer>,
                chain: &HashSet<String>,
                subject: &Subject|
     -> Result<ControlFlow<Expansion, Vec<pages::Layer>>, NEVec<CadError>> {
        let plot_pen = |common: &EntityCommon, layer: &Layer| -> Result<Pen, Refusal> {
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
            let width = Width::try_new((width / *context.unit).get::<ratio>()).map_err(|(WidthError::FiniteViolated | WidthError::GreaterOrEqualViolated)| Refusal::Unsupported)?;
            NormalizedF64::new(1.0 - transparency.as_percent()).map(|opacity| Pen { width, color: rasm_drawing::Color::Srgb(color), opacity, .. }).ok_or(Refusal::Unsupported)
        };

        let linetype = |common: &EntityCommon, layer: &Layer| -> Result<Option<Linetype>, Refusal> {
            let stated = match &common.linetype {
                name if name.is_empty() || name.eq_ignore_ascii_case("ByLayer") => overridden(document, layer, KnownXRecordKind::LayerViewportLinetypeOverride)
                    .as_ref()
                    .and_then(XRecordValue::as_handle)
                    .and_then(|handle| document.line_types.iter().find(|entry| entry.handle == handle))
                    .or_else(|| document.line_types.get(&layer.line_type)),
                name if name.eq_ignore_ascii_case("ByBlock") => None,
                _ => document.line_types.get(&common.linetype),
            };
            let (factor, target) = context.drafting.map_or_else(|| (context.frame.determinant().abs().sqrt(), Target::Model), |paper| (paper, Target::Drafting));
            match stated {
                Some(entry) if entry.is_complex() => Err(Refusal::Linetype),
                Some(entry) => dashes(entry.elements.iter().map(|element| element.length), document.header.linetype_scale * common.linetype_scale * factor)
                    .map_err(|DashesError::PredicateViolated| Refusal::Linetype)?
                    .map(|(dashes, offset)| {
                        NonNaNFinite::new(offset)
                            .map(|dash_offset| Linetype { dashes, alignment: Alignment::Start { dash_offset }, target })
                            .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| Refusal::Linetype)
                    })
                    .transpose(),
                None => Ok(None),
            }
        };

        let common = entity.common();
        let layer = document.layers.get(&common.layer).map_or_else(|| Cow::Owned(Layer::new(common.layer.clone())), Cow::Borrowed);
        let (frame, tolerance) = (context.frame, projection.tolerance);
        let name = Arc::<str>::from(layer.name.as_str());
        let print = if layer.is_plottable && !layer.name.eq_ignore_ascii_case("DEFPOINTS") { Visibility::Visible } else { Visibility::Hidden };
        let view = if layer.flags.off { Visibility::Hidden } else { Visibility::Visible };
        let piece = |elements: Vec<Element>| vec![pages::Layer { name: Arc::clone(&name), print, view, elements }];
        let refusing = |reason| CadError::Refused { subject: subject.clone(), reason };
        let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
        let inserted = |insert: &Insert| -> Result<Expansion, NEVec<CadError>> {
            let block_key = normalize_name(&insert.block_name);
            let record = document
                .block_records
                .get(&insert.block_name)
                .ok_or(Refusal::Undefined)
                .and_then(|record| (!chain.contains(&block_key)).then_some(record).ok_or(Refusal::Cycle))
                .map_err(|reason| NEVec::new(refusing(reason)))?;
            let base = match document.get_entity(record.block_entity_handle) {
                Some(EntityType::Block(block)) => block.base_point,
                _ => record.base_point,
            };
            let block = ordered(document, &insert.block_name)
                .into_iter()
                .map(|member| {
                    let mut member = Arc::unwrap_or_clone(member);
                    member.as_entity_mut().apply_transform(&Transform::from_translation(-base));
                    member
                })
                .collect::<Vec<_>>();
            match (insert.explode(&block), &block) {
                ([], [_, ..]) => Err(NEVec::new(refusing(Refusal::Unsupported))),
                (parts, _) => {
                    let entities = parts
                        .into_iter()
                        .filter_map(|part| match part {
                            EntityType::AttributeDefinition(definition) =>
                                definition.is_constant().then(|| EntityType::AttributeEntity(AttributeEntity::from_definition(&definition, Some(definition.default_value.clone())))),
                            shown => Some(shown),
                        })
                        .chain(insert.attributes.iter().cloned().map(EntityType::AttributeEntity))
                        .collect();
                    Ok(Expansion { entities, name: Some(block_key) })
                }
            }
        };
        let penned = || Validated::from(plot_pen(common, &layer).map_err(refusing));
        let stroked = |outline: Option<BezPath>| -> Result<Vec<pages::Layer>, NEVec<CadError>> {
            outline.map_or(Ok(Vec::new()), |outline| {
                Validated::from(Path::try_new(outline).map_err(|source| misshapen(LineworkError::from(source))))
                    .map3(penned(), Validated::from(linetype(common, &layer).map_err(refusing)), |path, pen, linetype| piece(vec![Element::Stroke { path, pen, linetype }]))
                    .ok()
            })
        };
        let filled = |region: Region| penned().map(|pen| piece(vec![Element::Fill { region, color: pen.color, opacity: pen.opacity }])).ok();
        let lettered = |shape: Either<&Text, &MText>| {
            text::lifted(shape, &document.text_styles, &projection.families, frame, tolerance, subject)
                .map_or_else(Validated::Fail, Validated::Good)
                .map2(penned(), |text::Lettering { text, background }, pen| {
                    piece(
                        iter::chain(
                            background.map(|(region, color)| Element::Fill { region, color: rasm_drawing::Color::Srgb(plotted(document, color, &layer).0), opacity: pen.opacity }),
                            iter::once(Element::Text { text, color: pen.color, opacity: pen.opacity }),
                        )
                        .collect(),
                    )
                })
                .ok()
        };
        let outlined = || curves::path(entity, frame, tolerance).map_err(|reason| NEVec::new(refusing(reason))).and_then(stroked);
        let polygon = |corners: &[Vector3], plane: Affine| {
            let mut points = corners.iter().map(|corner| plane * Point::new(corner.x, corner.y));
            Region::new(iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).collect::<BezPath>(), FillRule::NonZero, tolerance).map_err(|source| NEVec::new(misshapen(source)))
        };
        let hidden = layer.flags.frozen || common.invisible || context.viewport.is_some_and(|viewport| viewport.frozen_layers.contains(&layer.handle));
        match entity {
            _ if hidden => Ok(Vec::new()),
            EntityType::Line(_) | EntityType::Arc(_) | EntityType::Circle(_) | EntityType::Ellipse(_) | EntityType::Spline(_) | EntityType::Helix(_) | EntityType::Face3D(_) => outlined(),
            EntityType::LwPolyline(_) | EntityType::Polyline2D(_) | EntityType::Polyline(_) | EntityType::Polyline3D(_) => match curves::band(entity, frame, tolerance) {
                Ok(Some(region)) => filled(region),
                Ok(None) => outlined(),
                Err(source) => Err(NEVec::new(misshapen(source))),
            },
            EntityType::Text(text) => lettered(Either::Left(text)),
            EntityType::MText(mtext) => lettered(Either::Right(&**mtext)),
            EntityType::AttributeEntity(attribute) if !attribute.is_visible() => Ok(Vec::new()),
            EntityType::AttributeEntity(attribute) => attribute.embedded_mtext.as_deref().map_or_else(|| lettered(Either::Left(&attributed(attribute))), |mtext| lettered(Either::Right(mtext))),
            EntityType::AttributeDefinition(definition) => lettered(Either::Left(&attributed(&AttributeEntity::from_definition(definition, Some(definition.tag.clone()))))),
            EntityType::Hatch(hatch) if hatch.gradient_color.is_enabled() => Err(NEVec::new(refusing(Refusal::Gradient))),
            EntityType::Hatch(hatch) if hatch.is_solid =>
                Validated::from(curves::boundary(hatch, frame, tolerance, subject)).map2(penned(), |region, pen| piece(vec![Element::Fill { region, color: pen.color, opacity: pen.opacity }])).ok(),
            EntityType::Hatch(hatch) => {
                let family = |(index, line): (usize, &HatchPatternLine)| -> Result<Family, CadError> {
                    let dashed = dashes(line.dash_lengths.iter().copied(), 1.0).map_err(|DashesError::PredicateViolated| misshapen(LineworkError::Scaled(Dash::Array)))?;
                    let delta = (Affine::rotate(-line.angle) * Point::new(line.offset.x, line.offset.y)).to_vec2();
                    let shift = dashed.as_ref().map_or_default(|&(_, offset)| offset);
                    Family::try_new(Descriptor {
                        angle: line.angle,
                        origin: Point::new(line.base_point.x, line.base_point.y) - Vec2::from_angle(line.angle) * shift,
                        delta,
                        dashes: dashed.map(|(dashes, _)| dashes),
                    })
                    .map_err(|FamilyError::PredicateViolated| misshapen(LineworkError::Spacing { family: index, spacing: delta.y }))
                };
                Validated::from(curves::boundary(hatch, frame, tolerance, subject))
                    .map4(
                        penned(),
                        Validated::from(Placement::try_new(frame * curves::ocs(hatch.normal, hatch.elevation)).map_err(misshapen)),
                        hatch.pattern.lines.iter().enumerate().map(family).collect::<Validated<Vec<_>, _>>(),
                        |region, pen, placement, families| {
                            NEVec::try_from_vec(families).map_or_default(|families| piece(vec![Element::Hatch { region, pattern: Pattern { families, target: Target::Model }, placement, pen }]))
                        },
                    )
                    .ok()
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
                stroked((!elements.is_empty()).then_some(elements))
            }
            EntityType::Wipeout(wipeout) => match wipeout.clip_type {
                WipeoutClipType::Rectangular => polygon(&wipeout.corners(), frame),
                WipeoutClipType::Polygonal => polygon(&wipeout.world_boundary_vertices(), frame),
            }
            .map(|region| {
                mem::take(earlier)
                    .into_iter()
                    .map(|shown| pages::Layer { elements: vec![Element::Clip { region: region.clone(), keep: Side::Outside, elements: shown.elements.into() }], ..shown })
                    .collect()
            }),
            EntityType::Insert(insert) => return inserted(insert).map(ControlFlow::Break),
            EntityType::Dimension(dimension) if document.block_records.contains(&dimension.base().block_name) => {
                let mut insert = Insert::new(dimension.base().block_name.clone(), Vector3::ZERO);
                insert.common = dimension.base().common.clone();
                return inserted(&insert).map(ControlFlow::Break);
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
                [] => Err(NEVec::new(refusing(Refusal::Unsupported))),
                parts => return Ok(ControlFlow::Break(Expansion { entities: parts, name: None })),
            },
            EntityType::Light(_) | EntityType::Viewport(_) | EntityType::Block(_) | EntityType::BlockEnd(_) | EntityType::Seqend(_) => Ok(Vec::new()),
            EntityType::RasterImage(_)
            | EntityType::Underlay(_)
            | EntityType::Ole2Frame(_)
            | EntityType::Shape(_)
            | EntityType::Tolerance(_)
            | EntityType::SectionSymbol(_)
            | EntityType::ViewBorder(_)
            | EntityType::Extended(_)
            | EntityType::Unknown(_)
            | EntityType::Ray(_)
            | EntityType::XLine(_) => Err(NEVec::new(refusing(Refusal::Unsupported))),
        }
        .map(ControlFlow::Continue)
    };

    let space = Expansion { entities: ordered(drawing, space), name: Some(normalize_name(space)) };
    walked(&drew, drawing, &mut HashSet::new(), None, Validated::Good(Vec::new()), space).ok()
}

pub(crate) fn written(document: &mut CadDocument, space: &str, layers: Vec<pages::Layer>, unit: PositiveLength, authoring: &Authoring) -> Result<Vec<Handle>, NEVec<CadError>> {
    let frame = Affine::scale((*unit / Length::from(authoring.unit)).get::<ratio>());
    let space = Arc::<str>::from(space);
    layers
        .into_iter()
        .map(|pages::Layer { name, print, view, elements }| -> Result<Handle, NEVec<CadError>> {
            let (off, is_plottable) = (matches!(view, Visibility::Hidden), matches!(print, Visibility::Visible));
            let handle = if let Some(layer) = document.layers.get_mut(&name) {
                layer.flags.off = off;
                layer.is_plottable = is_plottable;
                layer.handle
            } else {
                let handle = document.allocate_handle();
                document.layers.add_or_replace(Layer { handle, flags: LayerFlags { off, ..LayerFlags::new() }, is_plottable, ..Layer::new(&*name) });
                handle
            };
            elements
                .into_iter()
                .enumerate()
                .map(|(index, element)| -> Result<(), NEVec<CadError>> {
                    let subject = Subject::Element { space: Arc::clone(&space), layer: Arc::clone(&name), index };
                    entities(document, element, &name, (frame, unit), authoring.tolerance, &subject)?.into_iter().try_for_each(|entity| {
                        document.add_entity_to_layout(entity, &space).map(|_| ()).map_err(|source| NEVec::new(CadError::Drawing { operation: Operation::Layout(Arc::clone(&space)), source }))
                    })
                })
                .map(|outcome| outcome.map_or_else(Validated::Fail, Validated::Good))
                .collect::<Validated<(), _>>()
                .ok()
                .map(|()| handle)
        })
        .map(|outcome| outcome.map_or_else(Validated::Fail, Validated::Good))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

#[stacksafe::stacksafe]
fn entities(
    document: &mut CadDocument,
    element: Element,
    layer: &str,
    (frame, unit): (Affine, PositiveLength),
    tolerance: StrictlyPositiveFinite,
    subject: &Subject,
) -> Result<Vec<EntityType>, NEVec<CadError>> {
    #[stacksafe::stacksafe]
    fn masked(element: &Element) -> bool {
        match element {
            Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => true,
            Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } => false,
            Element::Clip { elements, .. } => elements.iter().any(masked),
        }
    }
    let refusing = |reason| NEVec::new(CadError::Refused { subject: subject.clone(), reason });
    let misshapen = |source| NEVec::new(CadError::Geometry { subject: subject.clone(), source });
    let dxf_color = |color: &rasm_drawing::Color, opacity: NormalizedF64| match color {
        rasm_drawing::Color::Srgb(srgb) => {
            let Rgba8 { r, g, b, .. } = srgb.to_rgba8();
            Ok((Color::from_rgb(r, g, b), Transparency::from_percent(1.0 - opacity.get())))
        }
        rasm_drawing::Color::Cmyk(_) | rasm_drawing::Color::Spot { .. } => Err(refusing(Refusal::DeviceColor)),
    };
    let weighted = |width: Width| {
        (u8::MIN..=LineWeight::Default.to_dwg_index())
            .map(LineWeight::from_dwg_index)
            .filter_map(|weight| weight.millimeters().map(|millimeters| (weight, (millimeters - (*unit * width.into_inner()).get::<millimeter>()).abs())))
            .min_by(|(_, left), (_, right)| left.total_cmp(right))
            .map_or(LineWeight::Default, |(weight, _)| weight)
    };
    let placed = |region: &Region| Placement::try_new(frame).and_then(|placement| region.transform(placement)).map_err(misshapen);
    let styled = |mut entity: EntityType, (color, transparency): (Color, Transparency), line_weight: LineWeight, linetype: Option<String>| {
        let common = entity.common_mut();
        layer.clone_into(&mut common.layer);
        common.color = color;
        common.transparency = transparency;
        common.line_weight = line_weight;
        common.linetype = linetype.unwrap_or_else(|| mem::take(&mut common.linetype));
        entity
    };
    let mut lettered = |text: &rasm_drawing::Text, color: &rasm_drawing::Color, opacity: NormalizedF64| -> Result<Vec<EntityType>, NEVec<CadError>> {
        let (entity, style) = text::written(text, frame);
        let colored = dxf_color(color, opacity)?;
        if !document.text_styles.contains(&style.name) {
            let handle = document.allocate_handle();
            document.text_styles.add_or_replace(TextStyle { handle, ..style });
        }
        Ok(vec![styled(entity, colored, LineWeight::ByLayer, None)])
    };
    match element {
        Element::Stroke { path, pen, linetype } => {
            let colored = dxf_color(&pen.color, pen.opacity)?;
            let named = linetype
                .map(|linetype| -> Result<String, NEVec<CadError>> {
                    let offset = match linetype.alignment {
                        Alignment::Start { dash_offset } => dash_offset.get(),
                        Alignment::Center | Alignment::Corners { .. } => 0.0,
                    };
                    let scale = frame.determinant().abs().sqrt();
                    let lengths = curves::signed(&linetype.dashes, offset).into_iter().map(|length| length * scale).collect::<Vec<_>>();
                    if let Some(entry) = document.line_types.iter().find(|entry| entry.elements.iter().map(|dash| dash.length).eq(lengths.iter().copied())) {
                        Ok(entry.name.clone())
                    } else {
                        let name = lengths.iter().join(" ");
                        let handle = document.allocate_handle();
                        let entry = LineType {
                            handle,
                            elements: lengths.iter().map(|&length| LineTypeElement { length, complex: None }).collect(),
                            pattern_length: lengths.iter().map(|length| length.abs()).sum(),
                            ..LineType::new(name.clone())
                        };
                        document.line_types.add(entry).map(|()| name.clone()).map_err(|source| NEVec::new(CadError::Drawing { operation: Operation::Table(name), source }))
                    }
                })
                .transpose()?;
            let weight = weighted(pen.width);
            let mut path = path.into_inner();
            path.apply_affine(frame);
            Ok(curves::curves(&path).into_iter().map(|entity| styled(entity, colored, weight, named.clone())).collect())
        }
        Element::Fill { region, color, opacity } => {
            let colored = dxf_color(&color, opacity)?;
            placed(&region).map(|region| vec![styled(EntityType::Hatch(Box::new(Hatch { paths: curves::loops(&region), ..Hatch::solid() })), colored, LineWeight::ByLayer, None)])
        }
        Element::Hatch { region, pattern, placement, pen } => {
            let colored = dxf_color(&pen.color, pen.opacity)?;
            let drawing = frame * *placement;
            let [across_x, across_y, up_x, up_y, _, _] = drawing.as_coeffs();
            let (across, up) = (Vec2::new(across_x, across_y), Vec2::new(up_x, up_y));
            let reach = f64::EPSILON * 64.0 * across.hypot2();
            let similar = across.dot(up).abs() <= reach && (across.hypot2() - up.hypot2()).abs() <= reach;
            let (linear, scale) = similar.then(|| (drawing.with_translation(Vec2::ZERO), drawing.determinant().abs().sqrt())).ok_or_else(|| refusing(Refusal::Skew))?;
            let lines = pattern
                .families
                .iter()
                .map(|family| {
                    let along = (linear * Point::new(family.angle.cos(), family.angle.sin())).to_vec2();
                    let (origin, offset) = (drawing * family.origin, linear * (Affine::rotate(family.angle) * family.delta.to_point()));
                    HatchPatternLine {
                        angle: along.atan2(),
                        base_point: Vector2::new(origin.x, origin.y),
                        offset: Vector2::new(offset.x, offset.y),
                        dash_lengths: family.dashes.as_ref().map_or_default(|dashes| curves::signed(dashes, 0.0).into_iter().map(|length| length * scale).collect()),
                    }
                })
                .collect::<Vec<_>>();
            let rows = iter::zip(&pattern.families, &lines)
                .map(|(family, line)| {
                    iter::chain([line.angle.to_degrees(), line.base_point.x, line.base_point.y, family.delta.x * scale, family.delta.y * scale], line.dash_lengths.iter().copied()).join(",")
                })
                .join(" ");
            placed(&region).map(|region| {
                let hatch =
                    Hatch { paths: curves::loops(&region), pattern: HatchPattern { lines, ..HatchPattern::new(rows) }, pattern_type: HatchPatternType::Custom, is_solid: false, ..Hatch::new() };
                vec![styled(EntityType::Hatch(Box::new(hatch)), colored, weighted(pen.width), None)]
            })
        }
        Element::Text { text, color, opacity } => lettered(&text, &color, opacity),
        Element::Glyphs { run, color, opacity } => lettered(
            &rasm_drawing::Text {
                content: Arc::clone(&run.text),
                family: FontFamily::Single(FontFamilyName::Named(Cow::Owned(run.family.to_string()))),
                size: run.size,
                placement: run.placement,
                target: run.target,
                ..
            },
            &color,
            opacity,
        ),
        Element::Placed { .. } => Err(refusing(Refusal::Content)),
        Element::Clip { elements, .. } if elements.iter().any(masked) => Err(refusing(Refusal::Clipped)),
        Element::Clip { region, keep, elements } => cleanup::clip(elements, &region, keep, tolerance)
            .map_err(|errors| errors.into_nonempty_iter().map(|source| CadError::Geometry { subject: subject.clone(), source }).collect::<NEVec<_>>())?
            .into_iter()
            .map(|clipped| entities(document, clipped, layer, (frame, unit), tolerance, subject))
            .flatten_ok()
            .map(|outcome| outcome.map_or_else(Validated::Fail, Validated::Good))
            .collect::<Validated<Vec<_>, _>>()
            .ok(),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod curves;
mod text;
