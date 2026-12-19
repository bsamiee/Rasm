use std::borrow::Cow;
use std::sync::Arc;

use acadrust::entities::{EntityType, Hatch, HatchPattern, HatchPatternLine, HatchPatternType};
use acadrust::objects::ObjectType;
use acadrust::tables::{Layer, LayerFlags, LineType, LineTypeElement, TextStyle};
use acadrust::{CadDocument, Color, DxfError, DxfVersion, Handle, LineWeight, Transparency, Vector2};
use color::Rgba8;
use itertools::Itertools as _;
use kurbo::{Affine, Point, Vec2};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parlance::{FontFamily, FontFamilyName};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Alignment;
use rasm_drawing::{Element, Placement, PositiveLength, Visibility, cleanup, pages};
use strict_num::NormalizedF64;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::radian;
use uom::si::f64::Length;
use uom::si::length::millimeter;
use uom::si::ratio::ratio;
use validated::Validated;

use crate::{CadError, NOISE, Operation, Refusal, Subject, Unit, curves, text};

#[derive(Debug, Clone, Copy)]
pub struct Authoring {
    pub tolerance: StrictlyPositiveFinite,
    pub unit: Unit = Unit::Millimeters,
    pub version: DxfVersion = DxfVersion::AC1032,
}

impl Authoring {
    pub fn author_layers(&self, layers: Vec<pages::Layer>, unit: PositiveLength) -> Result<CadDocument, NEVec<CadError>> {
        let mut document = self.document();
        self.write_layers(&mut document, "Model", layers, unit).map(|_| document)
    }

    #[must_use]
    pub(crate) fn document(&self) -> CadDocument {
        let mut document = CadDocument::with_version(self.version);
        document.header.insertion_units = self.unit as i16;
        document.header.measurement = self.unit.measurement() as i16;
        document
    }

