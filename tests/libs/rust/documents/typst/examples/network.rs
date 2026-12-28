use core::error::Error;
use core::fmt::Display;
use std::collections::BTreeMap;
use std::env;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use itertools::Itertools as _;
use jiff::ZonedDateTime;
use jiff::civil::{Time, time};
use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, Renderer};
use merman_layout_shoal::{Direction, Options, ShapeContourHint};
use rasm_typst::diagrams::flows::Flows;
use rasm_typst::export::publication::Publication;
use rasm_typst::export::{Output, Plan, timestamp};
use rasm_typst::figures::network::{Edge, Marker, Network, Panel};
use rasm_typst::files::{Files, project_id};
use rasm_typst::{Project, diagrams, layout};
use typst::diag::SourceResult;
use typst::foundations::{Content, Context, NativeElement as _, Smart, dict};
use typst::introspection::EmptyIntrospector;
use typst::layout::{Abs, Axes, Em, FixedAlignment, Frame, FrameItem, Margin, PageElem, Point, Region, Size};
use typst::model::DocumentElem;
use typst::syntax::{Span, VirtualPath};
use typst::text::{FontFamily, FontList, FontStyle, FontWeight, TextElem, TextSize};
use typst::visualize::{Color, Curve, CurveItem, FixedStroke, Geometry, ImageElem};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use typst_svg::SvgOptions;

// --- [SAILINGS] ------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Eq, Hash, Ord, PartialEq, PartialOrd, derive_more::Display)]
#[display("{pier}, {}", at.strftime("%H:%M"))]
struct Call {
    at: Time,
    pier: &'static str,
}

#[derive(Clone, Copy)]
struct Booking {
    route: [Call; 4],
    passengers: u16,
}

const BOOKINGS: [Booking; 4] = {
    let early = Call { pier: "Stone Quay", at: time(19, 35, 0, 0) };
    let market = Call { pier: "Fish Market", at: time(19, 48, 0, 0) };
    let mill = Call { pier: "Old Mill", at: time(19, 55, 0, 0) };
    let lantern = Call { pier: "Lantern", at: time(20, 15, 0, 0) };
    let late = Call { at: time(20, 39, 0, 0), ..early };
    let south = Call { pier: "South Bar", at: time(20, 46, 0, 0) };
    let tern = Call { pier: "Tern", at: time(21, 2, 0, 0) };
    let salt = Call { pier: "Salt Isle", at: time(21, 14, 0, 0) };
    let orra = Call { pier: "Orra", at: time(21, 26, 0, 0) };
    [
        Booking { route: [early, lantern, late, tern], passengers: 48 },
        Booking { route: [market, lantern, south, salt], passengers: 36 },
        Booking { route: [market, lantern, south, orra], passengers: 22 },
        Booking { route: [mill, lantern, south, orra], passengers: 38 },
    ]
};

// --- [TYPE AND INK] --------------------------------------------------------------------

const SERIF: &str = "Libertinus Serif";
const MONO: &str = "DejaVu Sans Mono";
const TITLE: &str = "Night crossings";
const GOLD: u32 = 0xFAC5_75FF;

fn lettering(value: impl Display, family: &str, size: f64, color: Color) -> Content {
    TextElem::packed(value.to_string())
        .styled(TextElem::font.set(FontList(vec![FontFamily::new(family)])))
        .styled(TextElem::size.set(TextSize(Abs::pt(size).into())))
        .styled(TextElem::fill.set(color.into()))
}

fn label(layout: &mut layout::Layout<'_, '_>, content: &Content) -> SourceResult<Frame> { layout.frame(content, Region::new(Size::splat(Abs::inf()), Axes::splat(false))) }

fn point(x: f64, y: f64) -> Point { Point::new(Abs::pt(x), Abs::pt(y)) }

fn moon(width: Abs, paper: &Color, sky: &Color) -> Frame {
    let mut frame = Frame::hard(Size::new(width, Abs::pt(70.0)));
    let middle = width / 2.0;
    let shape = |geometry: Geometry, color| FrameItem::Shape(geometry.filled(color), Span::detached());
    frame.push(Point::new(middle - Abs::pt(26.0), Abs::zero()), shape(Geometry::Curve(Curve::ellipse(Size::splat(Abs::pt(52.0)))), paper.clone()));
    frame.push_multiple((0..8).flat_map(|row| {
        let half = width * ((8.0 - f64::from(row)) / 16.0);
        let y = Abs::pt(38.0 + 4.0 * f64::from(row));
        let crest = Geometry::Rect(Size::new(half * 2.0, Abs::pt(1.2)));
        [(Point::new(Abs::zero(), y), shape(Geometry::Rect(Size::new(width, Abs::pt(4.0))), sky.clone())), (Point::new(middle - half, y), shape(crest, paper.clone()))]
    }));
    frame
}

