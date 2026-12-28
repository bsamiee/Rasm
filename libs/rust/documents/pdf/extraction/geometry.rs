use core::cmp::Reverse;
use core::iter;
use std::sync::{Arc, OnceLock};

use color::OpaqueColor;
use hayro_interpret::font::{Glyph, GlyphRun};
use hayro_interpret::pattern::Pattern;
use hayro_interpret::{BlendMode, ClipPath, Context, Device, DrawMode, DrawProps, Image, ImageDrawProps, InterpreterCache, InterpreterSettings, Paint, RenderContent, SoftMask, StrokeProps, interpret_page};
use hayro_syntax::object::dict::keys::{OC, OCG, TYPE};
use hayro_syntax::object::{Dict, Name, ObjectIdentifier};
use hayro_syntax::page::Page;
use itertools::Itertools as _;
use kurbo::{Affine, BezPath, Join, Line, ParamCurve as _, ParamCurveNearest as _, PathSeg, Point, Rect, Shape as _, Size, Stroke, StrokeOpts, Vec2, dash, flatten, segments, stroke};
use linesweeper::{BinaryOp, FillRule};
use nonempty_collections::NEVec;
use rasm_drawing::regions::{Region, boolean};
use rasm_drawing::strokes::{Alignment, Dash, Dashes, Linetype, MiterLimit, Pen};
use rasm_drawing::{Color, Element, LineworkError, Path, Target};
use rstar::primitives::{GeomWithData, Rectangle};
use rstar::{AABB, RTree};
use strict_num::NormalizedF64;
use typed_floats::tf64::{NonNaNFinite, PositiveFinite, StrictlyPositiveFinite};

use crate::document::frame;
use crate::{Document, PageError, PdfError};

use super::collected;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PATHS]

#[derive(Debug, Clone)]
pub struct Paths<'pdf> {
    pub mut(self) index: usize,
    pub mut(self) size: Size,
    pub mut(self) marks: Vec<Mark<'pdf>>,
    accuracy: StrictlyPositiveFinite,
}

#[derive(Clone, derive_more::Debug)]
pub struct Mark<'pdf> {
    pub mut(self) source: Path,
    pub mut(self) mode: DrawMode,
    #[debug(skip)]
    pub mut(self) properties: DrawProps<'pdf>,
    pub mut(self) layer: Option<ObjectIdentifier>,
    pub mut(self) group_opacity: f32,
    clip: Arc<Clip>,
}

impl Paths<'_> {
    pub fn elements(&self) -> Result<Vec<Element>, PdfError> {
        self.marks.iter().filter_map(|mark| mark.element(self.accuracy).transpose()).collect()
    }

    pub fn snap_index(&self) -> Result<SnapIndex, PdfError> {
        let candidates = self.marks.iter().enumerate()
            .filter(|(_, mark)| matches!(&mark.properties.paint, Paint::Color(_)))
            .map(|(mark, content)| content.curves(self.accuracy).map(|curves| curves.into_iter().map(move |segment| (mark, segment))))
            .process_results(|curves| curves.flatten().enumerate().map(|(order, (mark, segment))| {
                GeomWithData::new(Rectangle::from_aabb(envelope(segment.bounding_box())), (order, mark, segment))
            }).collect::<Vec<_>>())?;
        Ok(SnapIndex { tree: RTree::bulk_load(candidates), accuracy: self.accuracy })
    }
}

