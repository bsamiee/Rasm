use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use fontdb::Family;
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Axis, BezPath, Cap, Join, PathEl, Point, Rect, Shape as _, Vec2};
use linesweeper::{BinaryOp, FillRule};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{Alignment, Dash, Dashes, DashesError, Linetype, MiterLimit, MiterLimitError, Pen};
use rasm_drawing::text::{Anchor, Baseline, FontStyle, FontWeight, FontWeightError};
use rasm_drawing::{Color, Content, Element, LineworkError, Path, Placement, PositiveLength, Side, Target, regions, strokes};
use strict_num::NormalizedF64;
use typed_floats::tf64::{NonNaNFinite, PositiveFinite, StrictlyPositiveFinite};
use typed_floats::{InvalidNumber, as_const};
use uom::ConstZero;
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length};
use uom::si::length::inch;
use usvg::tiny_skia_path::{self, PathSegment};
use usvg::{
    AlignmentBaseline, BaselineShift, BlendMode, ClipPath, DominantBaseline, FontStretch, Group, ImageHrefResolver, ImageKind, LineCap, LineJoin, Node, Options, Paint, PaintOrder, TextAnchor,
    TextChunk, TextFlow, Transform, Tree, WritingMode,
};
use validated::Validated;

use crate::errors::{Feature, Lookup, Subject, validated, within};
use crate::graphics::{colored, directed, filled, located, oriented, transformed};
use crate::paths::units;
use crate::text::{Label, Lettering, Typesetter, attributes, labelled};
use crate::{DraftingError, Graphics};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Base {
    Center,
    Origin,
    Id(Arc<str>),
}

#[derive(Debug, Clone, PartialEq)]
struct Slot {
    lettering: Lettering,
    content: Arc<str>,
    basis: Affine,
    anchor: Anchor,
    baseline: Baseline,
    fit: Option<PositiveFinite>,
    clips: Vec<Region>,
}

#[derive(Default)]
struct Lowered {
    elements: Vec<Element>,
    slots: BTreeMap<Arc<str>, Slot>,
}

impl Lowered {
    fn shaped(path: &usvg::Path, basis: Affine, tolerance: StrictlyPositiveFinite) -> Validated<Self, DraftingError> {
        let local = outline(path);
        let unsupported = || DraftingError::Unsupported(Feature::Stroke);
        let pen = |stroke: &usvg::Stroke, cap: Cap, join: Join, factor: f64| {
            Validated::from(width(f64::from(stroke.width().get()) * factor, Feature::Stroke)).map3(
                Validated::from(painted(stroke.paint(), stroke.opacity())),
                Validated::from(MiterLimit::try_new(f64::from(stroke.miterlimit().get())).map_err(|(MiterLimitError::FiniteViolated | MiterLimitError::GreaterOrEqualViolated)| unsupported())),
                |width, (color, opacity), miter_limit| Pen { width, color, opacity, cap, join, miter_limit },
            )
        };
        let linetype = |stroke: &usvg::Stroke, factor: f64| {
            stroke.dasharray().and_then(|lengths| lengths.iter().map(|&length| f64::from(length) * factor).try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>)).map_or(
                Validated::Good(None),
                |lengths| {
                    Validated::from(Dashes::try_new(lengths).map_err(|DashesError::PredicateViolated| DraftingError::from(LineworkError::Scaled(Dash::Array)))).map2(
                        Validated::from(NonNaNFinite::new(f64::from(stroke.dashoffset()) * factor).map_err(
                            |(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| LineworkError::Scaled(Dash::Offset).into(),
                        )),
                        |dashes, dash_offset| Some(Linetype { dashes, alignment: Alignment::Start { dash_offset }, target: Target::Drafting }),
                    )
                },
            )
        };
        let fill =
            path.fill().map(|fill| Validated::from(painted(fill.paint(), fill.opacity()).and_then(|(color, opacity)| filled(basis * &local, fill_rule(fill.rule()), color, opacity, tolerance))));
        let stroke = path.stroke().map(|stroke| {
            let magnitude = basis.determinant().abs();
            let scale = magnitude.sqrt();
            let major = basis.spectral_norm();
            let minor = magnitude / major;
            let cap = match stroke.linecap() {
                LineCap::Butt => Cap::Butt,
                LineCap::Round => Cap::Round,
                LineCap::Square => Cap::Square,
            };
            let join = match stroke.linejoin() {
                LineJoin::Miter | LineJoin::MiterClip => Join::Miter,
                LineJoin::Round => Join::Round,
                LineJoin::Bevel => Join::Bevel,
            };
            let line_width = f64::from(stroke.width().get());
            let reach = stroke.dasharray().map_or(line_width * 0.5, |_| local.perimeter(tolerance.get() / major).max(line_width * 0.5));
            let (factor, geometry) = match (major - minor) * reach {
                spread if spread > tolerance.get() => (1.0, StrictlyPositiveFinite::new(tolerance.get() / major).map(Either::Left).map_err(DraftingError::from)),
                _ => (scale, Path::try_new(basis * &local).map(Either::Right).map_err(|error| DraftingError::from(LineworkError::from(error)))),
            };
            validated(pen(stroke, cap, join, factor).map3(linetype(stroke, factor), Validated::from(geometry), |pen, linetype, geometry| (pen, linetype, geometry)).ok().and_then(
                |(pen, linetype, geometry)| match geometry {
                    Either::Left(accuracy) => filled(basis * strokes::outline(&local, &pen, linetype.as_ref(), accuracy), FillRule::NonZero, pen.color, pen.opacity, tolerance).map_err(NEVec::from),
                    Either::Right(outline) => Ok(Element::Stroke { path: outline, pen, linetype }),
                },
            ))
        });
        match path.paint_order() {
            PaintOrder::FillAndStroke => [fill, stroke],
            PaintOrder::StrokeAndFill => [stroke, fill],
        }
        .into_iter()
        .flatten()
        .collect::<Validated<Vec<_>, _>>()
        .map(|elements| Self { elements, slots: BTreeMap::new() })
    }

