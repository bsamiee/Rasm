use core::num::NonZero;
use core::{assert_matches, iter};
use std::collections::BTreeSet;
use std::io::{Cursor, ErrorKind};
use std::sync::Arc;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use hayro::hayro_interpret::InterpreterSettings;
use hayro::{PixmapSettings, RenderCache, RenderSettings};
use hayro_syntax::Pdf;
use hayro_syntax::content::ops::TypedInstruction;
use itertools::Itertools as _;
use rasm_typst::TypstError;
use rasm_typst::export::imposition::{Imposition, Layout, LayoutError, Rotation, Stock};
use rasm_typst::export::publication::{Publication, Retirement};
use rasm_typst::export::raster::Raster;
use rasm_typst::export::{Operation, Output, Plan};
use typst::foundations::{Content, Smart};
use typst::introspection::PagedPosition;
use typst::layout::{Abs, Axes, Axis, Frame, FrameItem, PageRanges, Point, Rect, Sides, Size};
use typst::model::DocumentInfo;
use typst::syntax::{Span, VirtualPath};
use typst::visualize::{Color, Geometry};
use typst_layout::{Page, PagedDocument};
use typst_pdf::PdfOptions;
use typst_render::RenderOptions;
use typst_svg::SvgOptions;

use crate::errors::Failure;
use crate::fixture::tempdir;

// --- [ARTWORK] -------------------------------------------------------------------------

fn point(x: i32, y: i32) -> Point { Point::new(Abs::pt(x.into()), Abs::pt(y.into())) }

fn artwork() -> PagedDocument {
    let pages = (1_u8..=8)
        .map(|number| {
            let mut frame = Frame::hard(point(40, 48).to_size());
            frame.push_multiple(
                [(point(3 * i32::from(number), 3), point(4, 6)), (point(-5, 12), point(4, 4))]
                    .map(|(position, extent)| (position, FrameItem::Shape(Geometry::Rect(extent.to_size()).filled(Color::BLACK), Span::detached()))),
            );
            Page { frame, bleed: Sides::new(4.0, 3.0, 3.0, 1.0).map(Abs::pt), fill: Smart::Auto, numbering: None, supplement: Content::empty(), number: u64::from(number) }
        })
        .collect();
    PagedDocument::new(pages, DocumentInfo::default())
}

fn signatures(source: &PagedDocument, inner: Size, insert: impl IntoIterator<Item = usize>) -> Result<Imposition<'_>, LayoutError> {
    let order = (1..=source.pages().len()).chain(insert).map(NonZero::new).collect::<Vec<_>>();
    let cover = Stock { size: point(100, 60).to_size(), trim: source.pages()[0].frame.size(), bleed: source.pages()[0].bleed, margins: Sides { top: Abs::pt(4.0), ..Sides::default() }, .. };
    Layout::Booklet { reading: typst::layout::Dir::LTR, signature: Some(const { NonZero::new(2).unwrap() }), duplex: Axis::Y, creep: Abs::pt(2.0) }.impose(source, &order, |sheet| match sheet.get() {
        2 => Stock { size: inner, ..cover },
        3 => Stock { size: point(120, 64).to_size(), trim: Size::new(cover.trim.y, cover.trim.x), rotation: Rotation::Clockwise, bleed: Sides { top: Abs::pt(2.0), ..cover.bleed }, ..cover },
        _ => cover,
    })
}

// --- [SIGNATURES] ----------------------------------------------------------------------

#[test]
fn imposed_vectors_follow_duplex_turn_creep_and_clipped_bleed_on_each_stock() -> Result<(), Failure> {
    let source = artwork();
    let book = signatures(&source, point(120, 80).to_size(), [2, 5, 1])?;
    let pdf = Pdf::new(Arc::new(book.pdf(None, PdfOptions::default())?))?;
    let cache = RenderCache::new();
    let sides = pdf
        .pages()
        .iter()
        .map(|page| {
            let mut operations = page.typed_operations();
            let vectors = iter::from_fn(|| operations.next().map(|op| matches!(op, TypedInstruction::FillPathNonZero(_) | TypedInstruction::FillPathEvenOdd(_)))).any(core::convert::identity);
            let image = hayro::render(page, &cache, &InterpreterSettings::default(), &RenderSettings::default(), &PixmapSettings::default());
            let width = usize::from(image.width());
            let ink = image.data().iter().enumerate().filter_map(|(index, pixel)| (pixel.a > 0).then_some((index % width, index / width))).collect::<BTreeSet<_>>();
            (image.width(), image.height(), vectors, ink)
        })
        .collect::<Vec<_>>();
    let ink = |boxes: &[(usize, usize, usize, usize)]| boxes.iter().flat_map(|&(x, y, width, height)| (x..x + width).cartesian_product(y..y + height)).collect::<BTreeSet<_>>();
    assert_eq!(sides, [
        (100, 60, true, ink(&[(34, 10, 4, 6), (53, 10, 4, 6), (6, 19, 3, 4)])),
        (100, 60, true, ink(&[(80, 44, 4, 6), (25, 44, 4, 6), (91, 37, 3, 4)])),
        (120, 80, true, ink(&[(40, 19, 4, 6), (67, 19, 4, 6), (18, 28, 3, 4)])),
        (120, 80, true, ink(&[(82, 55, 4, 6), (43, 55, 4, 6), (99, 48, 3, 4)])),
        (120, 64, true, ink(&[(99, 18, 6, 4), (92, 10, 4, 1)])),
        (120, 64, true, ink(&[(63, 33, 6, 4), (15, 45, 6, 4), (72, 53, 4, 1), (24, 53, 4, 1)])),
    ]);

    let at = |side: usize, x, y| PagedPosition { page: NonZero::<usize>::MIN.strict_add(side - 1), point: point(x, y) };
    let mark = at(2, 8, 6);
    let impressions = [at(2, 82, 47), at(5, 102, 20)];
    assert_eq!(book.positions(mark).collect::<Vec<_>>(), impressions);
    assert_eq!(impressions.map(|position| book.sources(position).collect::<Vec<_>>()), [vec![mark], vec![mark]]);
    assert_eq!(book.positions(at(2, -3, 14)).collect::<Vec<_>>(), [at(2, 93, 39)]);
    assert_eq!(book.sources(at(5, 102, 9)).next(), None);
    Ok(())
}