impl Mark<'_> {
    #[must_use]
    pub fn display_path(&self) -> BezPath { self.properties.transform * &*self.source }

    pub fn clip(&self, accuracy: StrictlyPositiveFinite) -> Result<Region, PdfError> {
        self.clip.region.as_ref().map_or_else(|| Region::new(self.clip.bounds, FillRule::NonZero, accuracy).map_err(PdfError::from), |region| Ok(region.clone()))
    }

    pub fn ink(&self, accuracy: StrictlyPositiveFinite) -> Result<Region, PdfError> {
        let area = |rule| Region::new(self.display_path(), fill_rule(rule), accuracy).map_err(PdfError::from);
        let band = |style: &StrokeProps| match style.line_width {
            0.0 => Ok(Region::default()),
            _ => {
                let transform = self.properties.transform;
                let [xx, xy, yx, yy, ..] = transform.as_coeffs();
                let expansion = (xx.hypot(xy)).hypot(yx.hypot(yy));
                let source = stroke(self.source.iter(), &stroke_style(style), &StrokeOpts::default(), accuracy.get() / expansion.max(1.0));
                Ok::<_, PdfError>(Region::new(transform * source, FillRule::NonZero, accuracy)?)
            }
        };
        let painted = match &self.mode {
            DrawMode::Fill(rule) => area(*rule),
            DrawMode::Stroke(style) => band(style),
            DrawMode::FillAndStroke(rule, style) => Ok(Region::union([&area(*rule)?, &band(style)?], accuracy)?),
            DrawMode::Invisible => Ok(Region::default()),
        }?;
        self.clip.limit(painted, accuracy)
    }

    pub fn element(&self, accuracy: StrictlyPositiveFinite) -> Result<Option<Element>, PdfError> {
        let solid = match &self.properties.paint {
            Paint::Color(color) => Some(color.to_rgba().components()),
            Paint::Pattern(_) => None,
        };
        solid.map(|[red, green, blue, alpha]| {
            let color = Color::Srgb(OpaqueColor::new([red, green, blue]));
            let opacity = NormalizedF64::new_clamped(f64::from(alpha * self.group_opacity));
            let stroke = match &self.mode {
                DrawMode::Stroke(style) => similarity(self.properties.transform).map(|scale| (style, scale)),
                DrawMode::Fill(_) | DrawMode::FillAndStroke(..) | DrawMode::Invisible => None,
            };
            match stroke {
                Some((style, scale)) if self.clip.region.is_none() => {
                    let width = PositiveFinite::new(f64::from(style.line_width) * scale)?;
                    let miter_limit = MiterLimit::try_new(f64::from(style.miter_limit))?;
                    let path = self.display_path();
                    let pen = Pen { width, color, opacity, cap: style.line_cap, join: style.line_join, miter_limit };
                    let reach = width.get() * match style.line_join {
                        Join::Miter if path.segments().nth(1).is_some() => miter_limit.into_inner(),
                        Join::Miter | Join::Round | Join::Bevel => 1.0,
                    };
                    match self.clip.bounds.contains_rect(path.bounding_box().inflate(reach, reach)) {
                        true => Ok(Some(Element::Stroke { path: Path::try_new(path).map_err(LineworkError::from)?, pen, linetype: linetype(style, scale)? })),
                        false if style.line_width == 0.0 => Ok(None),
                        false => self.ink(accuracy).map(|region| (!region.contours.is_empty()).then_some(Element::Fill { region, color: pen.color, opacity })),
                    }
                }
                _ => self.ink(accuracy).map(|region| (!region.contours.is_empty()).then_some(Element::Fill { region, color, opacity })),
            }
        }).transpose().map(Option::flatten)
    }

    fn curves(&self, accuracy: StrictlyPositiveFinite) -> Result<Vec<PathSeg>, PdfError> {
        let centerline = |style: &StrokeProps| {
            let pattern = style.dash_array.iter().copied().map(f64::from).collect::<Vec<_>>();
            let dashed = dash(self.source.iter(), f64::from(style.dash_offset), &pattern).map(|element| self.properties.transform * element);
            segments(dashed).flat_map(|segment| self.clip.segments(segment, accuracy)).collect::<Vec<_>>()
        };
        let edge = |rule| {
            let region = self.clip.limit(Region::new(self.display_path(), fill_rule(rule), accuracy)?, accuracy)?;
            Ok::<_, PdfError>(segments(region.path_elements(accuracy.get())).collect::<Vec<_>>())
        };
        match &self.mode {
            DrawMode::Fill(rule) => edge(*rule),
            DrawMode::Stroke(style) => Ok(centerline(style)),
            DrawMode::FillAndStroke(rule, style) => Ok(iter::chain(edge(*rule)?, centerline(style)).collect()),
            DrawMode::Invisible => Ok(Vec::new()),
        }
    }
}

// --- [SNAPPING]

