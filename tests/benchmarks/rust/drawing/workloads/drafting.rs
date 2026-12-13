use core::f64::consts::FRAC_PI_4;
use core::iter;
use core::num::NonZero;
use std::collections::BTreeMap;
use std::sync::Arc;

use enum_map::EnumMap;
use indexmap::IndexMap;
use itertools::{Itertools as _, iproduct};
use kurbo::{Affine, Line, Point, Rect, Shape, Vec2};
use linebender_resource_handle::Blob;
use nonempty_collections::NEVec;
use parlance::{FontFamily, GenericFamily};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_drafting::dimensions::{self, Dimension, Measure, Orientation};
use rasm_drafting::notation::{self, Denominator, Inches, Increment, Sign, Subdivision};
use rasm_drafting::{Annotation, Arrowhead, Drawing, Head, IncludedAngle, Label, Layer, Lettering, Note, Output, Set, Sheet, Style, Terminator, Typesetter, Viewport, compose, draw, leaders};
use rasm_drawing::pages::Scale;
use rasm_drawing::{Element, Path, Pen, Placement, PositiveLength, Side, Text, Visibility};
use rust_decimal::Decimal;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::{inch, millimeter};

use super::{INK, TOLERANCE};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Writing {
    Latin,
    MixedScript,
}