#[test]
fn duplex_grid_reports_the_common_imageable_area_when_only_the_front_fits() {
    let source = artwork();
    let stock = Stock { size: point(100, 60).to_size(), trim: source.pages()[0].frame.size(), margins: Sides::new(14.0, 0.0, 2.0, 0.0).map(Abs::pt), .. };
    let layout = Layout::Grid {
        dimensions: Axes::new(const { NonZero::new(2).unwrap() }, NonZero::<usize>::MIN),
        reading: typst::layout::Dir::LTR,
        gutter: Size::default(),
        duplex: Some(Axis::X),
        cut_and_stack: true,
    };
    let sheets = layout.impose(&source, &[1, 2, 3, 4].map(NonZero::new), |_| stock);
    assert_matches!(sheets, Err(LayoutError::Fit { required, area })
        if required == Rect::new(point(10, 6), point(90, 54)) && area == Rect::new(point(14, 0), point(86, 60)));
}

// --- [REPRINTS] ------------------------------------------------------------------------

#[test]
fn interrupted_reprint_resumes_completed_proofs_before_retiring_the_last_signature() -> Result<(), Failure> {
    let originals = artwork();
    let first = signatures(&originals, point(120, 80).to_size(), [2, 5, 1])?;
    let shorter = signatures(&originals, point(110, 70).to_size(), [])?;
    let [press, proof, cover] = ["press/book.pdf", "proofs/side", "proofs/side.1.png"].try_map(VirtualPath::new)?;
    let [front, back, inside, reverse, insert, verso] = [1, 2, 3, 4, 5, 6].try_map(|number| VirtualPath::new(format!("proofs/side.{number}.svg")))?;
    let inner = PageRanges::new(vec![Some(const { NonZero::new(3).unwrap() })..=Some(const { NonZero::new(4).unwrap() })]);
    let pretty = SvgOptions { pretty: true, ..SvgOptions::default() };
    let thumbnail = PageRanges::new(vec![Some(const { NonZero::new(1).unwrap() })..=Some(const { NonZero::new(1).unwrap() })]);
    let normal = RenderOptions::default();
    let small = RenderOptions { pixel_per_pt: 1.0.into(), ..normal };
    let [initial, revision, replacement] = [(&first, None, &normal), (&shorter, None, &normal), (&shorter, Some(inner), &small)].try_map(|(job, page_ranges, render)| {
        Plan::new([
            Output::Press { path: press.clone(), document: (None, job), options: PdfOptions { page_ranges, ..PdfOptions::default() } },
            Output::Svg { stem: proof.clone(), document: job.document(), ranges: None, options: &pretty },
            Output::Png { stem: proof.clone(), document: job.document(), ranges: Some(&thumbnail), options: render, raster: Raster::default() },
        ])
        .ok()
    })?;

    let folder = tempdir()?;
    let open = || Dir::open_ambient_dir(&folder, ambient_authority());
    let receipts = {
        let mut run = Publication::new(open()?);
        let published = run.publish(&initial);
        assert_matches!(published.errors.as_slice(), []);
        assert_eq!(published.written, [press.clone(), front, back, inside.clone(), reverse.clone(), insert.clone(), verso.clone(), cover.clone()]);
        run.sink.write(press.get_without_slash(), b"operator hold")?;
        let partial = run.publish(&revision);
        assert_matches!(partial.errors.as_slice(), [TypstError::Publish { operation: Operation::Write, path, source }] if path == &press && source.kind() == ErrorKind::AlreadyExists);
        assert_eq!(partial.written, [inside.clone(), reverse]);
        assert_matches!(partial.retired.as_slice(), []);
        run.receipts().map(|(path, &receipt)| (path.clone(), receipt)).collect::<Vec<_>>()
    };
    let mut resumed = Publication::resume(open()?, receipts);
    assert_eq!(resumed.sink.read(press.get_without_slash())?, b"operator hold");
    resumed.sink.remove_file(press.get_without_slash())?;
    let completed = resumed.publish(&revision);
    assert_matches!(completed.errors.as_slice(), []);
    assert_eq!(completed.written, core::slice::from_ref(&press));
    assert_eq!(completed.retired, [(insert, Retirement::Removed), (verso, Retirement::Removed)]);
    assert_eq!(resumed.sink.read_to_string(inside.get_without_slash())?, typst_svg::svg(&shorter.document().pages()[2], &pretty));

    let reprinted = resumed.publish(&replacement);
    assert_matches!(reprinted.errors.as_slice(), []);
    assert_eq!(reprinted.written, [press.clone(), cover.clone()]);
    assert_matches!(reprinted.retired.as_slice(), []);
    let pdf = Pdf::new(resumed.sink.read(press.get_without_slash())?)?;
    assert_eq!(pdf.pages().iter().map(hayro_syntax::page::Page::render_dimensions).collect::<Vec<_>>(), [(110.0, 70.0); 2]);
    let image = png::Decoder::new(Cursor::new(resumed.sink.read(cover.get_without_slash())?)).read_info()?;
    assert_eq!((image.info().width, image.info().height), (100, 60));
    Ok(())
}
