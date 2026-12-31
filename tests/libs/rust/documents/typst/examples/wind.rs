use core::error::Error;
use core::f64::consts::{PI, TAU};
use std::env;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use itertools::Itertools as _;
use jiff::ZonedDateTime;
use rasm_typst::export::publication::Publication;
use rasm_typst::export::{Output, Plan, timestamp};
use rasm_typst::figures::Plot;
use rasm_typst::figures::path::Path;
use rasm_typst::files::{Files, project_id};
use rasm_typst::{Project, layout};
use typst::diag::SourceResult;
use typst::foundations::{Context, Smart};
use typst::introspection::EmptyIntrospector;
use typst::layout::{Abs, Axes, Frame, FrameItem, Margin, PageElem, Point, Region, Size};
use typst::model::DocumentElem;
use typst::syntax::{Span, VirtualPath};
use typst::text::{FontFamily, FontList, TextElem, TextSize};
use typst::visualize::{Color, FixedStroke, Geometry, Shape};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use typst_svg::SvgOptions;
use zink_d3::shape::{self, Symbol};

// --- [VALUES] --------------------------------------------------------------------------

const BEARINGS: [&str; 8] = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];

const BANDS: [(&str, u32, [f64; BEARINGS.len()]); 3] = [
    ("Below 10 kn", 0x9ACE_C3FF, [4.0, 7.0, 11.0, 4.0, 7.0, 18.0, 9.0, 3.0]),
    ("10 to 19 kn", 0x187C_80FF, [1.0, 2.0, 4.0, 1.0, 2.0, 10.0, 5.0, 2.0]),
    ("20 kn or more", 0xE66C_37FF, [0.0, 1.0, 2.0, 0.0, 1.0, 4.0, 2.0, 0.0]),
];

const REFERENCE: [f64; BEARINGS.len()] = [7.0, 8.0, 12.0, 10.0, 13.0, 19.0, 21.0, 10.0];

const INK: u32 = 0x1B32_46FF;
const TITLE: &str = "Wind at the breakwater";

// --- [OPERATIONS] ----------------------------------------------------------------------

fn point(x: f64, y: f64) -> Point { Point::new(Abs::pt(x), Abs::pt(y)) }

fn mark(shape: Shape) -> FrameItem { FrameItem::Shape(shape, Span::detached()) }

