use core::f64::consts::{FRAC_PI_3, FRAC_PI_6};
use core::range::Range;
use core::{iter, slice};
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::Arc;

use fontdb::{Database, Source};
use fontique::{Attributes, Collection, CollectionOptions, FallbackKey, QueryFamily, SourceCache};
use itertools::Itertools as _;
use kurbo::{Affine, BezPath, Circle, Line, PathEl, Point, Rect, Shape as _, Triangle, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use parlance::{FontFamily, FontFamilyName, FontFeature, FontVariation, GenericFamily, Script};
use parley::{Alignment, AlignmentOptions, Cluster, FontContext, FontFeatures, Layout, LayoutContext, LineHeight, PositionedLayoutItem, StyleProperty};
use rasm_drawing::regions::Region;
use rasm_drawing::text::{Anchor, Baseline, FontStyle, FontWeight, Glyph, GlyphRun, Span, Text};
use rasm_drawing::{Color, Element, Placement, Target};
use skrifa::{DrawMemory, Font, GlyphId, PathSink, ScaleError, ScalerFont};
use strict_num::NormalizedF64;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use typed_floats::{InvalidNumber, as_const, tf32};
use uom::ConstZero;
use uom::si::f64::Angle;
use validated::Validated;

use crate::error::{indexed, validated};
use crate::graphics::{located, oriented, readable, stroked};
use crate::{Defect, DraftingError, Geometry, Graphics, Lookup, Style};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Frame {
    Rectangle,
    Capsule,
    Circle,
    Hexagon,
    Triangle,
    Underline,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Lettering {
    pub family: FontFamily<'static>,
    pub size: StrictlyPositiveFinite,
    pub weight: FontWeight = FontWeight::NORMAL,
    pub width: tf32::StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::NORMAL.ratio()),
    pub style: FontStyle = FontStyle::Normal,
    pub line_height: Option<PositiveFinite> = None,
    pub features: Vec<FontFeature> = Vec::new(),
    pub color: Color,
    pub opacity: NormalizedF64 = NormalizedF64::ONE,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Output {
    Glyphs,
    Outlines(StrictlyPositiveFinite),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Block {
    pub runs: Vec<GlyphRun>,
    pub extent: Rect,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Label {
    pub content: Arc<str>,
    pub spans: Vec<Span> = Vec::new(),
    pub lettering: Option<Lettering> = None,
    pub max_advance: Option<PositiveFinite> = None,
    pub fit: Option<PositiveFinite> = None,
    pub frame: Option<Frame> = None,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Note {
    pub at: Point,
    pub angle: Angle = ConstZero::ZERO,
    pub anchor: Anchor = Anchor::Start,
    pub baseline: Baseline = Baseline::Alphabetic,
    pub label: Label,
}

struct Face {
    family: Arc<str>,
    font: Font,
}

struct Outline<'path> {
    path: &'path mut BezPath,
    affine: Affine,
}

impl PathSink for Outline<'_> {
    fn move_to(&mut self, x: f32, y: f32) { self.path.push(self.affine * PathEl::MoveTo((x, y).into())); }

    fn line_to(&mut self, x: f32, y: f32) { self.path.push(self.affine * PathEl::LineTo((x, y).into())); }

    fn quad_to(&mut self, cx0: f32, cy0: f32, x: f32, y: f32) { self.path.push(self.affine * PathEl::QuadTo((cx0, cy0).into(), (x, y).into())); }

    fn curve_to(&mut self, cx0: f32, cy0: f32, cx1: f32, cy1: f32, x: f32, y: f32) { self.path.push(self.affine * PathEl::CurveTo((cx0, cy0).into(), (cx1, cy1).into(), (x, y).into())); }

    fn close(&mut self) { self.path.close_path(); }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(derive_more::Debug)]
pub struct Typesetter {
    #[debug(skip)]
    fonts: FontContext,
    #[debug(skip)]
    context: LayoutContext<()>,
    #[debug(skip)]
    layout: Layout<()>,
    pub(crate) database: Arc<Database>,
    #[debug(skip)]
    faces: HashMap<(u64, u32), Face>,
    #[debug(skip)]
    glyph_memory: Vec<u8>,
}

impl Typesetter {
    pub fn new<F, G, B>(fonts: F, generics: G, fallbacks: B) -> Result<Self, NEVec<DraftingError>>
    where
        F: IntoIterator<Item = Blob<u8>>,
        G: IntoIterator<Item = (GenericFamily, Arc<str>)>,
        B: IntoIterator<Item = (Script, Arc<str>)>,
    {
        let mut collection = Collection::new(CollectionOptions { shared: false, system_fonts: false });
        let mut database = Database::new();
        let registered = fonts
            .into_iter()
            .enumerate()
            .map(|(position, blob)| {
                let key = blob.id();
                let faces = collection
                    .register_fonts(blob.clone(), None)
                    .into_iter()
                    .flat_map(|(family, infos)| infos.into_iter().map(move |info| (family, info.index())))
                    .map(|(family, index)| {
                        collection.family_name(family).map(Arc::<str>::from).zip(Font::new(blob.clone().into_raw_parts().0, index)).map(|(name, font)| ((key, index), Face { family: name, font }))
                    })
                    .collect::<Option<Vec<_>>>()
                    .and_then(NEVec::try_from_vec)
                    .ok_or(DraftingError::Font { position });
                database.load_font_source(Source::Binary(blob.into_raw_parts().0));
                faces
            })
            .collect::<Validated<Vec<_>, _>>();
        let unknown = |name: &Arc<str>| DraftingError::Unknown { lookup: Lookup::Family, name: name.clone() };
        let mut named = |generic: GenericFamily, name: &str| match generic {
            GenericFamily::Serif => database.set_serif_family(name),
            GenericFamily::SansSerif => database.set_sans_serif_family(name),
            GenericFamily::Cursive => database.set_cursive_family(name),
            GenericFamily::Fantasy => database.set_fantasy_family(name),
            GenericFamily::Monospace => database.set_monospace_family(name),
            GenericFamily::SystemUi
            | GenericFamily::UiSerif
            | GenericFamily::UiSansSerif
            | GenericFamily::UiMonospace
            | GenericFamily::UiRounded
            | GenericFamily::Emoji
            | GenericFamily::Math
            | GenericFamily::FangSong => (),
        };
        let assigned = generics
            .into_iter()
            .map(|(generic, name)| {
                let id = collection.family_id(&name).ok_or_else(|| unknown(&name))?;
                collection.generic_families(generic).next().is_none().then(|| named(generic, &name));
                collection.append_generic_families(generic, iter::once(id));
                Ok::<_, DraftingError>(())
            })
            .collect::<Validated<(), _>>();
        let fallen = fallbacks
            .into_iter()
            .map(|(script, name)| {
                collection.family_id(&name).ok_or_else(|| unknown(&name)).map(|id| {
                    collection.append_fallbacks(FallbackKey::new(script, None), iter::once(id));
                })
            })
            .collect::<Validated<(), _>>();
        registered
            .map3(assigned, fallen, |faces, (), ()| Self {
                fonts: FontContext { collection, source_cache: SourceCache::default() },
                context: LayoutContext::new(),
                layout: Layout::new(),
                database: Arc::new(database),
                faces: faces.into_iter().flatten().collect(),
                glyph_memory: Vec::new(),
            })
            .ok()
    }

    pub(crate) fn cap_scale(&mut self, names: &[FontFamilyName<'_>], attributes: Attributes) -> Result<(u32, f64), DraftingError> {
        let Self { fonts, faces, .. } = self;
        let primary = {
            let mut query = fonts.collection.query(&mut fonts.source_cache);
            query.set_families(names.iter().map(|name| match name {
                FontFamilyName::Named(family) => QueryFamily::Named(family),
                FontFamilyName::Generic(generic) => QueryFamily::Generic(*generic),
            }));
            query.set_attributes(attributes);
            query.first_available_font()
        }
        .ok_or_else(|| DraftingError::Unknown { lookup: Lookup::Family, name: names.iter().join(", ").into() })?;
        let face = faces.get(&(primary.blob.id(), primary.index)).ok_or(DraftingError::Face { index: primary.index, defect: Defect::Unregistered })?;
        let font = instance(&face.font, primary.synthesis.variation_settings());
        font.metrics()
            .cap_height
            .map(|cap_height| f64::from(font.units_per_em()) / cap_height.to_f64())
            .filter(|&ratio| ratio.is_finite() && ratio > 0.0)
            .map(|ratio| (primary.index, ratio))
            .ok_or(DraftingError::Face { index: primary.index, defect: Defect::CapHeight })
    }

    pub fn typeset(&mut self, text: &Text) -> Result<Block, NEVec<DraftingError>> {
        let families = match &text.family {
            FontFamily::Source(source) =>
                Cow::Owned(FontFamilyName::parse_css_list(source).collect::<Result<Vec<_>, _>>().map_err(|parse| DraftingError::Stack { list: Arc::from(source.as_ref()), source: parse })?),
            FontFamily::Single(name) => Cow::Borrowed(slice::from_ref(name)),
            FontFamily::List(names) => Cow::Borrowed(names.as_ref()),
        };
        let attributes = Attributes::new(parlance::FontWidth::from_ratio(text.width.get()), text.style.into(), text.weight.into());
        let (index, ratio) = self.cap_scale(&families, attributes)?;
        let size = StrictlyPositiveFinite::new(text.size.get() * ratio).map_err(
            |(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| DraftingError::Face { index, defect: Defect::CapHeight },
        )?;
        let clustered = |cluster: &Cluster<'_, ()>| {
            let range = cluster.text_range();
            let end = cluster
                .is_ligature_start()
                .then(|| iter::successors(cluster.next_logical(), Cluster::next_logical).take_while(Cluster::is_ligature_continuation).last())
                .flatten()
                .map_or(range.end, |continuation| continuation.text_range().end);
            Range { start: range.start, end }
        };
        let Self { fonts, context, layout, faces, .. } = self;
        let mut builder = context.ranged_builder(fonts, &text.content, 1.0, false);
        let defaults = [
            Some(StyleProperty::FontFamily(families.as_ref().into())),
            Some(StyleProperty::FontSize(size.get().cast::<f32>())),
            Some(StyleProperty::FontWeight(attributes.weight)),
            Some(StyleProperty::FontWidth(attributes.width)),
            Some(StyleProperty::FontStyle(attributes.style)),
            Some(StyleProperty::FontFeatures(FontFeatures::List(Cow::Borrowed(&text.features)))),
            text.line_height.map(|pitch| StyleProperty::LineHeight(LineHeight::Absolute(pitch.get().cast::<f32>()))),
        ];
        defaults.into_iter().flatten().for_each(|property| builder.push_default(property));
        text.spans
            .iter()
            .flat_map(|Span { range, weight, style, features }| {
                let bounds = range.start..range.end;
                [
                    weight.map(|bold| StyleProperty::FontWeight(bold.into())),
                    style.map(|slant| StyleProperty::FontStyle(slant.into())),
                    (!features.is_empty()).then(|| StyleProperty::FontFeatures(FontFeatures::List(Cow::Borrowed(features)))),
                ]
                .into_iter()
                .flatten()
                .map(move |property| (property, bounds.clone()))
            })
            .for_each(|(property, bounds)| builder.push(property, bounds));
        builder.build_into(layout, &text.content);
        let max_advance = text.max_advance.map(|advance| advance.get().cast::<f32>());
        layout.set_alignment(
            match text.anchor {
                Anchor::Start => Alignment::Start,
                Anchor::Middle => Alignment::Center,
                Anchor::End => Alignment::End,
            },
            AlignmentOptions { align_when_overflowing: true, ..AlignmentOptions::default() },
        );
        layout.break_all_lines(max_advance);
        let rtl = layout.is_rtl();
        let line_length = f64::from(max_advance.unwrap_or_else(|| layout.width()));
        let along = match fraction(text.anchor) {
            fraction if rtl => 1.0 - fraction,
            fraction => fraction,
        };
        let down = match text.baseline {
            Baseline::Top => 0.0,
            Baseline::Middle => layout.first_baseline().zip(layout.last_baseline()).map_or_default(|(first, last)| (f64::from(first) - text.size.get()).midpoint(f64::from(last))),
            Baseline::Alphabetic => layout.first_baseline().map_or_default(f64::from),
            Baseline::Bottom => f64::from(layout.height()),
        };
        let origin = Affine::translate((-line_length * along, -down));
        let extent = layout.lines().fold(Rect::new(0.0, 0.0, line_length, f64::from(layout.height())), |bounds, line| {
            let metrics = line.metrics();
            let [left, right] = match [metrics.offset, metrics.advance, metrics.hanging_advance].map(f64::from) {
                [offset, advance, hanging] if rtl => [offset + hanging, offset + advance],
                [offset, advance, hanging] => [offset, offset + advance - hanging],
            };
            bounds.union_pt((left, 0.0)).union_pt((right, 0.0))
        });
        let runs = layout
            .lines()
            .flat_map(|line| {
                let mut clusters = line.runs().flat_map(|run| run.visual_clusters()).flat_map(|cluster| {
                    let range = clustered(&cluster);
                    cluster.glyphs().map(move |_| range)
                });
                let positioned = |item| match item {
                    PositionedLayoutItem::GlyphRun(run) => Some(run),
                    PositionedLayoutItem::InlineBox(_) => None,
                };
                line.items().filter_map(positioned).map(move |run| {
                    let glyphs = run
                        .glyphs()
                        .zip(clusters.by_ref())
                        .map(|(glyph, cluster)| Glyph { id: glyph.id, cluster, advance: Vec2::new(f64::from(glyph.advance), 0.0), offset: Vec2::new(f64::from(glyph.x), f64::from(glyph.y)) })
                        .collect();
                    (run, glyphs)
                })
            })
            .map(|(glyph_run, glyphs)| {
                let run = glyph_run.run();
                let font = run.font();
                let synthesis = run.synthesis();
                let skew = synthesis.skew().map_or(Affine::IDENTITY, |angle| Affine::skew(-f64::from(angle).to_radians().tan(), 0.0));
                let placement = Placement::try_new(*text.placement * origin * Affine::translate((f64::from(glyph_run.offset()), f64::from(glyph_run.baseline()))) * skew).map_err(DraftingError::from);
                Validated::from(registered(faces, font)).map2(Validated::from(placement), |face, placement| GlyphRun {
                    font: font.clone(),
                    family: face.family.clone(),
                    size,
                    variations: synthesis.variation_settings().map(|(tag, value)| FontVariation { tag, value }).collect(),
                    glyphs,
                    text: text.content.clone(),
                    placement,
                    target: text.target,
                })
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        Ok(Block { runs, extent: origin.transform_rect_bbox(extent) })
    }

    #[stacksafe::stacksafe]
    pub fn shape(&mut self, elements: Vec<Element>, output: Output) -> Result<Vec<Element>, NEVec<DraftingError>> {
        fn outlined(faces: &HashMap<(u64, u32), Face>, memory: &mut Vec<u8>, run: &GlyphRun, tolerance: StrictlyPositiveFinite) -> Result<Region, NEVec<DraftingError>> {
            let font = instance(&registered(faces, &run.font)?.font, run.variations.iter().map(|variation| (variation.tag, variation.value)));
            let em = run.size.get() / f64::from(font.units_per_em());
            let scaler = ScalerFont::unhinted(font, None);
            let mut path = BezPath::new();
            run.glyphs
                .iter()
                .scan(Affine::IDENTITY, |pen, glyph| {
                    let origin = pen.then_translate(glyph.offset);
                    *pen = pen.then_translate(glyph.advance);
                    Some((glyph, origin))
                })
                .map(|(glyph, origin)| {
                    let id = GlyphId::new(glyph.id);
                    scaler
                        .outline(id)
                        .ok_or(ScaleError::GlyphNotFound(id))
                        .and_then(|outline| {
                            memory.resize(memory.len().max(outline.required_memory_size()), 0);
                            outline.draw(DrawMemory::Buffer(memory), &mut Outline { path: &mut path, affine: *run.placement * origin * Affine::scale_non_uniform(em, -em) })
                        })
                        .map(|_metrics| ())
                        .map_err(|source| DraftingError::Outline { glyph: glyph.id, source })
                })
                .collect::<Validated<(), _>>()
                .ok()?;
            Region::new(path, FillRule::NonZero, tolerance).map_err(|error| DraftingError::from(error).into())
        }

        let painted = |typesetter: &mut Self, run: GlyphRun, color: Color, opacity: NormalizedF64| match output {
            Output::Glyphs => Validated::Good(Element::Glyphs { run, color, opacity }),
            Output::Outlines(tolerance) => validated(outlined(&typesetter.faces, &mut typesetter.glyph_memory, &run, tolerance)).map(|region| Element::Fill { region, color, opacity }),
        };
        let mut shaped = Vec::with_capacity(elements.len());
        indexed::<_, (), _>(elements.into_iter().map(|source| match source {
            Element::Text { text, color, opacity } => {
                let Block { runs, .. } = self.typeset(&text)?;
                runs.into_iter().map(|run| painted(self, run, color.clone(), opacity).map(|element| shaped.push(element))).collect::<Validated<(), _>>().ok()
            }
            Element::Glyphs { run, color, opacity } => painted(self, run, color, opacity).ok().map(|element| shaped.push(element)),
            Element::Clip { region, keep, elements: grouped } => self.shape(grouped.into_inner(), output).map(|children| shaped.push(Element::Clip { region, keep, elements: children.into() })),
            kept @ (Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Placed { .. }) => {
                shaped.push(kept);
                Ok(())
            }
        }))?;
        Ok(shaped)
    }
}

fn registered<'faces>(faces: &'faces HashMap<(u64, u32), Face>, font: &FontData) -> Result<&'faces Face, DraftingError> {
    faces.get(&(font.data.id(), font.index)).ok_or(DraftingError::Face { index: font.index, defect: Defect::Unregistered })
}

fn instance(font: &Font, variations: impl IntoIterator<Item = (parlance::Tag, f32)>) -> Font {
    font.instance_builder().variations(variations.into_iter().map(|(tag, value)| (skrifa::Tag::from_be_bytes(tag.to_bytes()), value))).build()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn labelled(typesetter: &mut Typesetter, style: &Style, label: &Label, at: Point, direction: Vec2, anchor: Anchor, baseline: Baseline) -> Result<Graphics, NEVec<DraftingError>> {
    let upright = readable(direction);
    let flipped = upright.dot(direction).is_sign_negative();
    let anchor = match (flipped, anchor) {
        (true, Anchor::Start) => Anchor::End,
        (true, Anchor::End) => Anchor::Start,
        (true, Anchor::Middle) | (false, Anchor::Start | Anchor::Middle | Anchor::End) => anchor,
    };
    let baseline = match (flipped, baseline) {
        (true, Baseline::Top) => Baseline::Bottom,
        (true, Baseline::Bottom) => Baseline::Top,
        (true, Baseline::Middle | Baseline::Alphabetic) | (false, Baseline::Top | Baseline::Middle | Baseline::Alphabetic | Baseline::Bottom) => baseline,
    };
    let placement = Placement::try_new(oriented(at, upright)).map_err(DraftingError::from)?;
    let Lettering { family, size, weight, width, style: slant, line_height, features, color, opacity } = label.lettering.as_ref().unwrap_or(&style.lettering);
    let block = typesetter.typeset(&Text {
        content: label.content.clone(),
        family: family.clone(),
        size: *size,
        placement,
        weight: *weight,
        width: *width,
        style: *slant,
        anchor,
        baseline,
        max_advance: label.max_advance,
        line_height: *line_height,
        features: features.clone(),
        spans: label.spans.clone(),
        target: Target::Drafting,
    })?;
    let (runs, extent) = match label.fit.map(|fit| fit.get() / block.extent.width()).filter(|&ratio| ratio < 1.0) {
        None => Ok((Ok(block.runs), block.extent)),
        Some(ratio) if ratio <= 0.0 => Err(DraftingError::Geometry(Geometry::Extent)),
        Some(ratio) => {
            let squeeze = Affine::scale_non_uniform(ratio, 1.0);
            let compression = *placement * squeeze * placement.inverse();
            Ok((
                block.runs.into_iter().map(|run| Placement::try_new(compression * *run.placement).map(|moved| GlyphRun { placement: moved, ..run })).collect::<Result<Vec<_>, _>>(),
                squeeze.transform_rect_bbox(block.extent),
            ))
        }
    }?;
    let accuracy = style.tolerance.get();
    let gap = style.gap.get();
    let rect = extent.inflate(gap, gap);
    let outline = match label.frame {
        None | Some(Frame::Rectangle | Frame::Underline) => rect.to_path(accuracy),
        Some(Frame::Capsule) => rect.to_rounded_rect(rect.height() * 0.5).to_path(accuracy),
        Some(Frame::Circle) => Circle::new(rect.center(), rect.size().to_vec2().length() * 0.5).to_path(accuracy),
        Some(Frame::Hexagon) => {
            let reach = rect.height() * 0.5 * FRAC_PI_6.tan();
            let middle = rect.center().y;
            [
                PathEl::MoveTo(Point::new(rect.x0 - reach, middle)),
                PathEl::LineTo(Point::new(rect.x0, rect.y0)),
                PathEl::LineTo(Point::new(rect.x1, rect.y0)),
                PathEl::LineTo(Point::new(rect.x1 + reach, middle)),
                PathEl::LineTo(Point::new(rect.x1, rect.y1)),
                PathEl::LineTo(Point::new(rect.x0, rect.y1)),
                PathEl::ClosePath,
            ]
            .into_iter()
            .collect()
        }
        Some(Frame::Triangle) => {
            let half = rect.height().mul_add(FRAC_PI_6.tan(), rect.width() * 0.5);
            let middle = rect.center().x;
            Triangle::new((middle - half, rect.y1), (middle, half.mul_add(-FRAC_PI_3.tan(), rect.y1)), (middle + half, rect.y1)).to_path(accuracy)
        }
    };
    let boundary = *placement * outline;
    let mask = Region::new(&boundary, FillRule::NonZero, style.tolerance).map_err(DraftingError::from);
    let rule = match label.frame {
        None => None,
        Some(Frame::Underline) => Some(*placement * Line::new((rect.x0, rect.y1), (rect.x1, rect.y1)).to_path(accuracy)),
        Some(Frame::Rectangle | Frame::Capsule | Frame::Circle | Frame::Hexagon | Frame::Triangle) => Some(boundary),
    };
    Validated::from(rule.map(|rule_path| stroked(rule_path, &style.pen, None)).transpose())
        .map3(Validated::from(mask), Validated::from(runs.map_err(DraftingError::from)), |stroke, mask, runs| Graphics {
            elements: runs.into_iter().map(|run| Element::Glyphs { run, color: color.clone(), opacity: *opacity }).chain(stroke).collect(),
            masks: vec![mask],
        })
        .ok()
}

pub(crate) fn draw(typesetter: &mut Typesetter, style: &Style, placement: Placement, note: &Note) -> Result<Graphics, NEVec<DraftingError>> {
    let Note { at, angle, anchor, baseline, label } = note;
    let (point, direction) = located(placement, *at, *angle);
    labelled(typesetter, style, label, point, direction, *anchor, *baseline)
}

pub(crate) const fn fraction(anchor: Anchor) -> f64 {
    match anchor {
        Anchor::Start => 0.0,
        Anchor::Middle => 0.5,
        Anchor::End => 1.0,
    }
}