#[derive(Debug)]
pub struct SnapIndex {
    tree: RTree<GeomWithData<Rectangle<[f64; 2]>, (usize, usize, PathSeg)>>,
    accuracy: StrictlyPositiveFinite,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SnapTarget {
    Vertex,
    Edge,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Snap {
    pub mark: usize,
    pub segment: PathSeg,
    pub parameter: f64,
}

impl Snap {
    #[must_use]
    pub fn point(self) -> Point { self.segment.eval(self.parameter) }
}

impl SnapIndex {
    #[must_use]
    pub fn nearest(&self, cursor: Point, tolerance: PositiveFinite, target: SnapTarget) -> Option<Snap> {
        cursor.is_finite().then_some(())?;
        let distance = tolerance.get();
        let reach = Rect::from_points(cursor, cursor).inflate(distance, distance);
        self.tree.locate_in_envelope_intersecting(envelope(reach)).filter_map(|candidate| {
            let (order, mark, segment) = candidate.data;
            let parameter = match target {
                SnapTarget::Vertex => [0.0, 1.0].into_iter().min_by(|left, right| segment.eval(*left).distance(cursor).total_cmp(&segment.eval(*right).distance(cursor)))?,
                SnapTarget::Edge => segment.nearest(cursor, self.accuracy.get()).t,
            };
            let hit = Snap { mark, segment, parameter };
            let separation = hit.point().distance(cursor);
            (separation <= distance).then_some((separation, Reverse(order), hit))
        })
        .min_by(|(left, left_order, _), (right, right_order, _)| left.total_cmp(right).then(left_order.cmp(right_order))).map(|(_, _, hit)| hit)
    }
}

// --- [INTERPRETATION]

pub(super) trait Capture<'pdf> {
    fn path(&mut self, _: Mark<'pdf>) {}
    fn image(&mut self, _: Image<'pdf, '_>, _: ImageDrawProps<'pdf>, _: Rect) {}
}

impl<'pdf> Capture<'pdf> for Vec<Mark<'pdf>> {
    fn path(&mut self, mark: Mark<'pdf>) { self.push(mark); }
}

struct Recorder<O> {
    output: O,
    accuracy: Option<StrictlyPositiveFinite>,
    clips: NEVec<Arc<Clip>>,
    opacities: NEVec<f32>,
    layers: Vec<Option<ObjectIdentifier>>,
    error: Option<PdfError>,
}

impl<O> Recorder<O> {
    fn clip(&mut self, rect: Rect, path: Option<&ClipPath>) {
        let parent = self.clips.last();
        let bounds = parent.bounds.intersect(rect);
        let intersected = self.accuracy.map(|accuracy| {
            let supplied = path.map(|path| Region::new(&path.path, fill_rule(path.fill), accuracy)).transpose()?;
            match (&parent.region, supplied) {
                (None, None) => Ok(None),
                (Some(prior), None) => Clip::new(bounds, None).limit(prior.clone(), accuracy).map(Some),
                (_, Some(shape)) => parent.limit(shape, accuracy).map(Some),
            }
        }).transpose().map(Option::flatten);
        let region = match intersected {
            Ok(region) => region,
            Err(error) => {
                self.error.get_or_insert(error);
                Some(Region::default())
            }
        };
        self.clips.push(Arc::new(Clip::new(bounds, region)));
    }
}

impl<'pdf, O> Device<'pdf> for Recorder<O>
where O: Capture<'pdf> {
    fn draw_path(&mut self, path: &BezPath, props: DrawProps<'pdf>, draw_mode: &DrawMode) {
        let group_opacity = *self.opacities.last();
        let clip = self.clips.last();
        let bounds = || {
            let source = path.bounding_box();
            let stroke = match draw_mode {
                DrawMode::Stroke(style) | DrawMode::FillAndStroke(_, style) => f64::from(style.line_width).abs() * f64::from(style.miter_limit.max(2.0)),
                DrawMode::Fill(_) | DrawMode::Invisible => 0.0,
            };
            props.transform.transform_rect_bbox(source.inflate(stroke, stroke))
        };
        (self.accuracy.is_some() && group_opacity > 0.0 && !clip.bounds.is_zero_area() && !matches!(draw_mode, DrawMode::Invisible) && clip.bounds.overlaps(bounds()) && paint_opacity(&props.paint) > 0.0)
            .then(|| match Path::try_new(path.clone()) {
                Ok(source) => self.output.path(Mark {
                    source, properties: props, mode: draw_mode.clone(), layer: self.layers.iter().rev().find_map(|layer| *layer),
                    group_opacity, clip: Arc::clone(clip),
                }),
                Err(error) => {
                    self.error.get_or_insert(LineworkError::from(error).into());
                }
            });
    }

    fn push_clip_path(&mut self, clip_path: &ClipPath) { self.clip(clip_path.path.bounding_box(), Some(clip_path)); }

    fn push_clip_rect(&mut self, rect: &Rect) { self.clip(*rect, None); }

    fn push_transparency_group(&mut self, opacity: f32, _: Option<SoftMask<'pdf>>, _: BlendMode, _: bool, _: bool) {
        self.opacities.push(opacity * *self.opacities.last());
    }

    fn draw_glyph_run(&mut self, glyph_run: &GlyphRun<'_, 'pdf>, props: DrawProps<'pdf>, draw_mode: &DrawMode) {
        (!matches!(draw_mode, DrawMode::Invisible)).then(|| {
            glyph_run.glyphs().iter().filter_map(|glyph| match &**glyph {
                Glyph::Type3(program) => Some((program, glyph.transform())),
                Glyph::Outline(_) => None,
            })
            .for_each(|(program, transform)| program.interpret(self, props.transform, transform, &props.paint))
        });
    }

    fn draw_image(&mut self, image: Image<'pdf, '_>, props: ImageDrawProps<'pdf>) {
        (*self.opacities.last() > 0.0).then(|| self.output.image(image, props, self.clips.last().bounds));
    }

    fn begin_marked_content(&mut self, tag: &[u8], properties: Option<&Dict<'_>>) {
        self.layers.push((tag == OC).then_some(properties).flatten().and_then(|properties| {
            properties.get::<Dict<'_>>(OC).as_ref().unwrap_or(properties).get::<Name<'_>>(TYPE)
                .filter(|kind| kind.as_ref() == OCG)
                .and(properties.get_ref(OC).map(Into::into).or_else(|| properties.obj_id()))
        }));
    }

    fn end_marked_content(&mut self) { self.layers.pop(); }

    fn pop_clip(&mut self) { self.clips.pop(); }

    fn pop_transparency_group(&mut self) { self.opacities.pop(); }
}

// --- [CLIPPING]

#[derive(Debug)]
struct Clip {
    bounds: Rect,
    region: Option<Region>,
    edges: OnceLock<RTree<GeomWithData<Rectangle<[f64; 2]>, Line>>>,
}

impl Clip {
    fn new(bounds: Rect, region: Option<Region>) -> Self {
        let bounds = region.as_ref().map_or(bounds, |region| bounds.intersect(region.bounding_box()));
        Self { bounds, region: region.filter(|region| region.as_rect() != Some(bounds)), edges: OnceLock::new() }
    }

    fn limit(&self, area: Region, accuracy: StrictlyPositiveFinite) -> Result<Region, PdfError> {
        match (&self.region, area.bounding_box()) {
            (_, _) if self.bounds.is_zero_area() || area.contours.is_empty() => Ok(Region::default()),
            (_, bounds) if self.bounds.intersect(bounds).is_zero_area() => Ok(Region::default()),
            (None, bounds) if self.bounds.contains_rect(bounds) => Ok(area),
            (None, _) => Ok(boolean(&area, [&Region::new(self.bounds, FillRule::NonZero, accuracy)?], BinaryOp::Intersection, accuracy)?),
            (Some(mask), _) => Ok(boolean(&area, [mask], BinaryOp::Intersection, accuracy)?),
        }
    }

    fn segments(&self, segment: PathSeg, accuracy: StrictlyPositiveFinite) -> Vec<PathSeg> {
        let bounds = segment.bounding_box();
        match self.region.as_ref() {
            _ if self.bounds.is_zero_area() || !self.bounds.overlaps(bounds) => Vec::new(),
            None if self.bounds.contains_rect(bounds) => vec![segment],
            region => {
                let edges = self.edges.get_or_init(|| {
                    let mut lines = Vec::new();
                    match region {
                        Some(region) => flatten(region.path_elements(accuracy.get()), accuracy.get(), |element| lines.push(element)),
                        None => lines.extend(self.bounds.path_elements(accuracy.get())),
                    }
                    RTree::bulk_load(segments(lines).filter_map(|segment| match segment {
                        PathSeg::Line(line) => Some(GeomWithData::new(Rectangle::from_aabb(envelope(Rect::from_points(line.p0, line.p1))), line)),
                        PathSeg::Quad(_) | PathSeg::Cubic(_) => None,
                    }).collect())
                });
                let boundaries = edges.locate_in_envelope_intersecting(envelope(bounds));
                iter::chain([0.0, 1.0], boundaries.flat_map(|edge| segment.intersect_line(edge.data)).map(|cut| cut.segment_t.clamp(0.0, 1.0)))
                    .sorted_unstable_by(f64::total_cmp)
                    .dedup()
                    .tuple_windows()
                    .filter_map(|(start, end)| {
                        let middle = segment.eval(start.midpoint(end));
                        let covered = region.map_or(self.bounds.contains(middle), |region| region.winding(middle) != 0);
                        (covered || edges.locate_in_envelope_intersecting(envelope(Rect::from_points(middle, middle))).any(|edge| edge.data.nearest(middle, accuracy.get()).distance_sq == 0.0))
                            .then(|| segment.subsegment(start..end))
                    })
                    .collect()
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXTRACTION]

pub fn paths<P>(document: &Document, pages: P, area: Option<Rect>, tolerance: StrictlyPositiveFinite) -> Result<Vec<Paths<'_>>, PdfError>
where P: IntoIterator<Item = usize> {
    area.map(|area| area.is_finite().then_some(()).ok_or(PdfError::Area(area))).transpose()?;
    let cache = InterpreterCache::new();
    let settings = InterpreterSettings { render_content: RenderContent::PAGE, ..InterpreterSettings::default() };
    collected(pages.into_iter().map(|index| {
        document.page(index).and_then(|page| capture(page, &cache, settings.clone(), Some((area, tolerance)), Vec::new()))
            .map(|(size, marks)| Paths { index, size, marks, accuracy: tolerance })
            .map_err(|source| PageError { index, source })
    }))
}

pub(super) fn capture<'pdf, O>(page: &Page<'pdf>, cache: &InterpreterCache<'pdf>, settings: InterpreterSettings, geometry: Option<(Option<Rect>, StrictlyPositiveFinite)>, output: O) -> Result<(Size, O), PdfError>
where O: Capture<'pdf> {
    let (transform, size) = frame(page);
    let paper = size.to_rect();
    let bounds = geometry.and_then(|(area, _)| area).map_or(paper, |area| paper.intersect(area.abs()));
    let mut context = Context::new(transform, bounds, cache, page.xref(), settings);
    let mut device = Recorder {
        output, accuracy: geometry.map(|(_, tolerance)| tolerance), clips: NEVec::new(Arc::new(Clip::new(bounds, None))),
        opacities: NEVec::new(1.0), layers: Vec::new(), error: None,
    };
    interpret_page(page, &mut context, &mut device);
    device.error.map_or(Ok((size, device.output)), Err)
}

// --- [NATIVE_STYLES]

fn envelope(bounds: Rect) -> AABB<[f64; 2]> {
    AABB::from_corners([bounds.x0.max(f64::MIN), bounds.y0.max(f64::MIN)], [bounds.x1.min(f64::MAX), bounds.y1.min(f64::MAX)])
}

const fn fill_rule(rule: hayro_interpret::FillRule) -> FillRule {
    match rule {
        hayro_interpret::FillRule::NonZero => FillRule::NonZero,
        hayro_interpret::FillRule::EvenOdd => FillRule::EvenOdd,
    }
}

fn paint_opacity(paint: &Paint<'_>) -> f32 {
    match paint {
        Paint::Color(color) => color.to_rgba().components()[3],
        Paint::Pattern(pattern) => match &**pattern {
            Pattern::Shading(shading) => shading.opacity,
            Pattern::Tiling(tiling) => tiling.opacity,
        },
    }
}

fn stroke_style(style: &StrokeProps) -> Stroke {
    Stroke::new(f64::from(style.line_width)).with_caps(style.line_cap).with_join(style.line_join).with_miter_limit(f64::from(style.miter_limit))
        .with_dashes(f64::from(style.dash_offset), style.dash_array.iter().copied().map(f64::from))
}

fn similarity(transform: Affine) -> Option<f64> {
    let [xx, xy, yx, yy, ..] = transform.as_coeffs();
    let across = Vec2::new(xx, xy);
    let down = Vec2::new(yx, yy);
    let scale = across.hypot();
    ((scale - down.hypot()).abs() <= f64::EPSILON * scale && across.dot(down).abs() <= f64::EPSILON * across.hypot2()).then_some(scale)
}

fn linetype(style: &StrokeProps, scale: f64) -> Result<Option<Linetype>, PdfError> {
    NEVec::try_from_vec(style.dash_array.iter().copied().map(|value| f64::from(value) * scale).collect()).map(|array| {
        let dashes = Dashes::try_new(array).map_err(|_| LineworkError::Scaled(Dash::Array))?;
        let dash_offset = NonNaNFinite::new(f64::from(style.dash_offset) * scale).map_err(|_| LineworkError::Scaled(Dash::Offset))?;
        Ok::<_, PdfError>(Linetype { dashes, alignment: Alignment::Start { dash_offset }, target: Target::Model })
    }).transpose()
}