fn label(layout: &mut layout::Layout<'_, '_>, text: impl ToString, size: f64, family: &str) -> SourceResult<Frame> {
    let content = TextElem::packed(text.to_string())
        .styled(TextElem::font.set(FontList(vec![FontFamily::new(family)])))
        .styled(TextElem::size.set(TextSize(Abs::pt(size).into())))
        .styled(TextElem::fill.set(Color::from_u32(INK).into()));
    layout.frame(&content, Region::new(Size::splat(Abs::inf()), Axes::splat(false)))
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> Result<(), Box<dyn Error>> {
    let directory = env::args_os().nth(1).ok_or("expected an output directory")?;
    let stem = VirtualPath::new("wind")?;
    let project = Project::new(project_id(stem.clone()), Files::default(), ZonedDateTime::now());
    let layers = shape::stack(&BANDS.each_ref().map(|(_, _, counts)| counts.as_slice()));
    let totals = layers.last().ok_or("no readings")?;
    let (peak, &[_, count]) = totals.iter().enumerate().max_by(|a, b| a.1[1].total_cmp(&b.1[1])).ok_or("no bearings")?;
    let radius = |frequency: f64| frequency * 4.5;
    let extent = 40.0;
    let domain = [-extent, extent];
    let plot = Plot::new(domain, domain, Size::splat(Abs::pt(radius(extent) * 2.0))).ok_or("empty wind rose")?;
    let center = plot.project((0.0, 0.0)).ok_or("missing origin")?;
    let offset = -PI / f64::from(u32::try_from(BEARINGS.len())?);
    let slices = shape::pie().sort(shape::pie::Sort::Input).start_angle(offset).end_angle(TAU + offset).pad_angle(0.025).layout([1.0; BEARINGS.len()]);
    let rings = [10.0, 20.0, 30.0].map(|frequency| {
        let ring = Path::draw(|path| Symbol::Circle.draw(PI * radius(frequency).powi(2), path));
        (center, mark(Geometry::Curve(ring).stroked(FixedStroke::from_pair(Color::from_u32(0xC4C8_BFFF), Abs::pt(0.65)))))
    });
    let sectors = BANDS.iter().zip(&layers).flat_map(|((_, color, _), layer)| {
        slices.iter().zip(layer).filter_map(move |(slice, &[low, high])| {
            let arc = shape::arc().inner_radius(radius(low)).outer_radius(radius(high)).pad_radius(Some(radius(extent))).corner_radius(1.6);
            (high > low).then(|| (center, mark(Geometry::Curve(Path::draw(|path| arc.draw(slice, path))).filled(Color::from_u32(*color)))))
        })
    });
    let reference = slices.iter().zip(REFERENCE).map(|(slice, value)| (slice.start_angle.midpoint(slice.end_angle), radius(value)));
    let contour = Path::draw(|path| shape::line::radial().curve(shape::Curve::CatmullRomClosed { alpha: 0.5 }).draw(reference, path));
    let line = (center, mark(Geometry::Curve(contour).stroked(FixedStroke::from_pair(Color::from_u32(INK), Abs::pt(1.3)))));
    let marks = rings.into_iter().chain(sectors).chain([line]);
    let directions = shape::arc().inner_radius(radius(36.0)).outer_radius(radius(36.0));
    let description = BEARINGS
        .into_iter()
        .zip(totals)
        .zip(REFERENCE)
        .format_with(". ", |((bearing, [_, frequency]), reference), write| write(&format_args!("{bearing} {frequency}% this month, {reference}% last month")))
        .to_string();
    let sheet = layout::with_context(&project, &EmptyIntrospector, &Context::none(), |layout| {
        let mono = "DejaVu Sans Mono";
        let serif = "Libertinus Serif";
        let labels = slices
            .iter()
            .zip(BEARINGS)
            .map(|(slice, bearing)| {
                let (x, y) = directions.centroid(slice);
                let label = label(layout, bearing, 10.0, mono)?;
                let position = center + point(x, y) - (label.size() / 2.0).to_point();
                Ok((position, FrameItem::Group(typst::layout::GroupItem::new(label))))
            })
            .collect::<SourceResult<Vec<_>>>()?;
        let (rose, _) = plot.draw(marks, labels);
        let mut sheet = Frame::hard(Size::new(Abs::pt(610.0), rose.height() + Abs::pt(115.0)));
        sheet.fill(Color::from_u32(0xFBF8_EFFF));
        sheet.push_frame(point(28.0, 26.0), label(layout, "HARBOUR OBSERVATIONS   /   MAY", 9.5, mono)?);
        sheet.push_frame(point(26.0, 49.0), label(layout, TITLE, 36.0, serif)?);
        sheet.push_frame(point(16.0, 95.0), rose);
        sheet.push_frame(point(400.0, 135.0), label(layout, format_args!("{count}%  {}", BEARINGS[peak]), 32.0, serif)?);
        sheet.push_frame(point(402.0, 176.0), label(layout, "Most frequent bearing", 11.5, serif)?);
        BANDS.into_iter().zip([230.0, 254.0, 278.0]).try_for_each(|((text, color, _), y)| -> SourceResult<()> {
            let key = Path::draw(|path| Symbol::Hexagon.draw(98.0, path));
            sheet.push(point(408.0, y + 4.0), mark(Geometry::Curve(key).filled(Color::from_u32(color))));
            sheet.push_frame(point(424.0, y), label(layout, text, 11.0, serif)?);
            Ok(())
        })?;
        sheet.push(point(401.0, 306.0), mark(Geometry::Line(point(14.0, 0.0)).stroked(FixedStroke::from_pair(Color::from_u32(INK), Abs::pt(1.3)))));
        sheet.push_frame(point(424.0, 302.0), label(layout, "April frequency", 11.0, serif)?);
        sheet.push_frame(point(401.0, 363.0), label(layout, "RINGS EVERY 10%", 9.0, mono)?);
        Ok(sheet)
    })?
    .output;
    let body = layout::embed(sheet, description)
        .styled(PageElem::width.set(Smart::Auto))
        .styled(PageElem::height.set(Smart::Auto))
        .styled(PageElem::margin.set(Smart::Custom(Margin::splat(Some(Smart::Custom(Abs::zero().into()))))))
        .styled(DocumentElem::title.set(Some(TextElem::packed(TITLE))));
    let document = project.compose::<PagedDocument>(body)?;
    let pdf = PdfOptions { timestamp: timestamp(&project.now), ..PdfOptions::default() };
    let svg = SvgOptions::default();
    let plan =
        Plan::new([Output::Pdf { path: stem.with_extension("pdf"), document: (&document).into(), options: &pdf }, Output::Svg { stem, document: &document.output, ranges: None, options: &svg }])
            .ok()
            .map_err(|errors| errors.iter().format("\n").to_string())?;
    fs_err::create_dir_all(&directory)?;
    let output = Dir::open_ambient_dir(directory, ambient_authority())?;
    Publication::new(output).publish(&plan).errors.into_iter().next().map_or(Ok(()), |error| Err(error.into()))
}
