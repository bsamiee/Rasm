use core::panic::Location;
use std::sync::Arc;

use hayro_syntax::Pdf;
use hayro_syntax::object::{Name, Object};
use itertools::Itertools as _;
use jiff::civil::datetime;
use jiff::tz::TimeZone;
use rasm_typst::figures::{Axis, Plot, Scale, fit};
use rasm_typst::layout::{embed, with_context};
use rayon::iter::{ParallelIterator as _, walk_tree_prefix};
use typst::foundations::{Content, Context, NativeElement as _, Packed, Value};
use typst::introspection::EmptyIntrospector;
use typst::layout::{Abs, Axes, FrameItem, Point, Region, Side, Size};
use typst::model::{FigureCaption, FigureElem};
use typst::syntax::Span;
use typst::text::TextElem;
use typst::visualize::{Color, Curve, CurveItem, FixedStroke, Geometry, Shape};
use typst_html::{HtmlDocument, HtmlOptions};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use zink_d3::{scale, shape};

use crate::errors::Failure;
use crate::fixture::project;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Sounding {
    station: u64,
    depth: Option<i64>,
    bed: [i64; 2],
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn survey_retains_the_modeled_bed_through_a_sonar_outage_and_picks_the_original_station() -> Result<(), Failure> {
    let chart = project("")?;
    let start = 1_u64 << f64::MANTISSA_DIGITS;
    let survey = [
        Sounding { station: start - 1, depth: Some(2), bed: [1, 3] },
        Sounding { station: start, depth: Some(4), bed: [3, 5] },
        Sounding { station: start + 1, depth: None, bed: [4, 6] },
        Sounding { station: start + 2, depth: Some(5), bed: [4, 6] },
        Sounding { station: start + 3, depth: Some(6), bed: [5, 7] },
        Sounding { station: start + 7, depth: Some(8), bed: [6, 9] },
    ];
    let plot = Plot::new([start, start + 4], [8_i64, 0], Size::new(Abs::pt(192.0), Abs::pt(96.0))).ok_or(Location::caller())?;
    let reading = |row: &&Sounding| [row.depth.map(|depth| (row.station, depth))];
    let depth = plot.series(reading, &survey);
    let bed = plot.series(|row| row.bed.map(|value| Some((row.station, value))), &survey);
    let Axis { ruler, grid, labels, .. } = with_context(&chart, &EmptyIntrospector, &Context::none(), |layout| {
        plot.axis(
            &plot.x,
            Side::Top,
            Abs::pt(3.0),
            Abs::pt(2.0),
            |&[first, last], _| first..=last,
            |station| layout.frame(&TextElem::packed(station.to_string()), Region::new(plot.size, Axes::splat(false))),
        )
    })?
    .output;
    let stroke = |curve, color, width| Geometry::Curve(curve).stroked(FixedStroke::from_pair(color, Abs::pt(width)));
    let shape = |shape| (Point::zero(), FrameItem::Shape(shape, Span::detached()));
    let marks = [
        shape(stroke(grid, Color::GRAY, 0.5)),
        shape(Geometry::Curve(bed.band(shape::Curve::Linear).curve).filled(Color::SILVER)),
        shape(stroke(depth.line(shape::Curve::Linear).curve, Color::BLUE, 1.5)),
    ];
    let (chart_frame, origin) = plot.draw(marks, core::iter::once(shape(stroke(ruler, Color::BLACK, 0.8))).chain(labels));
    let pointer = origin + Point::new(Abs::pt(145.0), Abs::pt(70.0));
    let (sample, anchor) = depth.nearest(pointer - origin).ok_or(Location::caller())?;
    assert_eq!((sample.station, plot.invert(anchor)), (start + 3, Some((start + 3, 6))));
    let measured = plot.series(reading, &survey[3..=4]);
    let step = measured.line(shape::Curve::StepAfter);
    let held = Point::new(Abs::pt(120.0), Abs::pt(60.0));
    let hit = step.nearest_edge(held).ok_or(Location::caller())?;
    assert_eq!((hit.command, hit.parameter, hit.sources.map(|(row, _)| row.station)), (1, 0.5, [start + 2, start + 3]));
    let trace = [shape(stroke(step.curve, Color::BLUE, 1.5))];
    assert_eq!(plot.pick(&trace, held), Some(0));
    assert_eq!(plot.pick(&trace, Point::new(held.x, Abs::pt(66.0))), None);
    let zoom = Plot::new([start + 4, start + 6], plot.y, plot.size).ok_or(Location::caller())?;
    let crossing = zoom.series(reading, &survey);
    let cursor = Point::new(Abs::pt(96.0), Abs::pt(84.0));
    let intersection = crossing.line(shape::Curve::Linear).nearest_edge(cursor).ok_or(Location::caller())?;
    assert_eq!(crossing.nearest(cursor).map(|(row, _)| row.station), None);
    assert_eq!((intersection.sources.map(|(row, _)| row.station), zoom.invert(intersection.position)), ([start + 3, start + 7], Some((start + 5, 7))));
    let document = chart.compose::<PagedDocument>(embed(chart_frame, "The sonar missed one station along the modeled bed."))?;
    let page = document.output.pages().first().ok_or(Location::caller())?;
    let groups = walk_tree_prefix(&page.frame, |frame| {
        frame.items().filter_map(|(_, item)| match item {
            FrameItem::Group(group) => Some(&group.frame),
            _ => None,
        })
    });
    let clip = Some(Curve::rect(plot.size));
    let paths = groups
        .find_map_any(|frame| {
            frame.items().find_map(|(_, item)| match item {
                FrameItem::Group(group) if group.clip == clip => Some(&group.frame),
                _ => None,
            })
        })
        .ok_or(Location::caller())?;
    let contours = paths
        .items()
        .filter_map(|(_, item)| match item {
            FrameItem::Shape(Shape { geometry: Geometry::Curve(curve), .. }, _) => Some((
                curve.0.iter().filter(|command| matches!(command, CurveItem::Move(_))).count(),
                curve.0.iter().filter(|command| matches!(command, CurveItem::Line(_))).count(),
                curve.0.last() == Some(&CurveItem::Close),
            )),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(contours, [(5, 5, false), (1, 11, true), (2, 3, false)]);
    Ok(())
}

#[test]
fn survey_publishes_exact_station_numbers_and_the_surviving_bound_of_an_interrupted_band() -> Result<(), Failure> {
    let start = u64::MAX - 3;
    let stations = [(start, [Some(3), Some(5)]), (start + 1, [Some(4), Some(6)]), (start + 2, [None, Some(7)]), (start + 3, [None, None])];
    let report = project("")?;
    let horizontal: [u64; 2] = stations.iter().map(|&(station, _)| station).minmax().into_option().ok_or(Location::caller())?.into();
    let plot = Plot::new(horizontal, [8_i64, 0], Size::new(Abs::pt(180.0), Abs::pt(96.0))).ok_or(Location::caller())?;
    let bed = plot.series(|&(station, limits)| limits.map(|bound| bound.map(|depth| (station, depth))), stations);
    let (selected, _) = bed.nearest(Point::new(Abs::pt(120.0), Abs::pt(84.0))).ok_or(Location::caller())?;
    assert_eq!(*selected, stations[2]);
    let headings = ["Shallow (m)", "Deep (m)"];
    let table = bed.table(
        |(station, limits)| {
            let values = limits.map(|bound| bound.map_or_else(|| TextElem::packed("Unknown"), |depth| Value::Int(depth).display()));
            (TextElem::packed(station.to_string()), values)
        },
        TextElem::packed("Station"),
        headings.map(TextElem::packed),
    );
    let (x, y) = with_context(&report, &EmptyIntrospector, &Context::none(), |layout| {
        let region = Region::new(plot.size, Axes::splat(false));
        let length = Abs::pt(3.0);
        let gap = Abs::pt(2.0);
        Ok((
            plot.axis(&plot.x, Side::Bottom, length, gap, Scale::ticks, |station| layout.frame(&TextElem::packed(station.to_string()), region))?,
            plot.axis(&plot.y, Side::Left, length, gap, Scale::ticks, |depth| layout.frame(&TextElem::packed(format!("{depth} m")), region))?,
        ))
    })?
    .output;
    let shape = |shape| (Point::zero(), FrameItem::Shape(shape, Span::detached()));
    let stroke = |curve, color| shape(Geometry::Curve(curve).stroked(FixedStroke::from_pair(color, Abs::pt(0.5))));
    let band = Geometry::Curve(bed.band(shape::Curve::Linear).curve).filled(Color::SILVER);
    let marks = [stroke(x.grid, Color::GRAY), stroke(y.grid, Color::GRAY), shape(band)];
    let rulers = [stroke(x.ruler, Color::BLACK), stroke(y.ruler, Color::BLACK)];
    let (frame, _) = plot.draw(marks, rulers.into_iter().chain(x.labels).chain(y.labels));
    let caption = FigureCaption::new(TextElem::packed("Bed elevation limits"));
    let body =
        Content::sequence([embed(frame, "Only the first two stations have a complete interval."), FigureElem::new(table.pack()).with_caption(Some(Packed::new(caption))).with_numbering(None).pack()]);
    let bytes = report.compose::<HtmlDocument>(body.clone())?.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(&bytes);
    assert!(html.contains("<svg") && html.contains("Only the first two stations have a complete interval."));
    assert!(html.contains("<th>Station</th><th>Shallow (m)</th><th>Deep (m)</th>"));
    assert!(html.contains(&format!("<td>{}</td><td>Unknown</td><td>7</td>", selected.0)));
    let pdf = Pdf::new(Arc::new(report.compose::<PagedDocument>(body)?.pdf(&PdfOptions::default())?))?;
    let headers = pdf.objects().into_iter().filter_map(Object::into_dict).filter(|dict| dict.get::<Name<'_>>(b"S").as_deref() == Some(b"TH")).count();
    assert_eq!(headers, stations.len() + headings.len() + 1);
    Ok(())
}

#[test]
fn vacuum_readings_use_calendar_months_in_reverse_and_skip_the_failed_gauge() -> Result<(), Failure> {
    let [jan, feb, mar, apr] = [1, 2, 3, 4].try_map(|month| TimeZone::UTC.to_timestamp(datetime(2024, month, 1, 0, 0, 0, 0)))?;
    let vacuum = fit(scale::log(), [-1.0, -1000.0, f64::NAN, -100.0, 0.0]).ok_or(Location::caller())?;
    let plot = Plot::new([apr, jan], vacuum, Size::new(Abs::pt(91.0), Abs::pt(90.0))).ok_or(Location::caller())?;
    assert_eq!(plot.x.ticks(3), [apr, mar, feb, jan]);
    assert_eq!(plot.y.ticks(3), [-1000.0, -100.0, -10.0, -1.0]);
    assert_eq!(plot.project((feb, 0.0)), None);
    let reading = plot.project((feb, -100.0)).ok_or(Location::caller())?;
    assert_eq!((reading.x.to_pt().round(), reading.y.to_pt().round()), (60.0, 60.0));
    assert_eq!(plot.invert(Point::zero()), Some((apr, -1.0)));
    Ok(())
}
