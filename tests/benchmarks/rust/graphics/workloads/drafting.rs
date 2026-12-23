use core::f64::consts::FRAC_PI_4;
use core::iter;
use core::num::NonZero;
use std::collections::BTreeMap;
use std::sync::Arc;

use enum_map::EnumMap;
use indexmap::IndexMap;
use itertools::{EitherOrBoth, Itertools as _, iproduct, izip};
use kurbo::{Affine, Line, PathSeg, Point, Rect, Shape, Vec2};
use linebender_resource_handle::Blob;
use nonempty_collections::NEVec;
use parlance::{FontFamily, GenericFamily};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drafting::dimensions::{self, Dimension, Measure, Orientation};
use rasm_drafting::notation::{self, Denominator, Inches, Increment, Sign, Subdivision};
use rasm_drafting::sheets::{Layer, Set, Sheet, Viewport, compose};
use rasm_drafting::terminators::{Arrowhead, Head, IncludedAngle, Terminator};
use rasm_drafting::text::{Label, Lettering, Note, Output, Typesetter};
use rasm_drafting::{Annotation, DraftingError, Style, draw, leaders};
use rasm_drawing::pages::{Page, Scale};
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::Text;
use rasm_drawing::{Element, Placement, PositiveLength, Side, Visibility};
use rust_decimal::Decimal;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::{inch, millimeter};

use super::{INK, TOLERANCE, stroke};

// --- [VALUES] --------------------------------------------------------------------------

const LETTERING: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 2.5);

const PEN: Pen = Pen { width: as_const!(PositiveFinite, 0.2), color: INK, .. };
const SPACIOUS: f64 = 24.0;
const SPANS: usize = 10;
const TERMINATOR: PositiveFinite = as_const!(PositiveFinite, 3.0);

const FULL_TURN: f64 = 360.0;
const HALF_TURN: f64 = 180.0;
const MINUTE: f64 = 1.0 / 60.0;

const COLUMNS: u32 = 8;
const MARGIN: f64 = 20.0;
const PITCH: Vec2 = Vec2::new(100.0, 70.0);
const ROOM: Rect = Rect::new(0.0, 0.0, 2_000.0, 1_500.0);
const SLOTS: u32 = 64;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TEXT]

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Writing {
    Latin,
    MixedScript,
}

impl Writing {
    fn texts(self, count: u32) -> impl Iterator<Item = Text> {
        let suffix = match self {
            Self::Latin => "AB-CD",
            Self::MixedScript => "ΑΒΓ ЖЗИ",
        };
        (0..count).map(move |index| Text {
            content: format!("RUN {index:05} {suffix}").into(),
            family: FontFamily::Single(GenericFamily::SansSerif.into()),
            size: LETTERING,
            placement: Placement::default(),
            ..
        })
    }
}

struct Typesetting {
    setter: Typesetter,
    texts: Vec<Text>,
}

struct Outlining {
    elements: Vec<Element>,
    bounds: Vec<Rect>,
}

impl Outlining {
    fn new(writing: Writing, count: u32) -> (Self, Typesetter) {
        let mut setter = typesetter();
        let capacity = count.strict_cast::<usize>();
        let mut outlining = Self { elements: Vec::with_capacity(capacity), bounds: Vec::with_capacity(capacity) };
        must(
            writing
                .texts(count)
                .try_for_each(|text| -> Result<(), NEVec<DraftingError>> {
                    let (extent, runs) = setter.layout(&text)?;
                    let bounds = extent.inflate(LETTERING.get(), LETTERING.get());
                    runs.process_results(|runs| {
                        runs.for_each(|run| {
                            outlining.elements.push(Element::Glyphs { run, color: INK, .. });
                            outlining.bounds.push(bounds);
                        })
                    })
                })
                .map_err(Refused::joining("typesetter refused a fixture run")),
        );
        (outlining, setter)
    }
}

// --- [ANNOTATIONS]

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Density {
    Spacious,
    Tight,
}

struct Annotating {
    setter: Typesetter,
    style: Style,
    chains: Vec<Annotation>,
}