    fn raster(image: &usvg::Image, bytes: &[u8], basis: Affine) -> Validated<Self, DraftingError> {
        Validated::from(
            Placement::try_new(basis * Affine::map_unit_square(Rect::new(0.0, 0.0, f64::from(image.size().width()), f64::from(image.size().height()))))
                .map(|placement| Self { elements: vec![Element::Placed { content: Content::Raster(Arc::from(bytes)), placement, .. }], slots: BTreeMap::new() })
                .map_err(DraftingError::from),
        )
    }

    fn lettered(typesetter: &mut Typesetter, text: &usvg::Text, chunk: &TextChunk, span: &usvg::TextSpan, fill: &usvg::Fill, basis: Affine) -> Validated<Self, DraftingError> {
        let scale = basis.determinant().abs().sqrt();
        let spans = text.chunks().iter().flat_map(|part| part.spans().iter().map(move |piece| (part, piece)));
        let beyond_first = |shifts: &[f32]| shifts.iter().skip(1).any(|&shift| shift != 0.0);
        let mut pitches = text.chunks().array_windows().map(|[above, below]| above.y().zip(below.y()).map(|(top, bottom)| bottom - top));
        let pitch = pitches.next();
        let (stroked, styled, decorated) = spans
            .clone()
            .map(|(_, piece)| {
                let decoration = piece.decoration();
                (
                    piece.stroke().is_some(),
                    piece.small_caps() || !piece.apply_kerning() || !piece.font().variations().is_empty(),
                    piece.letter_spacing() != 0.0
                        || piece.word_spacing() != 0.0
                        || [decoration.underline(), decoration.overline(), decoration.line_through()].iter().any(Option::is_some)
                        || piece.baseline_shift().iter().any(|&shift| shift != BaselineShift::Baseline),
                )
            })
            .reduce(|(stroke, style, decoration), (stroked, styled, decorated)| (stroke || stroked, style || styled, decoration || decorated))
            .unwrap_or_default();
        let mixed = !spans
            .clone()
            .map(|(part, piece)| {
                (
                    part.anchor(),
                    piece.font(),
                    piece.font_size(),
                    piece.dominant_baseline(),
                    piece.alignment_baseline(),
                    piece.fill().map(|filling| match filling.paint() {
                        Paint::Color(color) => (Some(*color), filling.opacity()),
                        Paint::LinearGradient(_) | Paint::RadialGradient(_) | Paint::Pattern(_) => (None, filling.opacity()),
                    }),
                    piece.is_visible(),
                    piece.text_length(),
                )
            })
            .all_equal();
        let displaced = text.writing_mode() == WritingMode::TopToBottom || text.rotate().iter().any(|&rotation| rotation != 0.0) || beyond_first(text.dx()) || beyond_first(text.dy());
        let unstacked = text.chunks().iter().any(|part| part.x() != chunk.x() || matches!(part.text_flow(), TextFlow::Path(_)))
            || pitch.is_some_and(|first| first.is_none_or(|step| step <= 0.0 || !pitches.all(|next| next == first)));
        let declined = refused(&[(stroked, Feature::Stroke), (styled, Feature::Font), (decorated || mixed || displaced || unstacked, Feature::Layout)]);
        let font = span.font();
        let origin = Vec2::new(
            chunk.x().map_or_default(f64::from) + text.dx().first().copied().map_or_default(f64::from),
            chunk.y().map_or_default(f64::from) + text.dy().first().copied().map_or_default(f64::from),
        );
        let em = f64::from(span.font_size().get()) * scale;
        let stretch = match font.stretch() {
            FontStretch::UltraCondensed => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::ULTRA_CONDENSED.ratio()),
            FontStretch::ExtraCondensed => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::EXTRA_CONDENSED.ratio()),
            FontStretch::Condensed => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::CONDENSED.ratio()),
            FontStretch::SemiCondensed => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::SEMI_CONDENSED.ratio()),
            FontStretch::Normal => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::NORMAL.ratio()),
            FontStretch::SemiExpanded => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::SEMI_EXPANDED.ratio()),
            FontStretch::Expanded => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::EXPANDED.ratio()),
            FontStretch::ExtraExpanded => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::EXTRA_EXPANDED.ratio()),
            FontStretch::UltraExpanded => as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::ULTRA_EXPANDED.ratio()),
        };
        let families = font
            .families()
            .iter()
            .map(|family| match family {
                usvg::FontFamily::Serif => GenericFamily::Serif.into(),
                usvg::FontFamily::SansSerif => GenericFamily::SansSerif.into(),
                usvg::FontFamily::Cursive => GenericFamily::Cursive.into(),
                usvg::FontFamily::Fantasy => GenericFamily::Fantasy.into(),
                usvg::FontFamily::Monospace => GenericFamily::Monospace.into(),
                usvg::FontFamily::Named(name) => FontFamilyName::Named(Cow::Owned(name.clone())),
            })
            .collect::<Vec<_>>();
        let slant = match font.style() {
            usvg::FontStyle::Normal => FontStyle::Normal,
            usvg::FontStyle::Italic => FontStyle::Italic,
            usvg::FontStyle::Oblique => FontStyle::Oblique { angle: None },
        };
        let anchor = match chunk.anchor() {
            TextAnchor::Start => Anchor::Start,
            TextAnchor::Middle => Anchor::Middle,
            TextAnchor::End => Anchor::End,
        };
        let baseline = match (span.alignment_baseline(), span.dominant_baseline()) {
            (AlignmentBaseline::BeforeEdge | AlignmentBaseline::TextBeforeEdge | AlignmentBaseline::Hanging, _)
            | (AlignmentBaseline::Auto | AlignmentBaseline::Baseline, DominantBaseline::Hanging | DominantBaseline::TextBeforeEdge) => Baseline::Top,
            (AlignmentBaseline::Middle | AlignmentBaseline::Central | AlignmentBaseline::Mathematical, _)
            | (AlignmentBaseline::Auto | AlignmentBaseline::Baseline, DominantBaseline::Middle | DominantBaseline::Central | DominantBaseline::Mathematical) => Baseline::Middle,
            (AlignmentBaseline::AfterEdge | AlignmentBaseline::TextAfterEdge | AlignmentBaseline::Ideographic, _)
            | (AlignmentBaseline::Auto | AlignmentBaseline::Baseline, DominantBaseline::Ideographic | DominantBaseline::TextAfterEdge) => Baseline::Bottom,
            (AlignmentBaseline::Alphabetic, _)
            | (
                AlignmentBaseline::Auto | AlignmentBaseline::Baseline,
                DominantBaseline::Auto | DominantBaseline::UseScript | DominantBaseline::NoChange | DominantBaseline::ResetSize | DominantBaseline::Alphabetic,
            ) => Baseline::Alphabetic,
        };
        let content = Arc::<str>::from(text.chunks().iter().map(TextChunk::text).join("\n"));
        let distance = |value: f32| width(f64::from(value) * scale, Feature::Layout);
        let spacing = Validated::from(pitch.flatten().map(distance).transpose()).map2(Validated::from(span.text_length().map(distance).transpose()), |line_height, fit| (line_height, fit));
        let sized = Validated::from(
            FontWeight::try_new(f32::from(font.weight()))
                .map_err(|(FontWeightError::FiniteViolated | FontWeightError::GreaterOrEqualViolated | FontWeightError::LessOrEqualViolated)| DraftingError::Unsupported(Feature::Font)),
        )
        .map2(Validated::from(font_size(em)), |weight, _| weight)
        .ok()
        .and_then(|weight| {
            let (_, ratio) = typesetter.cap_scale(&families, attributes(stretch, slant, weight))?;
            font_size(em / ratio).map(|capital| (weight, capital)).map_err(NEVec::from)
        });
        declined
            .map4(validated(sized), Validated::from(painted(fill.paint(), fill.opacity())), spacing, |(), (weight, size), (color, opacity), (line_height, fit)| {
                (Arc::from(text.id()), Slot {
                    lettering: Lettering { family: FontFamily::List(Cow::Owned(families)), size, weight, width: stretch, style: slant, line_height, color, opacity, .. },
                    content,
                    basis: basis * Affine::translate(origin) * Affine::scale(scale.recip()),
                    anchor,
                    baseline,
                    fit,
                    clips: Vec::new(),
                })
            })
            .map(|named| Self { elements: Vec::new(), slots: BTreeMap::from([named]) })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Definition {
    elements: Vec<Element>,
    slots: BTreeMap<Arc<str>, Slot>,
    pub(crate) extent: Rect,
}