// --- [ROUTES] --------------------------------------------------------------------------

fn crossings(project: &Project, calls: &BTreeMap<Call, (ShapeContourHint, Color)>, bookings: &Flows<Call, u16>, sky: &Color, paper: &Color) -> Result<Frame, Box<dyn Error>> {
    let (panels, links) = layout::with_context(project, &EmptyIntrospector, &Context::none(), |layout| {
        let panels = calls
            .iter()
            .map(|(&call, (contour, paint))| {
                let name = lettering(call.pier, SERIF, 14.0, sky.clone()).styled(TextElem::weight.set(FontWeight::BOLD));
                let clock = lettering(call.at.strftime("%H:%M"), MONO, 9.0, sky.clone());
                let title = label(layout, &name)?;
                let time = label(layout, &clock)?;
                let mut body = Frame::soft(Size::new(title.width().max(time.width()) + Abs::pt(15.0), title.height() + time.height() + Abs::pt(21.0)));
                body.push_frame(Point::new((body.width() - title.width()) / 2.0, Abs::pt(7.0)), title);
                body.push_frame(Point::new((body.width() - time.width()) / 2.0, body.height() - time.height() - Abs::pt(7.0)), time);
                Ok((call, *contour, Panel { body: Some(body), fill: Some(paint.clone().into()), ..Panel::default() }))
            })
            .collect::<SourceResult<Vec<_>>>()?;
        let arrow =
            Geometry::Curve(Curve(vec![CurveItem::Move(Point::zero()), CurveItem::Line(point(-8.0, -4.0)), CurveItem::Line(point(-6.0, 0.0)), CurveItem::Line(point(-8.0, 4.0)), CurveItem::Close]));
        let links = bookings
            .transfers()
            .map(|(leg @ [from, to], passengers)| {
                let paint = &calls[to].1;
                let mut body = label(layout, &lettering(format_args!("{} min", to.at.duration_since(from.at).as_mins()), MONO, 9.5, paper.clone()))?;
                body.resize(body.size() + Size::new(Abs::pt(10.0), Abs::pt(7.0)), Axes::splat(FixedAlignment::Center));
                let sign = Geometry::Rect(body.size()).filled_and_stroked(sky.clone(), FixedStroke::from_pair(paint.clone(), Abs::pt(0.5)));
                body.prepend(Point::zero(), FrameItem::Shape(sign, Span::detached()));
                Ok((leg, Edge {
                    labels: [None, Some(body), None],
                    stroke: Some(FixedStroke::from_pair(paint.clone(), Abs::pt(f64::from(passengers).sqrt() / 3.0))),
                    markers: [None, Some(Marker::new(arrow.clone().filled(paint.clone()), Abs::pt(5.0)))],
                    ..Edge::default()
                }))
            })
            .collect::<SourceResult<Vec<_>>>()?;
        Ok((panels, links))
    })?
    .output;
    let mut network = Network::new(panels)?;
    links.into_iter().try_for_each(|(leg, edge)| network.edge(leg, leg, edge).map(|_| ()))?;
    let mut options = Options::default();
    options.spacing.rank = 78.0;
    options.spacing.node = 30.0;
    Ok(network.draw(|graph| graph.direction = Direction::Right, &options)?.frame)
}

// --- [PLATE] ---------------------------------------------------------------------------

fn plate(layout: &mut layout::Layout<'_, '_>, routes: Frame, image: ImageElem, passengers: u32, sky: &Color, paper: &Color) -> SourceResult<Frame> {
    let margin = Abs::pt(36.0);
    let width = routes.width().max(Abs::pt(530.0));
    let map_top = Abs::pt(160.0);
    let divide = map_top + routes.height() + margin;
    let flow = label(layout, &image.with_width(Smart::Custom(width.into())).pack())?;
    let mut page = Frame::hard(Size::new(width + margin * 2.0, divide + Abs::pt(92.0) + flow.height() + margin));
    page.fill(paper.clone());
    page.push(Point::zero(), FrameItem::Shape(Geometry::Rect(Size::new(page.width(), divide)).filled(sky.clone()), Span::detached()));
    let mut text = |y, content| -> SourceResult<()> {
        page.push_frame(Point::new(margin, Abs::pt(y)), label(layout, &content)?);
        Ok(())
    };
    let gold = Color::from_u32(GOLD);
    let section = |title, color| lettering(title, MONO, 8.5, color).styled(TextElem::tracking.set(Em::new(0.24).into()));
    text(30.0, section("ARCHIPELAGO  /  FERRY SERVICE", gold.clone()))?;
    text(52.0, lettering(TITLE, SERIF, 50.0, paper.clone()).styled(TextElem::style.set(FontStyle::Italic)))?;
    text(113.0, lettering("The boat for Tern calls twice at Stone Quay. Arrows show minutes underway.", SERIF, 12.0, paper.clone()))?;
    text(divide.to_pt() + 26.0, section("OUTBOUND  /  BOOKINGS", sky.clone()))?;
    text(divide.to_pt() + 48.0, lettering(format_args!("Island connections for {passengers} passengers"), SERIF, 26.0, sky.clone()))?;
    let emblem = moon(Abs::pt(118.0), &gold, sky);
    page.push_frame(Point::new(margin + width - emblem.width(), Abs::pt(31.0)), emblem);
    page.push_frame(Point::new((page.width() - routes.width()) / 2.0, map_top), routes);
    page.push_frame(Point::new(margin, divide + Abs::pt(92.0)), flow);
    Ok(page)
}

