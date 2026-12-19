use core::f64::consts::{FRAC_PI_3, FRAC_PI_6};
use core::range::Range;
use core::{iter, slice};
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::Arc;

use fontdb::{Database, Source};
use fontique::{Attributes, Collection, CollectionOptions, FallbackKey, QueryFamily, SourceCache};
use itertools::{Either, Itertools as _};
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

use crate::errors::{Defect, Geometry, Lookup, indexed, validated};
use crate::graphics::{located, oriented, readable};
use crate::{DraftingError, Graphics, Style};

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
        let mut faces = HashMap::new();
        let registered = fonts
            .into_iter()
            .enumerate()
            .map(|(position, blob)| {
                let key = blob.id();
                let data = blob.clone().into_raw_parts().0;
                let mut candidates = collection.register_fonts(blob, None).into_iter().flat_map(|(family, infos)| infos.into_iter().map(move |info| (family, info.index()))).peekable();
                let invalid = DraftingError::Font { position };
                let registered = candidates.peek().is_some().ok_or(invalid).and_then(|()| {
                    candidates.try_for_each(|(family, index)| {
                        let (name, font) = collection.family_name(family).zip(Font::new(data.clone(), index)).ok_or(DraftingError::Font { position })?;
                        faces.insert((key, index), Face { family: Arc::from(name), font });
                        Ok(())
                    })
                });
                database.load_font_source(Source::Binary(data));
                registered
            })
            .collect::<Validated<(), _>>();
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
        let assignments = generics.into_iter().map(|(generic, name)| (Either::Left(generic), name)).chain(fallbacks.into_iter().map(|(script, name)| (Either::Right(script), name)));
        let assigned = assignments
            .map(|(designation, name)| {
                let id = collection.family_id(&name).ok_or_else(|| unknown(&name))?;
                match designation {
                    Either::Left(generic) => {
                        collection.generic_families(generic).next().is_none().then(|| named(generic, &name));
                        collection.append_generic_families(generic, iter::once(id));
                    }
                    Either::Right(script) => {
                        collection.append_fallbacks(FallbackKey::new(script, None), iter::once(id));
                    }
                }
                Ok(())
            })
            .collect::<Validated<(), _>>();
        registered
            .map2(assigned, |(), ()| Self {
                fonts: FontContext { collection, source_cache: SourceCache::default() },
                context: LayoutContext::new(),
                layout: Layout::new(),
                database: Arc::new(database),
                faces,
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
        let (extent, runs) = self.layout(text)?;
        runs.map(validated).collect::<Validated<_, _>>().map(|runs| Block { runs, extent }).ok()
    }

    pub fn layout(&mut self, text: &Text) -> Result<(Rect, impl Iterator<Item = Result<GlyphRun, NEVec<DraftingError>>>), NEVec<DraftingError>> {
        self.prepare(
            (&text.content, &text.spans),
            (&text.family, attributes(text.width, text.style, text.weight), text.size, &text.features),
            (text.max_advance, text.line_height, None),
            (text.placement, text.anchor, text.baseline, text.target),
        )
    }

    fn prepare<'typesetter, 'text>(
        &'typesetter mut self,
        (content, spans): (&'text Arc<str>, &[Span]),
        (family, attributes, cap_height, default_features): (&FontFamily<'static>, Attributes, StrictlyPositiveFinite, &[FontFeature]),
        (max_advance, line_height, fit): (Option<PositiveFinite>, Option<PositiveFinite>, Option<PositiveFinite>),
        (text_placement, anchor, baseline, target): (Placement, Anchor, Baseline, Target),
    ) -> Result<(Rect, impl Iterator<Item = Result<GlyphRun, NEVec<DraftingError>>> + use<'typesetter, 'text>), NEVec<DraftingError>> {
        let families = match family {
            FontFamily::Source(source) =>
                Cow::Owned(FontFamilyName::parse_css_list(source).collect::<Result<Vec<_>, _>>().map_err(|parse| DraftingError::Stack { list: Arc::from(source.as_ref()), source: parse })?),
            FontFamily::Single(name) => Cow::Borrowed(slice::from_ref(name)),
            FontFamily::List(names) => Cow::Borrowed(names.as_ref()),
        };
        let (index, em_per_cap_height) = self.cap_scale(&families, attributes)?;
        let invalid =
            |(InvalidNumber::NaN | InvalidNumber::Infinite | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Zero)| DraftingError::Face { index, defect: Defect::CapHeight };
        let size = StrictlyPositiveFinite::new(cap_height.get() * em_per_cap_height).map_err(invalid)?;
        let em = tf32::StrictlyPositiveFinite::new(size.get().cast()).map_err(invalid)?;
        let Self { fonts, context, layout, faces, .. } = self;
        let mut builder = context.ranged_builder(fonts, content, 1.0, false);
        let defaults = [
            Some(StyleProperty::FontFamily(families.as_ref().into())),
            Some(StyleProperty::FontSize(em.get())),
            Some(StyleProperty::FontWeight(attributes.weight)),
            Some(StyleProperty::FontWidth(attributes.width)),
            Some(StyleProperty::FontStyle(attributes.style)),
            Some(StyleProperty::FontFeatures(FontFeatures::List(Cow::Borrowed(default_features)))),
            line_height.map(|pitch| StyleProperty::LineHeight(LineHeight::Absolute(pitch.get().cast::<f32>()))),
        ];
        defaults.into_iter().flatten().for_each(|property| builder.push_default(property));
        spans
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
        builder.build_into(layout, content);
        let max_advance = max_advance.map(|advance| advance.get().cast::<f32>());
        layout.set_alignment(
            match anchor {
                Anchor::Start => Alignment::Start,
                Anchor::Middle => Alignment::Center,
                Anchor::End => Alignment::End,
            },
            AlignmentOptions { align_when_overflowing: true, ..AlignmentOptions::default() },
        );
        layout.break_all_lines(max_advance);
        let rtl = layout.is_rtl();
        let line_length = f64::from(max_advance.unwrap_or_else(|| layout.width()));
        let along = match fraction(anchor) {
            fraction if rtl => 1.0 - fraction,
            fraction => fraction,
        };
        let down = match baseline {
            Baseline::Top => 0.0,
            Baseline::Middle => layout.first_baseline().zip(layout.last_baseline()).map_or_default(|(first, last)| (f64::from(first) - cap_height.get()).midpoint(f64::from(last))),
            Baseline::Alphabetic => layout.first_baseline().map_or_default(f64::from),
            Baseline::Bottom => f64::from(layout.height()),
        };
        let extent = layout.lines().fold(Rect::new(0.0, 0.0, line_length, f64::from(layout.height())), |bounds, line| {
            let metrics = line.metrics();
            let [left, right] = match [metrics.inline_min_coord + metrics.offset, metrics.advance, metrics.hanging_advance].map(f64::from) {
                [left, advance, hanging] if rtl => [left + hanging, left + advance],
                [left, advance, hanging] => [left, left + advance - hanging],
            };
            bounds.union(Rect::new(left, f64::from(metrics.content_block_min_coord), right, f64::from(metrics.content_block_max_coord)))
        });
        let squeeze = match fit.map(|limit| limit.get() / extent.width()) {
            Some(ratio) if ratio <= 0.0 => Err(DraftingError::Geometry(Geometry::Extent)),
            Some(ratio) if ratio < 1.0 => Ok(Affine::scale_non_uniform(ratio, 1.0)),
            _ => Ok(Affine::IDENTITY),
        }?;
        let origin = squeeze.pre_translate(Vec2::new(-line_length * along, -down));
        let basis = *text_placement * origin;
        let runs = layout
            .lines()
            .flat_map(|line| {
                let mut clusters = line.runs().flat_map(|run| run.visual_clusters()).flat_map(|cluster| {
                    let range = cluster.text_range();
                    let end = cluster
                        .is_ligature_start()
                        .then(|| iter::successors(cluster.next_logical(), Cluster::next_logical).take_while(Cluster::is_ligature_continuation).last())
                        .flatten()
                        .map_or(range.end, |continuation| continuation.text_range().end);
                    cluster.glyphs().map(move |_| Range { start: range.start, end })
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
            .map(move |(glyph_run, glyphs)| {
                let run = glyph_run.run();
                let font = run.font();
                let synthesis = run.synthesis();
                let skew = synthesis.skew().map_or(Affine::IDENTITY, |angle| Affine::skew(-f64::from(angle).to_radians().tan(), 0.0));
                let placement = Placement::try_new(basis.pre_translate(Vec2::new(f64::from(glyph_run.offset()), f64::from(glyph_run.baseline()))) * skew).map_err(DraftingError::from);
                Validated::from(registered(faces, font))
                    .map2(Validated::from(placement), |face, placement| GlyphRun {
                        font: font.clone(),
                        family: face.family.clone(),
                        size,
                        variations: synthesis.variation_settings().map(|(tag, value)| FontVariation { tag, value }).collect(),
                        glyphs,
                        text: content.clone(),
                        placement,
                        target,
                    })
                    .ok()
            });
        Ok((origin.transform_rect_bbox(extent), runs))
    }

    #[stacksafe::stacksafe]
    pub fn shape(&mut self, elements: Vec<Element>, output: Output) -> Result<Vec<Element>, NEVec<DraftingError>> {
        fn outlined(faces: &HashMap<(u64, u32), Face>, memory: &mut Vec<u8>, run: &GlyphRun, tolerance: StrictlyPositiveFinite) -> Result<Region, NEVec<DraftingError>> {
            let font = instance(&registered(faces, &run.font)?.font, run.variations.iter().map(|variation| (variation.tag, variation.value)));
            let em = run.size.get() / f64::from(font.units_per_em());
            let placement = *run.placement;
            let outline_basis = placement * Affine::scale_non_uniform(em, -em);
            let scaler = ScalerFont::unhinted(font, None);
            let mut path = BezPath::new();
            run.glyphs
                .iter()
                .scan(Vec2::ZERO, |pen, glyph| {
                    let origin = *pen + glyph.offset;
                    *pen += glyph.advance;
                    Some((glyph, origin))
                })
                .map(|(glyph, origin)| {
                    let id = GlyphId::new(glyph.id);
                    scaler
                        .outline(id)
                        .ok_or(ScaleError::GlyphNotFound(id))
                        .and_then(|outline| {
                            memory.resize(memory.len().max(outline.required_memory_size()), 0);
                            outline.draw(DrawMemory::Buffer(memory), &mut Outline { path: &mut path, affine: outline_basis.with_translation((placement * origin.to_point()).to_vec2()) })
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
        indexed::<_, ()>(elements.into_iter().map(|source| match source {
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
    label.draw(typesetter, style, at, direction, anchor, baseline, label.max_advance, label.frame)
}

impl Label {
    pub(super) fn draw(
        &self,
        typesetter: &mut Typesetter,
        style: &Style,
        at: Point,
        direction: Vec2,
        anchor: Anchor,
        baseline: Baseline,
        max_advance: Option<PositiveFinite>,
        frame: Option<Frame>,
    ) -> Result<Graphics, NEVec<DraftingError>> {
        let upright = readable(direction);
        let (anchor, baseline) = match upright.dot(direction) {
            signed if signed.is_sign_negative() => (
                match anchor {
                    Anchor::Start => Anchor::End,
                    Anchor::End => Anchor::Start,
                    Anchor::Middle => anchor,
                },
                match baseline {
                    Baseline::Top => Baseline::Bottom,
                    Baseline::Bottom => Baseline::Top,
                    Baseline::Middle | Baseline::Alphabetic => baseline,
                },
            ),
            _ => (anchor, baseline),
        };
        let placement = Placement::try_new(oriented(at, upright)).map_err(DraftingError::from)?;
        let lettering = self.lettering.as_ref().unwrap_or(&style.lettering);
        let (extent, runs) = typesetter.prepare(
            (&self.content, &self.spans),
            (&lettering.family, attributes(lettering.width, lettering.style, lettering.weight), lettering.size, &lettering.features),
            (max_advance, lettering.line_height, self.fit),
            (placement, anchor, baseline, Target::Drafting),
        )?;
        let mut elements = runs.map(|run| validated(run).map(|run| Element::Glyphs { run, color: lettering.color.clone(), opacity: lettering.opacity })).collect::<Validated<Vec<_>, _>>().ok()?;
        let accuracy = style.tolerance.get();
        let gap = style.gap.get();
        let rect = extent.inflate(gap, gap);
        let outline = match frame {
            None | Some(Frame::Rectangle | Frame::Underline) => rect.to_path(accuracy),
            Some(Frame::Capsule) => rect.to_rounded_rect(rect.height() * 0.5).to_path(accuracy),
            Some(Frame::Circle) => Circle::new(rect.center(), rect.size().to_vec2().length() * 0.5).to_path(accuracy),
            Some(Frame::Hexagon) => {
                let reach = rect.height() * 0.5 * FRAC_PI_6.tan();
                let middle = rect.center().y;
                let mut outline = crate::paths::polyline([
                    Point::new(rect.x0 - reach, middle),
                    rect.origin(),
                    Point::new(rect.x1, rect.y0),
                    Point::new(rect.x1 + reach, middle),
                    Point::new(rect.x1, rect.y1),
                    Point::new(rect.x0, rect.y1),
                ]);
                outline.close_path();
                outline
            }
            Some(Frame::Triangle) => {
                let half = rect.height().mul_add(FRAC_PI_6.tan(), rect.width() * 0.5);
                let middle = rect.center().x;
                Triangle::new((middle - half, rect.y1), (middle, half.mul_add(-FRAC_PI_3.tan(), rect.y1)), (middle + half, rect.y1)).to_path(accuracy)
            }
        };
        let boundary = *placement * outline;
        let mask = style.mask(&boundary);
        let rule = match frame {
            None => None,
            Some(Frame::Underline) => Some(*placement * Line::new((rect.x0, rect.y1), (rect.x1, rect.y1)).to_path(accuracy)),
            Some(Frame::Rectangle | Frame::Capsule | Frame::Circle | Frame::Hexagon | Frame::Triangle) => Some(boundary),
        };
        Validated::from(rule.map(|rule_path| style.stroke(rule_path)).transpose())
            .map2(Validated::from(mask), |stroke, mask| {
                elements.extend(stroke);
                Graphics { elements, masks: vec![mask] }
            })
            .ok()
    }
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

pub(crate) fn attributes(width: tf32::StrictlyPositiveFinite, style: FontStyle, weight: FontWeight) -> Attributes {
    Attributes::new(parlance::FontWidth::from_ratio(width.get()), style.into(), weight.into())
}
