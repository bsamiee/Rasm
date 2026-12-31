use core::num::NonZero;
use core::panic::Location;

use rasm_typst::layout::partition::{Columns, Group};
use rasm_typst::layout::with_context;
use typst::diag::SourceResult;
use typst::foundations::Context;
use typst::introspection::EmptyIntrospector;
use typst::layout::{Abs, Axes, Dir, Fragment, Frame, FrameItem, Point, Region, Regions, Rel, Size};
use typst::model::Destination;
use typst::syntax::Span;
use typst::text::TextElem;
use typst::visualize::{Color, Curve, Geometry};

use crate::errors::Failure;
use crate::fixture::project;

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn notice_keeps_a_quote_with_its_attribution_before_a_foldout() -> Result<(), Failure> {
    let issue = project("")?;
    let columns = Columns { count: const { NonZero::new(2).unwrap() }, minimum: Rel::zero(), gutter: Abs::pt(12.0), gap: Abs::pt(2.0), direction: Dir::RTL, height: Some(Rel::one()) };
    let size = Size::new(Abs::pt(240.0), Abs::pt(80.0));
    let regions = Regions { size: Size::new(size.x, Abs::pt(42.0)), ..Regions::repeat(size, Axes::splat(false)) };
    let entries = ["The estuary", "Tidal flats", "Low water", "Field notes", "Survey office", "High water", "Access", "East bank"];
    let column_width = (size.x + columns.gutter) / f64::from(columns.count.get()) - columns.gutter;
    let measured = with_context::<Vec<Group>>(&issue, &EmptyIntrospector, &Context::none(), |layout| {
        let mut record = |entry: &'static str, width| -> SourceResult<Frame> {
            let extent = Size::new(width, Abs::pt(20.0));
            let mut frame = Frame::soft(extent);
            frame.push_frame(Point::splat(Abs::pt(4.0)), layout.frame(&TextElem::packed(entry), Region::new(extent, Axes::splat(false)))?);
            Ok(frame)
        };
        let notes = entries.try_map(|entry| record(entry, column_width).map(Group::Column))?;
        let map = Group::Band(Fragment::frame(record("Map", size.x)?));
        let legend = Group::Column(record("Legend", column_width)?);
        Ok(notes.into_iter().chain([map, legend]).collect())
    })?;
    let plan = columns.allocate(regions, &measured.output, |cut| match cut.groups.start {
        4 => 5.0,
        _ => 0.0,
    });
    let starts = plan.allocations.iter().map(|entry| (entry.page, entry.column, entry.groups.clone(), entry.bounds.min)).collect::<Vec<_>>();
    let point = |x, y| Point::new(Abs::pt(x), Abs::pt(y));
    assert_eq!(starts, [
        (0, Some(0), 0..2, point(126.0, 0.0)),
        (0, Some(1), 2..3, point(0.0, 0.0)),
        (1, Some(0), 3..6, point(126.0, 0.0)),
        (1, Some(1), 6..8, point(0.0, 0.0)),
        (2, None, 8..9, point(0.0, 0.0)),
        (2, Some(0), 9..10, point(126.0, 22.0)),
    ]);
    assert_eq!(plan.fragment.iter().map(Frame::height).collect::<Vec<_>>(), [42.0, 64.0, 42.0].map(Abs::pt));
    Ok(())
}

#[test]
fn painted_extents_shift_the_baseline_and_links_and_stop_at_a_crop() -> Result<(), Failure> {
    let nominal = Size::splat(Abs::pt(10.0));
    let bleed = Size::new(nominal.x, Abs::pt(40.0));
    let corner = Point::new(Abs::pt(-5.0), -nominal.y);
    let mut record = Frame::soft(nominal);
    record.set_baseline(Abs::pt(6.0));
    record.push(corner, FrameItem::Shape(Geometry::Rect(bleed).filled(Color::BLACK), Span::detached()));
    let mut cropped = record.clone();
    cropped.clip(Curve::rect(nominal));
    let target = Destination::Location(typst::introspection::Location::new(42));
    record.push(corner, FrameItem::Link(target.clone(), bleed));
    let items = [Group::Column(record.clone()), Group::Band(Fragment::frame(record)), Group::Column(cropped)];
    let regions = Regions::repeat(Size::new(Abs::pt(100.0), Abs::pt(94.0)), Axes::splat(false));
    let plan = Columns { gap: Abs::pt(2.0), ..Columns::default() }.allocate(regions, &items, |_| 0.0);
    let rows = plan.allocations.iter().map(|entry| (entry.page, entry.bounds.min.y, entry.bounds.max.y)).collect::<Vec<_>>();
    assert_eq!(rows, [(0, Abs::zero(), Abs::pt(40.0)), (0, Abs::pt(42.0), Abs::pt(82.0)), (0, Abs::pt(84.0), Abs::pt(94.0))]);
    let page = plan.fragment.as_slice().first().ok_or(Location::caller())?;
    let links = page
        .items()
        .filter_map(|(origin, item)| match item {
            FrameItem::Link(link, _) if *link == target => Some(*origin),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!((page.height(), page.baseline(), links), (Abs::pt(94.0), Abs::pt(16.0), vec![Point::zero(), Point::new(Abs::zero(), Abs::pt(42.0))]));
    Ok(())
}