impl Definition {
    pub fn new(typesetter: &mut Typesetter, svg: &[u8], base: &Base, unit: PositiveLength, tolerance: StrictlyPositiveFinite) -> Result<Self, NEVec<DraftingError>> {
        fn lowered(group: &Group, basis: Affine, tolerance: StrictlyPositiveFinite, typesetter: &mut Typesetter) -> Validated<Lowered, DraftingError> {
            let basis = basis * affine(group.transform());
            let refusals = refused(&[
                (group.mask().is_some(), Feature::Mask),
                (!group.filters().is_empty(), Feature::Filter),
                (group.blend_mode() != BlendMode::Normal, Feature::Blend),
                (group.opacity() < usvg::Opacity::ONE, Feature::Opacity),
            ]);
            let mut contents = Lowered::default();
            let parts = group
                .children()
                .iter()
                .filter_map(|node| match node {
                    Node::Group(inner) => Some(lowered(inner, basis, tolerance, typesetter)),
                    Node::Path(path) if path.is_visible() => Some(Lowered::shaped(path, basis, tolerance)),
                    Node::Image(image) if image.is_visible() => Some(match image.kind() {
                        ImageKind::SVG(tree) => lowered(tree.root(), basis, tolerance, typesetter),
                        ImageKind::JPEG(bytes) | ImageKind::PNG(bytes) | ImageKind::GIF(bytes) | ImageKind::WEBP(bytes) => Lowered::raster(image, bytes.as_slice(), basis),
                    }),
                    Node::Text(text) => Some(match text.chunks() {
                        [chunk, ..]
                            if !text.id().is_empty()
                                && let [span, ..] = chunk.spans()
                                && let Some(fill) = span.fill().filter(|_| span.is_visible()) =>
                            Lowered::lettered(typesetter, text, chunk, span, fill, basis),
                        _ => lowered(text.flattened(), basis, tolerance, typesetter),
                    }),
                    Node::Path(_) | Node::Image(_) => None,
                })
                .map(|part| {
                    part.map(|child| {
                        contents.elements.extend(child.elements);
                        contents.slots.extend(child.slots);
                    })
                })
                .collect::<Validated<(), _>>();
            refusals.map3(parts, validated(clipped(group.clip_path(), basis, tolerance)), |(), (), clip| match clip {
                Some(region) => {
                    contents.slots.values_mut().for_each(|slot| slot.clips.push(region.clone()));
                    Lowered { elements: vec![Element::Clip { region, keep: Side::Inside, elements: contents.elements.into() }], ..contents }
                }
                None => contents,
            })
        }

        let options = Options {
            font_family: typesetter.database.family_name(&Family::Serif).to_owned(),
            image_href_resolver: ImageHrefResolver { resolve_data: ImageHrefResolver::default_data_resolver(), resolve_string: Box::new(|_, _| None) },
            fontdb: typesetter.database.clone(),
            ..Options::default()
        };
        let tree = Tree::from_data(svg, &options).map_err(DraftingError::from)?;
        let size = tree.size();
        let canvas = Rect::new(0.0, 0.0, f64::from(size.width()), f64::from(size.height()));
        let origin = match base {
            Base::Center => canvas.center(),
            Base::Origin => Point::ORIGIN,
            Base::Id(id) => tree
                .node_by_id(id)
                .map(|node| {
                    let bounds = node.abs_bounding_box();
                    Point::new(f64::from(bounds.left()).midpoint(f64::from(bounds.right())), f64::from(bounds.top()).midpoint(f64::from(bounds.bottom())))
                })
                .ok_or_else(|| DraftingError::Unknown { lookup: Lookup::Element, name: id.clone() })?,
        };
        let paper = Affine::scale(units(Length::new::<inch>(1.0), unit) / f64::from(options.dpi)).pre_translate(-origin.to_vec2());
        lowered(tree.root(), paper, tolerance, typesetter).map(|Lowered { elements, slots }| Self { elements, slots, extent: paper.transform_rect_bbox(canvas) }).ok()
    }