// --- [PUBLICATION] ---------------------------------------------------------------------

fn main() -> Result<(), Box<dyn Error>> {
    let directory = env::args_os().nth(1).ok_or("expected an output directory")?;
    let stem = VirtualPath::new("night-crossings")?;
    let project = Project::new(project_id(stem.clone()), Files::default(), ZonedDateTime::now());
    let bookings = Flows::new(BOOKINGS.iter().flat_map(|booking| booking.route.array_windows().map(move |&pair| (pair, booking.passengers))).sorted_by_key(|&(leg, _)| leg))?;
    let calls = BOOKINGS
        .iter()
        .flat_map(|booking| booking.route.into_iter().enumerate())
        .unique_by(|&(_, stop)| stop)
        .map(|(stage, stop)| {
            let (outline, color) = match stage {
                0 => (ShapeContourHint::Rounded { rx: 4.0, ry: 4.0 }, 0x9EDA_E6FF),
                1 => (ShapeContourHint::Hexagon { shoulder: 12.0 }, GOLD),
                2 => (ShapeContourHint::Ellipse, 0xB5E3_BCFF),
                _ => (ShapeContourHint::Stadium, 0xFF9E_80FF),
            };
            (stop, (outline, Color::from_u32(color)))
        })
        .collect::<BTreeMap<_, _>>();
    let sky = Color::from_u32(0x1128_3CFF);
    let paper = Color::from_u32(0xFFF9_EBFF);
    let routes = crossings(&project, &calls, &bookings, &sky, &paper)?;
    let description = bookings.transfers().format_with(". ", |([from, to], count), write| write(&format_args!("{from} to {to}, {count} passengers"))).to_string();
    let source = bookings.source(|call| (call.pier.into(), Some(calls[call].1.clone())), dict! {
        "description" => description.as_str(),
        "config" => dict! {
            "themeVariables" => dict! { "fontFamily" => SERIF, "mainBkg" => paper.to_hex() },
            "sankey" => dict! { "height" => 230, "labelStyle" => "outlined" },
        },
    })?;
    let renderer = Renderer::new();
    let control = OperationControl::new();
    let request = diagrams::svg_request(&project.fonts, [SERIF], renderer.default_svg_request(), NativeFontLimits::default(), &control)?;
    let diagram = diagrams::Compiler::new(renderer, request).render(&source, &control)?;
    let vectors = [(VirtualPath::new("passengers.svg")?, diagram.image.source.derived.data.clone())].into_iter().collect();
    let passengers = BOOKINGS.iter().map(|booking| u32::from(booking.passengers)).sum();
    let page = layout::with_context(&project, &EmptyIntrospector, &Context::none(), |layout| plate(layout, routes, diagram.image, passengers, &sky, &paper))?.output;
    let body = layout::embed(page, description)
        .styled(PageElem::width.set(Smart::Auto))
        .styled(PageElem::height.set(Smart::Auto))
        .styled(PageElem::margin.set(Smart::Custom(Margin::splat(Some(Smart::Custom(Abs::zero().into()))))))
        .styled(DocumentElem::title.set(Some(TextElem::packed(TITLE))));
    let document = project.compose::<PagedDocument>(body)?;
    let pdf = PdfOptions { timestamp: timestamp(&project.now), ..PdfOptions::default() };
    let svg = SvgOptions::default();
    let plan = Plan::new([
        Output::Pdf { path: stem.with_extension("pdf"), document: (&document).into(), options: &pdf },
        Output::Svg { stem, document: &document.output, ranges: None, options: &svg },
        Output::Files(&vectors),
    ])
    .ok()
    .map_err(|errors| errors.iter().format("\n").to_string())?;
    fs_err::create_dir_all(&directory)?;
    let output = Dir::open_ambient_dir(directory, ambient_authority())?;
    Publication::new(output).publish(&plan).errors.into_iter().next().map_or(Ok(()), |error| Err(error.into()))
}