impl Writing {
    fn texts(self, count: u32) -> Vec<Text> {
        (0..count)
            .map(|index| Text {
                content: match self {
                    Self::Latin => format!("RUN {index:05} AB-CD"),
                    Self::MixedScript => format!("RUN {index:05} ΑΒΓ ЖЗИ"),
                }
                .into(),
                family: FontFamily::Single(GenericFamily::SansSerif.into()),
                size: LETTERING,
                placement: Placement::default(),
                ..
            })
            .collect()
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Density {
    Spacious,
    Tight,
}

impl Density {
    fn step(self, index: u32) -> f64 {
        match self {
            Self::Tight if index.is_multiple_of(3) => TIGHT,
            Self::Spacious | Self::Tight => SPACIOUS + f64::from(index % 4),
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Reading {
    Decimal,
    Linear,
    Bearing,
}

impl Reading {
    fn readings(self, count: usize) -> Readings {
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        let (rendering, range) = match self {
            Self::Decimal => (Rendering::Decimal(notation::Decimal { increment: must(Increment::try_new(Decimal::new(1, 3))), .. }), -10_000.0..10_000.0),
            Self::Linear => (Rendering::Linear(notation::Linear::Imperial { inches: Inches::Fractional(must(Denominator::try_new(const { NonZero::new(16).unwrap() }))), .. }), 0.0..1_200.0),
            Self::Bearing => (
                Rendering::Bearing(notation::Angular::Sexagesimal { subdivision: Subdivision::Minute, decimal: notation::Decimal { increment: must(Increment::try_new(Decimal::ONE)), .. } }),
                0.0..FULL_TURN,
            ),
        };
        Readings { rendering, values: iter::repeat_with(|| generator.random_range(range.clone())).take(count).collect() }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x00DE_C1A1;
const FAMILY: &str = "Libertinus Serif";
const LAYER: &str = "model";
const LETTERING: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 2.5);
const TERMINATOR: PositiveFinite = as_const!(PositiveFinite, 3.0);
const PEN: Pen = Pen { width: as_const!(PositiveFinite, 0.2), color: INK, .. };
const SPANS: u32 = 10;
const TIGHT: f64 = 6.0;
const SPACIOUS: f64 = 24.0;
const ROW_PITCH: f64 = 20.0;
const LINE_OFFSET: f64 = 8.0;
const ADVANCE_SLACK: f64 = 1.0e-3;
const SLACK: f64 = 1.0e-9;
const MINUTE: f64 = 1.0 / 60.0;
const HALF_TURN: f64 = 180.0;
const FULL_TURN: f64 = 360.0;
const INCHES_PER_FOOT: f64 = 12.0;
const COLUMNS: u32 = 8;
const SLOTS: u32 = 64;
const MARGIN: f64 = 20.0;
const PITCH: Vec2 = Vec2::new(100.0, 70.0);
const ROOM: kurbo::Size = kurbo::Size::new(2_000.0, 1_500.0);
const SCALE: Scale = Scale { paper: NonZero::<u32>::MIN, model: NonZero::new(50).unwrap() };

// --- [MODELS] --------------------------------------------------------------------------

enum Rendering {
    Decimal(notation::Decimal),
    Linear(notation::Linear),
    Bearing(notation::Angular),
}

impl Rendering {
    fn step(&self) -> Option<f64> {
        match self {
            Self::Decimal(digits) => f64::try_from(digits.increment.into_inner()).ok(),
            Self::Linear(notation::Linear::Imperial { inches: Inches::Fractional(denominator), .. }) => Some(f64::from(denominator.into_inner().get()).recip()),
            Self::Bearing(notation::Angular::Sexagesimal { decimal, .. }) => f64::try_from(decimal.increment.into_inner()).ok().map(|minutes| minutes * MINUTE),
            Self::Linear(_) | Self::Bearing(_) => None,
        }
    }

    fn parsed(&self, line: &str) -> Option<f64> {
        match self {
            Self::Decimal(_) => line.parse().ok(),
            Self::Linear(_) => {
                let (feet, inches) = line.strip_suffix('"')?.split_once("'-")?;
                let (whole, fraction) = inches.split_once(' ').unwrap_or((inches, "0/1"));
                let [numerator, denominator] = fraction.split('/').map(str::parse::<f64>).collect_array::<2>()?.try_map(Result::ok)?;
                Some(feet.parse::<f64>().ok()?.mul_add(INCHES_PER_FOOT, whole.parse::<f64>().ok()? + numerator / denominator))
            }
            Self::Bearing(_) => {
                let [meridian, angle, departure] = line.split(' ').collect_array::<3>()?;
                let [degrees, minutes] = angle.split(|character: char| !character.is_ascii_digit()).filter(|part| !part.is_empty()).map(str::parse::<f64>).collect_array::<2>()?.try_map(Result::ok)?;
                let reduced = minutes.mul_add(MINUTE, degrees);
                match (meridian, departure) {
                    ("N", "E") => Some(reduced),
                    ("S", "E") => Some(HALF_TURN - reduced),
                    ("S", "W") => Some(HALF_TURN + reduced),
                    ("N", "W") => Some(FULL_TURN - reduced),
                    _ => None,
                }
            }
        }
    }

    fn distance(&self, found: f64, value: f64) -> f64 {
        match self {
            Self::Decimal(_) | Self::Linear(_) => (found - value).abs(),
            Self::Bearing(_) => {
                let turned = (found - value).rem_euclid(FULL_TURN);
                turned.min(FULL_TURN - turned)
            }
        }
    }
}

struct Readings {
    rendering: Rendering,
    values: Vec<f64>,
}

impl Readings {
    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [10_000, 1_000_000];
        iproduct!(Reading::VARIANTS, SIZES).map(|(&reading, count)| {
            Case::new(
                Id::new("notation", reading.into(), Size::new(count.strict_cast::<u64>(), "values")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || reading.readings(count),
                |readings| match &readings.rendering {
                    Rendering::Decimal(digits) => readings.values.iter().map(|&value| notation::decimal(digits, value, Sign::Negative)).join("\n"),
                    Rendering::Linear(linear) => readings.values.iter().map(|&value| notation::linear(linear, Length::new::<inch>(value), Sign::Negative)).join("\n"),
                    Rendering::Bearing(angular) => readings.values.iter().map(|&value| notation::bearing(angular, Angle::new::<degree>(value))).join("\n"),
                },
                |readings, rendered| {
                    let step = readings.rendering.step().or_refuse("notation states its increment")?;
                    let parsed = rendered.lines().map(|line| readings.rendering.parsed(line)).collect::<Option<Vec<_>>>().or_refuse("rendered text parses back")?;
                    Refused::equal(parsed.len(), readings.values.len(), "one line per value")?;
                    Refused::unless(
                        iter::zip(&parsed, &readings.values).all(|(&found, &value)| readings.rendering.distance(found, value) <= step / 2.0 + SLACK),
                        "parsed text equals its value at the notation's increment",
                    )?;
                    Ok(digest([rendered]))
                },
            )
            .concurrent()
        })
    }
}

struct Typesetting {
    setter: Typesetter,
    texts: Vec<Text>,
}

impl Typesetting {
    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [100, 10_000];
        iproduct!(Writing::VARIANTS, SIZES).map(|(&writing, count)| {
            Case::stateful(
                Id::new("typeset", writing.into(), Size::new(u64::from(count), "runs")),
                Throughput::Elements(u64::from(count)),
                move || Self { setter: typesetter(), texts: writing.texts(count) },
                |Self { setter, texts }| Iterator::try_collect::<Vec<_>>(&mut texts.iter().map(|text| setter.typeset(text))),
                |typesetting, typeset| {
                    let blocks = typeset.as_ref().map_err(|errors| Refused::joined("typesetter refused a run", errors))?;
                    Refused::equal(blocks.len(), typesetting.texts.len(), "one block per run")?;
                    iter::zip(blocks, &typesetting.texts).try_for_each(|(block, text)| {
                        let advance = block.runs.iter().flat_map(|run| &run.glyphs).map(|glyph| glyph.advance.x).sum::<f64>();
                        Refused::equal(block.runs.iter().map(|run| run.glyphs.len()).sum::<usize>(), text.content.chars().count(), "one glyph per character")?;
                        Refused::near(advance, block.extent.width(), ADVANCE_SLACK, "glyph advances span the line")
                    })?;
                    Ok(digest([blocks.iter().map(|block| block.runs.len()).sum::<usize>().to_le_bytes()]))
                },
            )
            .concurrent()
        })
    }
}

struct Outlining {
    elements: Vec<Element>,
    bounds: Vec<Rect>,
}

impl Outlining {
    fn new(writing: Writing, count: u32) -> (Self, Typesetter) {
        let mut setter = typesetter();
        let blocks = writing.texts(count).iter().map(|text| must(setter.typeset(text).map_err(|errors| Refused::joined("typesetter refused a fixture run", errors)))).collect::<Vec<_>>();
        let outlining = Self {
            elements: blocks.iter().flat_map(|block| block.runs.iter().cloned().map(|run| Element::Glyphs { run, color: INK, .. })).collect(),
            bounds: blocks.iter().flat_map(|block| iter::repeat_n(block.extent.inflate(LETTERING.get(), LETTERING.get()), block.runs.len())).collect(),
        };
        (outlining, setter)
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [100, 10_000];
        iproduct!(Writing::VARIANTS, SIZES).map(|(&writing, count)| {
            Case::warm_per_call(
                Id::new("glyph-outline", writing.into(), Size::new(u64::from(count), "runs")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(writing, count),
                |outlining| outlining.elements.clone(),
                |setter, _, elements| setter.shape(elements, Output::Outlines(TOLERANCE)),
                |outlining, shaped| {
                    let fills = shaped.as_ref().map_err(|errors| Refused::joined("shape refused the glyph runs", errors))?;
                    Refused::equal(fills.len(), outlining.bounds.len(), "one outline per glyph run")?;
                    let areas = iter::zip(fills, &outlining.bounds)
                        .map(|(element, bounds)| match element {
                            Element::Fill { region, .. } if bounds.contains_rect(region.bounding_box()) => Some(region.area().abs()),
                            _ => None,
                        })
                        .collect::<Option<Vec<_>>>()
                        .or_refuse("each run outlines into a fill within its line box")?;
                    Refused::unless(areas.iter().all(|&area| area > 0.0), "each outline holds area")?;
                    Ok(digest([areas.len().to_le_bytes()]))
                },
            )
        })
    }
}

struct Annotating {
    setter: Typesetter,
    style: Style,
    chains: Vec<Annotation>,
    labels: Vec<String>,
    ranges: Vec<Vec<[f64; 2]>>,
}

impl Annotating {
    fn new(density: Density, count: u32) -> Self {
        let ranges = (0..count / SPANS)
            .map(|row| {
                (row * SPANS..(row + 1) * SPANS)
                    .scan(0.0_f64, |station, index| {
                        let left = *station;
                        *station += density.step(index);
                        Some([left, *station])
                    })
                    .collect::<Vec<_>>()
            })
            .collect::<Vec<_>>();
        Self {
            setter: typesetter(),
            style: style(),
            chains: (0_u32..)
                .zip(&ranges)
                .map(|(row, spans)| {
                    let height = ROW_PITCH * f64::from(row);
                    Annotation::Dimension(Dimension {
                        measure: Measure::Linear(dimensions::Linear {
                            origin: Point::new(0.0, height),
                            ends: must(NEVec::try_from_vec(spans.iter().map(|&[_, right]| Point::new(right, height)).collect()).ok_or("each chain measures a span")),
                            offset: LINE_OFFSET,
                            ..
                        }),
                        ..
                    })
                })
                .collect(),
            labels: ranges.iter().flatten().map(|&[left, right]| format!("{:.1}", right - left)).collect(),
            ranges,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [50, 5_000];
        iproduct!(Density::VARIANTS, SIZES).map(|(&density, count)| {
            Case::stateful(
                Id::new("annotation", density.into(), Size::new(u64::from(count), "items")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(density, count),
                |annotating| draw(&mut annotating.setter, &annotating.style, Placement::default(), &annotating.chains),
                |annotating, drawn| {
                    let drawing = drawn.as_ref().map_err(|errors| Refused::joined("draw refused the dimension chains", errors))?;
                    let epsilon = TOLERANCE.get();
                    let masks = drawing.graphics.iter().flat_map(|graphics| &graphics.masks).map(Shape::bounding_box).collect::<Vec<_>>();
                    let elements = || drawing.graphics.iter().flat_map(|graphics| &graphics.elements);
                    let tight = annotating.ranges.iter().flatten().filter(|&&[left, right]| right - left < SPACIOUS).count();
                    let dot = FRAC_PI_4 * TERMINATOR.get().powi(2) / 2.0;
                    Refused::unless(labels(drawing).eq(annotating.labels.iter().map(String::as_str)), "each span's label states its measure")?;
                    Refused::equal(masks.len(), annotating.labels.len(), "one mask per span")?;
                    Refused::equal(drawing.graphics.len(), annotating.ranges.len(), "one graphic per chain")?;
                    Refused::unless(
                        iter::zip(&drawing.graphics, &annotating.ranges).zip(0_u32..).all(|((graphics, spans), row)| {
                            let line = f64::from(row).mul_add(ROW_PITCH, LINE_OFFSET);
                            graphics.masks.len() == spans.len()
                                && iter::zip(&graphics.masks, spans).all(|(mask, &[left, right])| {
                                    let bounds = mask.bounding_box();
                                    bounds.x0 >= left - epsilon && bounds.x1 <= right + epsilon && (bounds.center().y - line).abs() < epsilon
                                })
                        }),
                        "each label sits within its span on its dimension line",
                    )?;
                    Refused::unless(disjoint(&masks), "label masks do not overlap")?;
                    Refused::equal(
                        elements().filter(|element| matches!(element, Element::Clip { keep: Side::Outside, .. })).count(),
                        annotating.labels.len(),
                        "dimension lines break around each label",
                    )?;
                    Refused::equal(
                        elements().filter(|element| matches!(element, Element::Fill { region, .. } if region.area().abs() > dot)).count(),
                        2 * tight,
                        "tight spans substitute dot terminators",
                    )?;
                    Ok(digest(annotating.labels.iter().flat_map(|label| [label.as_bytes(), &[0_u8]])))
                },
            )
            .concurrent()
        })
    }
}

struct Composition {
    set: Set,
    placements: Vec<(Placement, Scale)>,
}

impl Composition {
    fn new(count: u32) -> Self {
        let placements = (0..count)
            .map(|index| {
                let offset = Vec2::new(PITCH.x.mul_add(f64::from(index % COLUMNS), MARGIN), PITCH.y.mul_add(f64::from(index % SLOTS / COLUMNS), MARGIN));
                (must(Placement::try_new(Affine::translate(offset))), SCALE)
            })
            .collect::<Vec<_>>();
        let room = || {
            let corners = [Point::ORIGIN, Point::new(ROOM.width, 0.0), Point::new(ROOM.width, ROOM.height), Point::new(0.0, ROOM.height)];
            corners
                .into_iter()
                .circular_tuple_windows()
                .chain([(Point::new(0.0, ROOM.height / 2.0), Point::new(ROOM.width, ROOM.height / 2.0))])
                .map(|(start, end)| Element::Stroke { path: must(Path::try_new(Line::new(start, end).to_path(TOLERANCE.get()))), pen: PEN, linetype: None })
                .collect::<Vec<_>>()
        };
        let viewport = |(index, &(placement, scale)): (usize, &(Placement, Scale))| {
            let note = Annotation::Note(Note { at: Point::new(ROOM.width / 2.0, ROOM.height / 2.0), label: Label { content: Arc::from(format!("ROOM {index:02}")), .. }, .. });
            (Arc::<str>::from(format!("V{index:03}")), Viewport { placement, scale, layers: BTreeMap::from([(Arc::from(LAYER), Layer { elements: room(), annotations: vec![note], .. })]), .. })
        };
        let style = Arc::new(style());
        let sheets = placements
            .iter()
            .enumerate()
            .chunks(SLOTS.strict_cast::<usize>())
            .into_iter()
            .zip(101_u32..)
            .map(|(group, number)| (Arc::<str>::from(format!("A-{number}")), Sheet { size: kurbo::Size::new(841.0, 594.0), style: Arc::clone(&style), viewports: group.map(viewport).collect(), .. }))
            .collect::<IndexMap<_, _>>();
        Self {
            set: must(Set::new(IndexMap::from([(Arc::from(LAYER), EnumMap::from_fn(|_| Visibility::Visible))]), sheets).map_err(|errors| Refused::joined("set refused the fixture sheets", errors))),
            placements,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [4, 640];
        SIZES.into_iter().map(|count| {
            Case::warm_per_call(
                Id::new("sheet-compose", "viewports", Size::new(u64::from(count), "viewports")),
                Throughput::Elements(u64::from(count)),
                move || (Self::new(count), typesetter()),
                |composition| composition.set.clone(),
                |setter, _, set| compose(setter, set),
                |composition, composed| {
                    let pages = composed.as_ref().map_err(|errors| Refused::joined("compose refused the sheet", errors))?;
                    let viewports = || pages.iter().flat_map(|page| &page.viewports);
                    Refused::equal(pages.len(), composition.placements.len().div_ceil(SLOTS.strict_cast::<usize>()), "each sheet composes one page")?;
                    Refused::unless(viewports().map(|viewport| (viewport.placement, viewport.scale)).eq(composition.placements.iter().copied()), "each viewport keeps its placement and scale")?;
                    Refused::unless(viewports().all(|viewport| !viewport.layers.is_empty()), "each viewport carries its model layer")?;
                    Ok(digest(pages.iter().flat_map(|page| [page.viewports.len().to_le_bytes(), page.layers.len().to_le_bytes()])))
                },
            )
            .pooled()
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn typesetter() -> Typesetter {
    must(
        Typesetter::new(typst_assets::fonts().map(|font| Blob::new(Arc::new(font))), [(GenericFamily::SansSerif, Arc::from(FAMILY))], [])
            .map_err(|errors| Refused::joined("typesetter refused the fixture fonts", errors)),
    )
}

fn style() -> Style {
    let terminator = Terminator { size: TERMINATOR, head: Head::Arrow { angle: must(IncludedAngle::try_new(Angle::new::<degree>(20.0))), arrowhead: Arrowhead::Filled }, pen: PEN };
    Style {
        pen: PEN,
        lettering: Lettering { family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 1.0), color: INK, .. },
        gap: as_const!(PositiveFinite, 0.5),
        linear: notation::Linear::Decimal { unit: notation::Unit::<Length>::new::<millimeter>(), decimal: notation::Decimal { increment: must(Increment::try_new(Decimal::new(1, 1))), .. }, .. },
        angular: notation::Angular::Sexagesimal { subdivision: Subdivision::Minute, decimal: notation::Decimal { increment: must(Increment::try_new(Decimal::ONE)), .. } },
        dimension: dimensions::Style { terminator: terminator.clone(), orientation: Orientation::Unidirectional, overshoot: as_const!(PositiveFinite, 1.5), substitute: Some(Head::Dot), .. },
        leader: leaders::Style { terminator: terminator.clone(), landing: TERMINATOR },
        arrow: terminator,
        unit: must(PositiveLength::try_new(Length::new::<millimeter>(1.0))),
        tolerance: TOLERANCE,
    }
}

fn labels(drawing: &Drawing) -> impl Iterator<Item = &str> {
    drawing.graphics.iter().flat_map(|graphics| &graphics.elements).filter_map(|element| match element {
        Element::Glyphs { run, .. } => Some(run.text.as_ref()),
        _ => None,
    })
}

fn disjoint(boxes: &[Rect]) -> bool {
    let epsilon = TOLERANCE.get();
    let sorted = boxes.iter().copied().sorted_unstable_by(|upper, lower| upper.y0.total_cmp(&lower.y0)).collect::<Vec<_>>();
    sorted
        .iter()
        .enumerate()
        .all(|(index, upper)| sorted.iter().skip(index + 1).take_while(|lower| lower.y0 < upper.y1 - epsilon).all(|lower| upper.x1.min(lower.x1) - upper.x0.max(lower.x0) <= epsilon))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { Typesetting::cases().chain(Outlining::cases()).chain(Annotating::cases()).chain(Readings::cases()).chain(Composition::cases()) }