    pub fn slots(&self) -> impl Iterator<Item = (&str, &str)> { self.slots.iter().map(|(name, slot)| (name.as_ref(), slot.content.as_ref())) }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Instance {
    pub definition: Arc<Definition>,
    pub at: Point,
    pub angle: Angle = ConstZero::ZERO,
    pub scale: f64 = 1.0,
    pub mirror: Option<Axis> = None,
    pub target: Target = Target::Drafting,
    pub slots: BTreeMap<Arc<str>, Arc<str>> = BTreeMap::new(),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn draw(
    typesetter: &mut Typesetter,
    style: &crate::Style,
    placement: Placement,
    instance: &Instance,
    at: Point,
    replacement: Option<(&Arc<str>, &Arc<str>)>,
) -> Result<Graphics, NEVec<DraftingError>> {
    let Instance { definition, angle, scale, mirror, target, slots, .. } = instance;
    let reflection = match mirror {
        None => Affine::IDENTITY,
        Some(Axis::Horizontal) => Affine::FLIP_Y,
        Some(Axis::Vertical) => Affine::FLIP_X,
    };
    let positioned = match target {
        Target::Drafting => {
            let (point, direction) = located(placement, at, *angle);
            oriented(point, direction)
        }
        Target::Model => *placement * Affine::translate(at.to_vec2()) * Affine::rotate(angle.get::<radian>()),
    };
    let basis = positioned * Affine::scale(*scale) * reflection;
    let factor = basis.determinant().abs().sqrt();
    let scaled = |distance: PositiveFinite| width(distance.get() * factor, Feature::Font);
    let mut filled_slot = |Slot { lettering, content: authored, basis: local, anchor, baseline, fit, clips }: &Slot, content: Option<&Arc<str>>| -> Result<Graphics, NEVec<DraftingError>> {
        let label = Validated::from(font_size(lettering.size.get() * factor))
            .map3(Validated::from(lettering.line_height.map(scaled).transpose()), Validated::from(fit.map(scaled).transpose()), |size, line_height, fit| Label {
                content: content.unwrap_or(authored).clone(),
                lettering: Some(Lettering { size, line_height, ..lettering.clone() }),
                fit,
                ..
            })
            .ok()?;
        let anchored = basis * *local;
        let graphics = labelled(typesetter, style, &label, anchored * Point::ORIGIN, directed(anchored, Vec2::new(1.0, 0.0)).normalize(), *anchor, *baseline)?;
        let instance_placement = Placement::try_new(basis).map_err(DraftingError::from)?;
        clips.iter().try_fold(graphics, |Graphics { elements, masks }, clip| {
            let region = clip.transform(instance_placement).map_err(DraftingError::from)?;
            let masks = masks.iter().map(|mask| regions::boolean(mask, [&region], BinaryOp::Intersection, style.tolerance).map_err(DraftingError::from)).collect::<Validated<_, _>>().ok()?;
            Ok(Graphics { elements: vec![Element::Clip { region, keep: Side::Inside, elements: elements.into() }], masks })
        })
    };
    let replaced = |name: &Arc<str>| replacement.filter(|&(key, _)| key == name).map(|(_, content)| content);
    let unknown = slots
        .keys()
        .filter(|name| replaced(name).is_none())
        .merge(replacement.map(|(name, _)| name))
        .filter(|&name| !definition.slots.contains_key(name))
        .map(|name| Err::<(), _>(DraftingError::Unknown { lookup: Lookup::Slot, name: name.clone() }))
        .collect::<Validated<(), _>>();
    let placed = style.mask(definition.extent).map_err(NEVec::from).and_then(|mask| transformed(Graphics { elements: definition.elements.clone(), masks: vec![mask] }, basis));
    let set = definition
        .slots
        .iter()
        .map(|(name, slot)| within(&Subject::Named { lookup: Lookup::Slot, name: name.clone() }, filled_slot(slot, replaced(name).or_else(|| slots.get(name)))))
        .collect::<Validated<Graphics, _>>();
    unknown.map3(validated(placed), set, |(), drawn, texts| [drawn, texts].into_iter().collect()).ok()
}

fn refused(refusals: &[(bool, Feature)]) -> Validated<(), DraftingError> { refusals.iter().filter_map(|&(present, feature)| present.then_some(Err(DraftingError::Unsupported(feature)))).collect() }

fn width(value: f64, feature: Feature) -> Result<PositiveFinite, DraftingError> {
    PositiveFinite::new(value).map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| DraftingError::Unsupported(feature))
}

fn font_size(value: f64) -> Result<StrictlyPositiveFinite, DraftingError> {
    StrictlyPositiveFinite::new(value)
        .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| DraftingError::Unsupported(Feature::Font))
}