impl Annotating {
    fn new(density: Density, count: usize) -> Self {
        Self {
            setter: typesetter(),
            style: style(),
            chains: Vec::from_fn(count / SPANS, |row| {
                let height = 20.0 * row as f64;
                let stations = (row * SPANS..(row + 1) * SPANS).scan(0.0, |station, index| {
                    *station += match density {
                        Density::Tight if index.is_multiple_of(3) => 6.0,
                        Density::Spacious | Density::Tight => SPACIOUS + f64::from((index % 4).strict_cast::<u8>()),
                    };
                    Some(Point::new(*station, height))
                });
                Annotation::Dimension(Dimension {
                    measure: Measure::Linear { origin: Point::new(0.0, height), ends: must(NEVec::try_from_vec(stations.collect()).ok_or("each chain measures a span")), offset: 8.0, .. },
                    ..
                })
            }),
        }
    }
}

// --- [NOTATION]

#[derive(Clone, Copy, IntoStaticStr)]
#[strum(serialize_all = "kebab-case")]
enum Rendering {
    Decimal(notation::Decimal),
    Linear(notation::Linear),
    Bearing(notation::Angular),
}

struct Readings {
    rendering: Rendering,
    values: Vec<f64>,
}

impl Readings {
    fn checked(&self, rendered: &str) -> Result<u64, Refused> {
        let absolute = |found: f64, value: f64| (found - value).abs();
        let notation: Option<(f64, fn(&str) -> Result<f64, Refused>, fn(f64, f64) -> f64)> = match &self.rendering {
            Rendering::Decimal(digits) =>
                Some((f64::try_from(digits.increment.into_inner()).or_refuse("notation states its increment")?, |line| line.parse().or_refuse("rendered decimal parses back"), absolute)),
            Rendering::Linear(notation::Linear::Imperial { inches: Inches::Fractional(precision), .. }) => Some((
                f64::from(precision.into_inner().get()).recip(),
                |line| {
                    let (feet, inches) = line.strip_suffix('"').and_then(|span| span.split_once("'-")).or_refuse("rendered span states feet and inches")?;
                    let (whole, fraction) = inches.split_once(' ').unwrap_or((inches, "0/1"));
                    let [numerator, denominator] = fraction
                        .split('/')
                        .collect_array::<2>()
                        .or_refuse("rendered fraction states a numerator and denominator")?
                        .try_map(str::parse::<f64>)
                        .or_refuse("rendered fraction parses back")?;
                    Ok(feet.parse::<f64>().or_refuse("rendered feet parse back")?.mul_add(12.0, whole.parse::<f64>().or_refuse("rendered inches parse back")? + numerator / denominator))
                },
                absolute,
            )),
            Rendering::Bearing(notation::Angular::Sexagesimal { decimal, .. }) => Some((
                f64::try_from(decimal.increment.into_inner()).or_refuse("notation states its increment")? * MINUTE,
                |line| {
                    let [meridian, angle, departure] = line.split(' ').collect_array::<3>().or_refuse("rendered bearing states a meridian, angle, and departure")?;
                    let [degrees, minutes] = angle
                        .split(|character: char| !character.is_ascii_digit())
                        .filter(|part| !part.is_empty())
                        .collect_array::<2>()
                        .or_refuse("rendered bearing states degrees and minutes")?
                        .try_map(str::parse::<f64>)
                        .or_refuse("rendered bearing angle parses back")?;
                    let reduced = minutes.mul_add(MINUTE, degrees);
                    match (meridian, departure) {
                        ("N", "E") => Ok(reduced),
                        ("S", "E") => Ok(HALF_TURN - reduced),
                        ("S", "W") => Ok(HALF_TURN + reduced),
                        ("N", "W") => Ok(FULL_TURN - reduced),
                        _ => Err(Refused::from("rendered bearing states a quadrant")),
                    }
                },
                |found, value| {
                    let turned = (found - value).rem_euclid(FULL_TURN);
                    turned.min(FULL_TURN - turned)
                },
            )),
            Rendering::Linear(notation::Linear::Decimal { .. } | notation::Linear::Imperial { inches: Inches::Decimal(_), .. }) | Rendering::Bearing(notation::Angular::Decimal { .. }) => None,
        };
        let (step, parse, distance) = notation.or_refuse("notation states its increment")?;
        let tolerance = step / 2.0 + 1.0e-9;
        rendered.lines().zip_longest(&self.values).try_for_each(|line| match line {
            EitherOrBoth::Both(line, &value) => Refused::unless(distance(parse(line)?, value) <= tolerance, "parsed text equals its value at the notation's increment"),
            EitherOrBoth::Left(_) | EitherOrBoth::Right(_) => Err(Refused::from("one line per value")),
        })?;
        Ok(digest([rendered]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn glyph_text(element: &Element) -> Option<&str> {
    match element {
        Element::Glyphs { run, .. } => Some(&run.text),
        Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn typesetter() -> Typesetter {
    must(
        Typesetter::new(typst_assets::fonts().map(|font| Blob::new(Arc::new(font))), [(GenericFamily::SansSerif, Arc::from("Libertinus Serif"))], [])
            .map_err(Refused::joining("typesetter refused the fixture fonts")),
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

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    const RUNS: [u32; 2] = [100, 10_000];
    const ITEMS: [usize; 2] = [50, 5_000];
    const VALUES: [usize; 2] = [10_000, 1_000_000];
    const VIEWPORTS: [u32; 2] = [4, 640];
    let renderings = [
        (Rendering::Decimal(notation::Decimal { increment: must(Increment::try_new(Decimal::new(1, 3))), .. }), -10_000.0, 10_000.0),
        (Rendering::Linear(notation::Linear::Imperial { inches: Inches::Fractional(must(Denominator::try_new(const { NonZero::new(16).unwrap() }))), .. }), 0.0, 1_200.0),
        (Rendering::Bearing(notation::Angular::Sexagesimal { subdivision: Subdivision::Minute, decimal: notation::Decimal { increment: must(Increment::try_new(Decimal::ONE)), .. } }), 0.0, FULL_TURN),
    ];

    Case::stateful(
        iproduct!(Writing::VARIANTS, RUNS),
        |(&writing, count)| Id::new("typeset", writing.into(), Size::new(u64::from(count), "runs")),
        |(&writing, count)| Typesetting { setter: typesetter(), texts: writing.texts(count).collect() },
        |Typesetting { setter, texts }| texts.iter().map(|text| setter.typeset(text)).collect::<Result<Vec<_>, _>>(),
        |typesetting, typeset| {
            let blocks = typeset.as_ref().map_err(Refused::joining("typesetter refused a run"))?;
            Refused::equal(blocks.len(), typesetting.texts.len(), "one block per run")?;
            iter::zip(blocks, &typesetting.texts).try_for_each(|(block, text)| {
                let (glyphs, advance) = block.runs.iter().flat_map(|run| &run.glyphs).fold((0, 0.0), |(count, advance), glyph| (count + 1, advance + glyph.advance.x));
                Refused::equal(glyphs, text.content.chars().count(), "one glyph per character")?;
                Refused::near(advance, block.extent.width(), 1.0e-3, "glyph advances span the line")
            })?;
            Ok(digest([blocks.iter().map(|block| block.runs.len()).sum::<usize>().to_le_bytes()]))
        },
    )
    .chain(Case::warm_per_call(
        iproduct!(Writing::VARIANTS, RUNS),
        |(&writing, count)| Id::new("glyph-outline", writing.into(), Size::new(u64::from(count), "runs")),
        |(&writing, count)| Outlining::new(writing, count),
        |outlining| outlining.elements.clone(),
        |setter, _, elements| setter.shape(elements, Output::Outlines(TOLERANCE)),
        |outlining, shaped| {
            let fills = shaped.as_ref().map_err(Refused::joining("shape refused the glyph runs"))?;
            Refused::equal(fills.len(), outlining.bounds.len(), "one outline per glyph run")?;
            Refused::unless(
                iter::zip(fills, &outlining.bounds)
                    .all(|(element, bounds)| matches!(element, Element::Fill { region, .. } if bounds.contains_rect(region.bounding_box()) && region.area().abs() > 0.0)),
                "each run outlines into a positive area within its line box",
            )?;
            Ok(digest([fills.len().to_le_bytes()]))
        },
    ))
    .chain(Case::stateful(
        iproduct!(Density::VARIANTS, ITEMS),
        |(&density, count)| Id::new("annotation", density.into(), Size::new(count.strict_cast::<u64>(), "items")),
        |(&density, count)| Annotating::new(density, count),
        |annotating| draw(&mut annotating.setter, &annotating.style, Placement::default(), &annotating.chains),
        |annotating, drawn| {
            fn stations(origin: Point, ends: &NEVec<Point>) -> impl Iterator<Item = [f64; 2]> + Clone { iter::once(origin.x).chain(ends.iter().map(|end| end.x)).array_windows::<2>() }
            let drawing = drawn.as_ref().map_err(Refused::joining("draw refused the dimension chains"))?;
            let epsilon = TOLERANCE.get();
            let mut masks = drawing.graphics.iter().flat_map(|graphics| &graphics.masks).map(Shape::bounding_box).collect::<Vec<_>>();
            let elements = || drawing.graphics.iter().flat_map(|graphics| &graphics.elements);
            let chains = annotating.chains.iter().filter_map(|chain| match chain {
                Annotation::Dimension(Dimension { measure: Measure::Linear { origin, ends, offset, .. }, .. }) => Some((origin, ends, offset)),
                Annotation::Note(_)
                | Annotation::Dimension(Dimension {
                    measure: Measure::Angular { .. } | Measure::Radial { .. } | Measure::ArcLength { .. } | Measure::Ordinate { .. } | Measure::Level { .. }, ..
                })
                | Annotation::FeatureControl(_)
                | Annotation::Leader(_)
                | Annotation::Mark(_)
                | Annotation::Symbol(_)
                | Annotation::Legend(_)
                | Annotation::Table(_) => None,
            });
            let widths = chains.clone().flat_map(|(&origin, ends, _)| stations(origin, ends)).map(|[left, right]| right - left);
            let labels = widths.clone().map(|width| format!("{width:.1}")).collect::<Vec<_>>();
            let dot = FRAC_PI_4 * TERMINATOR.get().powi(2) / 2.0;
            Refused::unless(elements().filter_map(glyph_text).eq(labels.iter().map(String::as_str)), "each span's label states its measure")?;
            Refused::equal(masks.len(), labels.len(), "one mask per span")?;
            Refused::equal(drawing.graphics.len(), annotating.chains.len(), "one graphic per chain")?;
            Refused::unless(
                izip!(&drawing.graphics, chains, masks.as_chunks::<SPANS>().0).all(|(graphics, (&origin, ends, &offset), bounds)| {
                    let line = origin.y + offset;
                    graphics.masks.len() == ends.len().get()
                        && iter::zip(bounds, stations(origin, ends))
                            .all(|(bounds, [left, right])| bounds.x0 >= left - epsilon && bounds.x1 <= right + epsilon && (bounds.center().y - line).abs() < epsilon)
                }),
                "each label sits within its span on its dimension line",
            )?;
            masks.sort_unstable_by(|upper, lower| upper.y0.total_cmp(&lower.y0));
            Refused::unless(
                masks
                    .iter()
                    .enumerate()
                    .all(|(index, upper)| masks[index + 1..].iter().take_while(|lower| lower.y0 < upper.y1 - epsilon).all(|lower| upper.x1.min(lower.x1) - upper.x0.max(lower.x0) <= epsilon)),
                "label masks do not overlap",
            )?;
            Refused::equal(elements().filter(|element| matches!(element, Element::Clip { keep: Side::Outside, .. })).count(), labels.len(), "dimension lines break around each label")?;
            Refused::equal(
                elements().filter(|element| matches!(element, Element::Fill { region, .. } if region.area().abs() > dot)).count(),
                2 * widths.filter(|&width| width < SPACIOUS).count(),
                "tight spans substitute dot terminators",
            )?;
            Ok(digest(labels.iter().flat_map(|label| [label.as_bytes(), &[0_u8]])))
        },
    ))
    .chain(Case::new(
        iproduct!(renderings, VALUES),
        |((rendering, ..), count)| Id::new("notation", rendering.into(), Size::new(count.strict_cast::<u64>(), "values")),
        |((rendering, lower, upper), count)| {
            let mut generator = ChaCha8Rng::seed_from_u64(0x00DE_C1A1);
            Readings { rendering, values: iter::repeat_with(|| generator.random_range(lower..upper)).take(count).collect() }
        },
        |readings| match &readings.rendering {
            Rendering::Decimal(digits) => readings.values.iter().map(|&value| notation::decimal(digits, value, Sign::Negative)).join("\n"),
            Rendering::Linear(linear) => readings.values.iter().map(|&value| notation::linear(linear, Length::new::<inch>(value), Sign::Negative)).join("\n"),
            Rendering::Bearing(angular) => readings.values.iter().map(|&value| notation::bearing(angular, Angle::new::<degree>(value))).join("\n"),
        },
        |readings, rendered| readings.checked(rendered),
    ))
    .chain(
        Case::warm_per_call(
            VIEWPORTS,
            |count| Id::new("sheet-compose", "viewports", Size::new(u64::from(count), "viewports")),
            |count| {
                let drawing_scale = const { Scale { paper: NonZero::<u32>::MIN, model: NonZero::new(50).unwrap() } };
                let centerline = PathSeg::Line(Line::new((ROOM.x0, ROOM.center().y), (ROOM.x1, ROOM.center().y)));
                let room = ROOM.path_segments(0.0).chain([centerline]).map(|side| stroke(side, PEN)).collect::<Vec<_>>();
                let layer: Arc<str> = Arc::from("model");
                let viewport = |index: u32| {
                    let offset = Vec2::new(PITCH.x.mul_add(f64::from(index % COLUMNS), MARGIN), PITCH.y.mul_add(f64::from(index % SLOTS / COLUMNS), MARGIN));
                    let note = Annotation::Note(Note { at: ROOM.center(), label: Label { content: Arc::from(format!("ROOM {index:02}")), .. }, .. });
                    (Arc::<str>::from(format!("V{index:03}")), Viewport {
                        placement: must(Placement::try_new(Affine::translate(offset))),
                        scale: drawing_scale,
                        layers: BTreeMap::from([(layer.clone(), Layer { elements: room.clone(), annotations: vec![note], .. })]),
                        ..
                    })
                };
                let style = Arc::new(style());
                let sheets = (0..count)
                    .chunks(SLOTS.strict_cast::<usize>())
                    .into_iter()
                    .zip(101_u32..)
                    .map(|(group, number)| {
                        (Arc::<str>::from(format!("A-{number}")), Sheet { size: kurbo::Size::new(841.0, 594.0), style: style.clone(), viewports: group.map(viewport).collect(), .. })
                    })
                    .collect::<IndexMap<_, _>>();
                (must(Set::new(IndexMap::from([(layer, EnumMap::from_fn(|_| Visibility::Visible))]), sheets).map_err(Refused::joining("set refused the fixture sheets"))), typesetter())
            },
            Clone::clone,
            |setter, _, set| compose(setter, set),
            |set, composed| {
                fn composed_sheet((page, sheet): (&Page, &Sheet)) -> Result<(), Refused> {
                    Refused::unless(
                        page.viewports.iter().map(|viewport| (viewport.placement, viewport.scale)).eq(sheet.viewports.values().map(|viewport| (viewport.placement, viewport.scale))),
                        "each viewport keeps its placement and scale",
                    )?;
                    let notes = sheet.viewports.values().flat_map(|viewport| viewport.layers.values()).flat_map(|layer| &layer.annotations).filter_map(|annotation| match annotation {
                        Annotation::Note(Note { label, .. }) => Some(label.content.as_ref()),
                        Annotation::Dimension(_)
                        | Annotation::FeatureControl(_)
                        | Annotation::Leader(_)
                        | Annotation::Mark(_)
                        | Annotation::Symbol(_)
                        | Annotation::Legend(_)
                        | Annotation::Table(_) => None,
                    });
                    let layers = iter::zip(&page.viewports, sheet.viewports.values()).all(|(actual, source)| actual.layers.iter().map(|layer| &layer.name).eq(source.layers.keys()));
                    let labels = page.layers.iter().flat_map(|layer| &layer.elements).filter_map(glyph_text).dedup();
                    Refused::unless(layers && labels.eq(notes), "each viewport carries its original model layer and note")
                }
                let pages = composed.as_ref().map_err(Refused::joining("compose refused the sheet"))?;
                Refused::equal(pages.len(), set.sheets.len(), "each sheet composes one page")?;
                iter::zip(pages, set.sheets.values()).try_for_each(composed_sheet)?;
                Ok(digest(pages.iter().flat_map(|page| [page.viewports.len().to_le_bytes(), page.layers.len().to_le_bytes()])))
            },
        )
        .map(Case::pooled),
    )
}