    pub(crate) fn write_layers(&self, document: &mut CadDocument, space: &str, layers: Vec<pages::Layer>, unit: PositiveLength) -> Result<Vec<Handle>, NEVec<CadError>> {
        let frame = Affine::scale((*unit / Length::from(self.unit)).get::<ratio>());
        let space = Arc::<str>::from(space);
        let drawing = |source| CadError::Drawing { operation: Operation::Layout(space.clone()), source };
        let owner = match document.objects.get(&document.header.acad_layout_dict_handle) {
            Some(ObjectType::Dictionary(layouts)) => layouts.get(&space).and_then(|handle| document.objects.get(&handle)),
            _ => None,
        }
        .and_then(|object| match object {
            ObjectType::Layout(layout) => Some(layout.block_record),
            _ => None,
        })
        .ok_or_else(|| drawing(DxfError::Custom(format!("layout {space} has no block record"))))?;
        document.reserve_entities(layers.iter().map(|layer| layer.elements.len()).sum());
        layers
            .into_iter()
            .map(|pages::Layer { name, print, view, elements }| -> Result<Handle, NEVec<CadError>> {
                let (off, is_plottable) = (matches!(view, Visibility::Hidden), matches!(print, Visibility::Visible));
                let handle = match document.layers.get_mut(&name) {
                    Some(layer) => {
                        layer.flags.off = off;
                        layer.is_plottable = is_plottable;
                        layer.handle
                    }
                    None => {
                        let handle = document.allocate_handle();
                        document.layers.add_or_replace(Layer { handle, flags: LayerFlags { off, ..LayerFlags::default() }, is_plottable, ..Layer::new(&*name) });
                        handle
                    }
                };
                elements
                    .into_iter()
                    .enumerate()
                    .map(|(index, element)| -> Result<(), NEVec<CadError>> {
                        let subject = Subject::Element { space: space.clone(), layer: name.clone(), index };
                        entities(document, element, &name, (frame, unit), self.tolerance, &subject)?
                            .into_iter()
                            .try_for_each(|mut entity| {
                                entity.common_mut().owner_handle = owner;
                                document.add_entity(entity).map(drop)
                            })
                            .map_err(|source| drawing(source).into())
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
    let weighted = |width: PositiveFinite| {
        let millimeters = (*unit * width.get()).get::<millimeter>();
        (u8::MIN..=LineWeight::Default.to_dwg_index())
            .map(LineWeight::from_dwg_index)
            .filter_map(|weight| weight.millimeters().map(|candidate| (weight, (candidate - millimeters).abs())))
            .min_by(|(_, left), (_, right)| left.total_cmp(right))
            .map_or(LineWeight::Default, |(weight, _)| weight)
    };
    let placed = |region: &Region| Placement::try_new(frame).and_then(|placement| region.transform(placement)).map_err(misshapen);
    let styled = |mut entity: EntityType, (color, transparency): (Color, Transparency), line_weight: LineWeight, linetype: Option<&(String, Handle)>| {
        let common = entity.common_mut();
        layer.clone_into(&mut common.layer);
        common.color = color;
        common.transparency = transparency;
        common.line_weight = line_weight;
        linetype.into_iter().for_each(|(name, handle)| {
            common.linetype.clone_from(name);
            common.linetype_handle = Some(*handle);
        });
        entity
    };
    let mut lettered = |text: &rasm_drawing::text::Text, color: &rasm_drawing::Color, opacity: NormalizedF64| -> Result<Vec<EntityType>, NEVec<CadError>> {
        let (entity, style) = text::written(text, frame);
        let colored = dxf_color(color, opacity)?;
        (!document.text_styles.contains(&style.name)).then(|| {
            let handle = document.allocate_handle();
            document.text_styles.add_or_replace(TextStyle { handle, ..style });
        });
        Ok(vec![styled(entity, colored, LineWeight::ByLayer, None)])
    };
    match element {
        Element::Stroke { path, pen, linetype } => {
            let colored = dxf_color(&pen.color, pen.opacity)?;
            let named = linetype
                .map(|linetype| -> Result<(String, Handle), NEVec<CadError>> {
                    let offset = match linetype.alignment {
                        Alignment::Start { dash_offset } => dash_offset.get(),
                        Alignment::Center | Alignment::Corners { .. } => 0.0,
                    };
                    let scale = frame.determinant().abs().sqrt();
                    let lengths = curves::signed(&linetype.dashes, offset).map(|length| length * scale).collect::<Vec<_>>();
                    let held = document.line_types.iter().find(|entry| !entry.is_complex() && entry.elements.iter().map(|dash| dash.length).eq(lengths.iter().copied()));
                    let held = held.map(|entry| (entry.name.clone(), entry.handle));
                    held.map_or_else(
                        || {
                            let handle = document.allocate_handle();
                            let name = format!("LT{handle:X}");
                            let entry = LineType {
                                handle,
                                elements: lengths.iter().map(|&length| LineTypeElement { length, complex: None }).collect(),
                                pattern_length: lengths.iter().map(|length| length.abs()).sum(),
                                ..LineType::new(name.clone())
                            };
                            document.line_types.add(entry).map_err(|source| CadError::Drawing { operation: Operation::Table(name.clone()), source })?;
                            Ok((name, handle))
                        },
                        Ok,
                    )
                })
                .transpose()?;
            let weight = weighted(pen.width);
            Ok(curves::curves(&(frame * path.into_inner())).into_iter().map(|entity| styled(entity, colored, weight, named.as_ref())).collect())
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
            let similar = across.dot(up).abs() <= NOISE * across.hypot2() && almost::equal_with(across.hypot2(), up.hypot2(), NOISE);
            let (linear, scale) = similar.then(|| (drawing.with_translation(Vec2::ZERO), drawing.determinant().abs().sqrt())).ok_or_else(|| refusing(Refusal::Skew))?;
            let lines = pattern
                .families
                .iter()
                .map(|family| {
                    let angle = family.angle.get::<radian>();
                    let along = (linear * Point::new(angle.cos(), angle.sin())).to_vec2();
                    let (origin, offset) = (drawing * family.origin, linear * (Affine::rotate(angle) * family.delta.to_point()));
                    HatchPatternLine {
                        angle: along.atan2(),
                        base_point: Vector2::new(origin.x, origin.y),
                        offset: Vector2::new(offset.x, offset.y),
                        dash_lengths: family.dashes.as_ref().map_or_default(|dashes| curves::signed(dashes, 0.0).map(|length| length * scale).collect()),
                    }
                })
                .collect::<Vec<_>>();
            placed(&region).map(|region| {
                let hatch =
                    Hatch { paths: curves::loops(&region), pattern: HatchPattern { lines, ..HatchPattern::new("USER") }, pattern_type: HatchPatternType::UserDefined, is_solid: false, ..Hatch::new() };
                vec![styled(EntityType::Hatch(Box::new(hatch)), colored, weighted(pen.width), None)]
            })
        }
        Element::Text { text, color, opacity } => lettered(&text, &color, opacity),
        Element::Glyphs { run, color, opacity } => lettered(
            &rasm_drawing::text::Text {
                content: run.text.clone(),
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