fn painted(paint: &Paint, opacity: usvg::Opacity) -> Result<(Color, NormalizedF64), DraftingError> {
    match paint {
        Paint::Color(usvg::Color { red, green, blue }) => colored(OpaqueColor::<Srgb>::from_rgb8(*red, *green, *blue).with_alpha(opacity.get())),
        Paint::LinearGradient(_) | Paint::RadialGradient(_) => Err(DraftingError::Unsupported(Feature::Gradient)),
        Paint::Pattern(_) => Err(DraftingError::Unsupported(Feature::Pattern)),
    }
}

fn clipped(clip: Option<&ClipPath>, basis: Affine, tolerance: StrictlyPositiveFinite) -> Result<Option<Region>, NEVec<DraftingError>> {
    fn area(group: &Group, basis: Affine, tolerance: StrictlyPositiveFinite) -> Validated<Region, DraftingError> {
        let basis = basis * affine(group.transform());
        let shapes = group
            .children()
            .iter()
            .filter_map(|node| match node {
                Node::Group(inner) => Some(area(inner, basis, tolerance)),
                Node::Path(path) =>
                    path.fill().filter(|_| path.is_visible()).map(|fill| Validated::from(Region::new(basis * outline(path), fill_rule(fill.rule()), tolerance).map_err(DraftingError::from))),
                Node::Text(text) => Some(area(text.flattened(), basis, tolerance)),
                Node::Image(_) => None,
            })
            .collect::<Validated<Vec<_>, _>>();
        let union = validated(shapes.ok().and_then(|parts| Region::union(&parts, tolerance).map_err(|error| DraftingError::from(error).into())));
        validated(bounded(union, group.clip_path(), basis, tolerance))
    }
    clip.map(|clip_path| bounded(area(clip_path.root(), basis * affine(clip_path.transform()), tolerance), clip_path.clip_path(), basis, tolerance)).transpose()
}

fn bounded(shape: Validated<Region, DraftingError>, clip: Option<&ClipPath>, basis: Affine, tolerance: StrictlyPositiveFinite) -> Result<Region, NEVec<DraftingError>> {
    shape.map2(validated(clipped(clip, basis, tolerance)), |shape, bound| (shape, bound)).ok().and_then(|(shape, bound)| match bound {
        None => Ok(shape),
        Some(region) => regions::boolean(&region, [&shape], BinaryOp::Intersection, tolerance).map_err(|error| DraftingError::from(error).into()),
    })
}

fn outline(path: &usvg::Path) -> BezPath {
    let point = |tiny_skia_path::Point { x, y }| Point::new(f64::from(x), f64::from(y));
    path.data()
        .segments()
        .map(|segment| match segment {
            PathSegment::MoveTo(to) => PathEl::MoveTo(point(to)),
            PathSegment::LineTo(to) => PathEl::LineTo(point(to)),
            PathSegment::QuadTo(control, to) => PathEl::QuadTo(point(control), point(to)),
            PathSegment::CubicTo(first, second, to) => PathEl::CurveTo(point(first), point(second), point(to)),
            PathSegment::Close => PathEl::ClosePath,
        })
        .collect()
}

fn affine(Transform { sx, kx, ky, sy, tx, ty }: Transform) -> Affine { Affine::new([sx, ky, kx, sy, tx, ty].map(f64::from)) }

const fn fill_rule(rule: usvg::FillRule) -> FillRule {
    match rule {
        usvg::FillRule::NonZero => FillRule::NonZero,
        usvg::FillRule::EvenOdd => FillRule::EvenOdd,
    }
}
