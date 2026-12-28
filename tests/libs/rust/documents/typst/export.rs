use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::collections::BTreeSet;
use std::io::{Cursor, ErrorKind};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use hayro_syntax::Pdf;
use hayro_syntax::object::{Array, DateTime, Dict, Object};
use itertools::Itertools as _;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_typst::compilation::compile;
use rasm_typst::export::publication::{Publication, Retirement};
use rasm_typst::export::raster::Raster;
use rasm_typst::export::{self, File, Operation, Output, Plan, timestamp};
use rasm_typst::{Project, TypstError};
use rayon::iter::{IndexedParallelIterator, ParallelIterator as _};
use rstest::rstest;
use tiny_skia::IntRect;
use typst::diag::EcoVec;
use typst::foundations::Bytes;
use typst::layout::{Axes, PageRanges};
use typst::model::{DocumentInfo, PagedFormat};
use typst::syntax::VirtualPath;
use typst::{Feature, Features};
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions, VirtualFs};
use typst_html::{HtmlDocument, HtmlOptions};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use typst_render::RenderOptions;
use typst_svg::SvgOptions;
use validated::Validated;

use crate::errors::Failure;
use crate::fixture::{project, project_at, tempdir};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn single_file(files: impl IndexedParallelIterator<Item = Result<File, TypstError>>) -> Result<File, Failure> {
    match files.len() {
        1 => Ok(files.find_first(|_| true).ok_or(Location::caller())??),
        count => Err(Failure::FileCount(count)),
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn page_project(pages: &[impl AsRef<str>]) -> Result<(Project, PagedDocument), Failure> {
    let project = project(page_source(pages))?;
    let document = compile::<PagedDocument>(&project)?.output;
    Ok((project, document))
}

fn page_source(pages: &[impl AsRef<str>]) -> String { format!("#set page(width: 72pt, height: 48pt, margin: 4pt)\n{}", pages.iter().map(AsRef::as_ref).format("\n#pagebreak()\n")) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PAGED_FORMATS]

#[test]
fn pdf_exports_all_pages_with_exact_media_boxes_and_utc_timestamp() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = PdfOptions { timestamp: timestamp(&project.now), ..PdfOptions::default() };
    let path = VirtualPath::new("print/reader.pdf")?;
    let file = single_file(Plan::new([Output::Pdf { path: path.clone(), document: (Some(&project), &document), options: &options }]).ok()?.files())?;
    assert_eq!(file.path, path);
    let parsed = Pdf::new(Arc::new(file.bytes))?;
    assert_eq!(
        parsed
            .pages()
            .iter()
            .map(|page| {
                let bounds = page.media_box();
                (bounds.width(), bounds.height())
            })
            .collect::<Vec<_>>(),
        [(72.0, 48.0), (72.0, 48.0)]
    );
    assert_eq!(parsed.metadata().creation_date, Some(DateTime { year: 2026, month: 6, day: 15, hour: 12, minute: 30, second: 0, utc_offset_hour: 0, utc_offset_minute: 0 }));
    Ok(())
}

#[test]
fn selected_page_ranges_preserve_physical_page_numbers_in_a_mixed_publication() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two", "Three"])?;
    let web = project_at("web.typ", "= Read this <heading>\n#link(<heading>)[See the heading]", Features::from_iter([Feature::Html]))?.compile::<HtmlDocument>()?;
    let [print, html, stem, svg, png, data] = ["print/book.pdf", "web/index.html", "proof/cover", "proof/cover.2.svg", "proof/cover.3.png", "web/data.csv"].try_map(VirtualPath::new)?;
    let page = |number| {
        let number = NonZero::new(number);
        PageRanges::new(vec![number..=number])
    };
    let svg_only = page(2);
    let png_only = page(3);
    let files = [(print.clone(), Bytes::new(b"previous edition")), (data.clone(), Bytes::new(b"name\nreader\n"))].into_iter().collect::<VirtualFs>();
    let pdf = PdfOptions { tagged: false, page_ranges: Some(page(1)), ..PdfOptions::default() };
    let html_options = HtmlOptions::default();
    let svg_options = SvgOptions::default();
    let png_options = RenderOptions::default();
    let plan = Plan::new([
        Output::Files(&files),
        Output::Pdf { path: print.clone(), document: (Some(&project), &document), options: &pdf },
        Output::Html { path: html.clone(), document: (&web).into(), options: &html_options },
        Output::Svg { stem: stem.clone(), document: &document, ranges: Some(&svg_only), options: &svg_options },
        Output::Png { stem, document: &document, ranges: Some(&png_only), options: &png_options, raster: Raster::default() },
    ])
    .ok()?;
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    let first = publication.publish(&plan);
    assert!(first.errors.is_empty());
    assert_eq!(first.written, [print.clone(), data.clone(), html.clone(), svg.clone(), png.clone()]);
    let updated = publication.publish(&plan);
    assert!(updated.written.is_empty() && updated.errors.is_empty());
    let stored = publication.sink.lock();
    assert_eq!(Pdf::new(Arc::new(stored[&print].clone()))?.pages().len(), 1);
    assert_eq!(stored[&html], web.html(&html_options)?);
    assert_eq!(stored[&svg].as_slice(), typst_svg::svg(&document.pages()[1], &svg_options).as_bytes());
    assert_eq!(tiny_skia::Pixmap::decode_png(stored[&png].as_slice())?.data(), typst_render::render(&document.pages()[2], &png_options).data());
    assert_eq!(stored[&data], files[&data]);
    Ok(())
}

#[rstest]
#[case::default(None, (144, 96), 5669)]
#[case::fit_both(Some(Axes::new(const { NonZero::new(36).unwrap() }, const { NonZero::new(24).unwrap() })), (36, 24), 1417)]
#[case::fit_height(Some(Axes::new(const { NonZero::new(80).unwrap() }, const { NonZero::new(20).unwrap() })), (30, 20), 1181)]
#[case::no_upscale(Some(Axes::new(const { NonZero::new(500).unwrap() }, const { NonZero::new(500).unwrap() })), (144, 96), 5669)]
fn png_dimensions_density_and_rgba_follow_page_scale(#[case] fit: Option<Axes<NonZero<u32>>>, #[case] wanted: (u32, u32), #[case] density: u32) -> Result<(), Failure> {
    let (project, document) = page_project(&["One"])?;
    let raster = Raster { fit, ..Raster::default() };
    let stem = project.main.get().vpath().clone();
    let file = single_file(Plan::new([Output::Png { stem, document: &document, ranges: None, options: &RenderOptions::default(), raster }]).ok()?.files())?;
    let decoder = png::Decoder::new(Cursor::new(file.bytes.as_slice()));
    let mut reader = decoder.read_info()?;
    let info = reader.info();
    assert_eq!((info.width, info.height), wanted);
    assert_eq!((info.color_type, info.bit_depth), (png::ColorType::Rgba, png::BitDepth::Eight));
    assert_matches!(info.pixel_dims, Some(png::PixelDimensions { unit: png::Unit::Meter, xppu, yppu }) if xppu == density && yppu == density);
    let mut bytes = vec![0; reader.output_buffer_size().ok_or(Location::caller())?];
    let frame = reader.next_frame(&mut bytes)?;
    assert_eq!((frame.width, frame.height), wanted);
    Ok(())
}

// --- [RASTER_LIMITS]

#[test]
fn preview_fits_only_the_requested_page_and_preserves_raw_pixels() -> Result<(), Failure> {
    let project = project(page_source(&["One", "Two"]))?;
    let document = project.compile::<PagedDocument>()?;
    let options = RenderOptions::default();
    let fit = Axes::new(const { NonZero::new(36).unwrap() }, const { NonZero::new(24).unwrap() });
    let number = const { NonZero::new(2).unwrap() };
    let raster = Raster { fit: Some(fit), budget: Some(const { NonZero::new(864).unwrap() }), ..Raster::default() };
    let full = document.preview(number, &options, raster, None)?.ok_or(Location::caller())?;
    assert_eq!((full.pixmap.width(), full.pixmap.height()), (36, 24));
    let direct = typst_render::render(&document.output.pages()[1], &RenderOptions { pixel_per_pt: 0.5.into(), ..options });
    assert_eq!(full.pixmap.data(), direct.data());

    let bounds = IntRect::from_xywh(2, 1, 17, 11).ok_or(Location::caller())?;
    let viewport = Some(bounds);
    let raster = Raster { budget: NonZero::new(u64::from(bounds.width()) * u64::from(bounds.height())), ..raster };
    let preview = document.preview(number, &options, raster, viewport)?.ok_or(Location::caller())?;
    let before = document.preview(NonZero::<usize>::MIN, &options, raster, viewport)?.ok_or(Location::caller())?;
    let mut presented = before.pixmap.clone();
    preview.changed_rows(Some(&before)).for_each(|((x, y), pixels)| {
        let start = (y * bounds.width() + x).strict_cast::<usize>();
        presented.pixels_mut()[start..start + pixels.len()].copy_from_slice(pixels);
    });
    assert_eq!(presented.data(), direct.clone_rect(bounds).ok_or(Location::caller())?.data());
    assert!(preview.changed_rows(Some(&preview)).next().is_none());

    let pan = IntRect::from_xywh(3, 1, bounds.width(), bounds.height()).ok_or(Location::caller())?;
    let panned = document.preview(number, &options, raster, Some(pan))?.ok_or(Location::caller())?;
    assert_eq!(panned.changed_rows(Some(&preview)).count(), pan.height().strict_cast::<usize>());

    let missing = document.preview(const { NonZero::new(3).unwrap() }, &options, raster, None);
    assert_matches!(missing, Err(TypstError::Page { page, count: 2, .. }) if page.get() == 3);
    Ok(())
}

#[rstest]
#[case::rounds_to_zero(f64::MIN_POSITIVE, None)]
#[case::infinite_with_fit(f64::INFINITY, Some(Axes::splat(NonZero::<u32>::MIN)))]
fn preview_refuses_invalid_density(#[case] density: f64, #[case] fit: Option<Axes<NonZero<u32>>>) -> Result<(), Failure> {
    let document = project("Line")?.compile::<PagedDocument>()?;
    let options = RenderOptions { pixel_per_pt: density.into(), ..RenderOptions::default() };
    let result = document.preview(NonZero::<usize>::MIN, &options, Raster { fit, ..Raster::default() }, None);
    assert_matches!(result, Err(TypstError::Density { path, pixels_per_point }) if path.get_without_slash() == "main.typ" && pixels_per_point.to_bits() == density.to_bits());
    Ok(())
}

#[test]
fn preview_preserves_fitted_bleed_and_page_relative_paint() -> Result<(), Failure> {
    let source = r#"
        #set page(width: 48pt, height: 36pt, margin: 0pt, bleed: (left: 4pt, top: 6pt, right: 2pt, bottom: 0pt), fill: gradient.linear(red, blue, relative: "parent"))
        #place(dx: 14pt, dy: 4pt)[#block(width: 18pt, height: 14pt, clip: true)[#rotate(20deg)[#rect(width: 36pt, height: 24pt, fill: white)]]]
        #set text(fill: black, size: 8pt)
        #place(dx: 16pt, dy: 17pt)[Letter]
        "#;
    let document = project(source)?.compile::<PagedDocument>()?;
    let fit = Axes::new(const { NonZero::new(81).unwrap() }, const { NonZero::new(63).unwrap() });
    let raster = Raster { fit: Some(fit), ..Raster::default() };
    let options = RenderOptions { render_bleed: true, ..RenderOptions::default() };
    let viewport = IntRect::from_xywh(-5, 7, 47, 41).ok_or(Location::caller())?;
    let preview = document.preview(NonZero::<usize>::MIN, &options, raster, Some(viewport))?.ok_or(Location::caller())?;
    let direct = typst_render::render(&document.output.pages()[0], &RenderOptions { pixel_per_pt: 1.5.into(), ..options });
    assert_eq!(Some(preview.bounds), IntRect::from_xywh(0, 7, 42, 41));
    let mut origin = tiny_skia::Point::default();
    preview.transform.map_point(&mut origin);
    assert_eq!(origin, tiny_skia::Point::from_xy(6.0, 2.0));
    assert!(preview.pixmap.data() == direct.clone_rect(preview.bounds).ok_or(Location::caller())?.data());
    Ok(())
}

#[test]
fn raster_budget_refuses_one_pixel_under_total_and_accepts_exact_total() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = RenderOptions::default();
    let stem = project.main.get().vpath();
    let export = |budget| Plan::new([Output::Png { stem: stem.clone(), document: &document, ranges: None, options: &options, raster: Raster { budget: Some(budget), ..Raster::default() } }]);
    assert_matches!(export(const { NonZero::new(27_647).unwrap() }).ok().err(), Some(errors)
        if matches!(errors.first(), TypstError::Budget { path, pixels: 27_648, budget } if path.get_without_slash() == "main.typ" && budget.get() == 27_647));
    let files = export(const { NonZero::new(27_648).unwrap() }).ok()?.files().collect::<Result<Vec<_>, _>>()?;
    itertools::assert_equal(files.iter().map(|file| file.path.get_without_slash()), ["main.1.png", "main.2.png"]);
    Ok(())
}

#[rstest]
#[case::row_stride((600_000_000, 10), (1_200_000_000, 20))]
#[case::signed_tile_coordinates((1, 1_200_000_000), (2, 2_400_000_000))]
fn raster_rejects_dimensions_outside_the_renderer_range(#[case] points: (u32, u32), #[case] pixels: (u32, u32)) -> Result<(), Failure> {
    let (wide, high) = points;
    let source = format!("#set page(width: {wide}pt, height: {high}pt, margin: 0pt)\n#rect(width: 1pt, height: 1pt)");
    let project = project_at("huge.typ", source, Features::default())?;
    let document = project.compile::<PagedDocument>()?;
    let errors =
        Plan::new([Output::Png { stem: project.main.get().vpath().clone(), document: &document.output, ranges: None, options: &RenderOptions::default(), raster: Raster::default() }]).ok().err();
    assert_matches!(
        errors,
        Some(errors) if matches!(errors.first(), TypstError::Raster { path, page, width, height }
            if path.get_without_slash() == "huge.typ" && page.get() == 1 && (*width, *height) == pixels)
    );
    let raster = Raster { budget: Some(const { NonZero::new(9).unwrap() }), ..Raster::default() };
    let view = IntRect::from_xywh(-1, -1, 4, 4).ok_or(Location::caller())?;
    let clipped = document.preview(NonZero::<usize>::MIN, &RenderOptions::default(), raster, Some(view))?.ok_or(Location::caller())?;
    assert_eq!(Some(clipped.bounds), IntRect::from_xywh(0, 0, pixels.0.min(3), 3));
    assert_eq!(clipped.pixmap.width(), pixels.0.min(3));
    let disjoint = IntRect::from_xywh(-4, -4, 3, 3).ok_or(Location::caller())?;
    assert!(document.preview(NonZero::<usize>::MIN, &RenderOptions::default(), raster, Some(disjoint))?.is_none());
    Ok(())
}

#[test]
fn raster_fit_stays_inside_exact_integer_bounds_at_native_precision() -> Result<(), Failure> {
    let project = project("#set page(width: 1pt, height: 1pt, margin: 0pt)\n#rect(width: 1pt, height: 1pt)")?;
    let document = compile::<PagedDocument>(&project)?.output;
    let fit = const { NonZero::new(16_777_219).unwrap() };
    let raster = Raster { fit: Some(Axes::splat(fit)), budget: Some(NonZero::<u64>::from(fit).strict_pow(2)), ..Raster::default() };
    let options = RenderOptions { pixel_per_pt: 20_000_000.0.into(), ..RenderOptions::default() };
    let stem = project.main.get().vpath().clone();
    let plan = Plan::new([Output::Png { stem, document: &document, ranges: None, options: &options, raster }]).ok()?;
    itertools::assert_equal(plan.entries().map(|entry| entry.path.get_without_slash()).collect::<Vec<_>>(), ["main.1.png"]);
    Ok(())
}

// --- [BUNDLES]

#[test]
fn bundle_budget_counts_all_exported_png_files_but_not_pdf() -> Result<(), Failure> {
    let documents = [("p1.png", "One"), ("p2.png", "Two"), ("doc.pdf", "PDF")];
    let source = documents.iter().format_with("\n", |(name, content), formatter| formatter(&format_args!("#document(\"{name}\")[{}]", page_source(&[content])))).to_string();
    let project = project_at("main.typ", source, Features::from_iter([Feature::Bundle]))?;
    let warned = compile::<Bundle>(&project)?;
    let options = BundleOptions::default();
    assert_matches!(
        export::bundle(&project, &warned.output, &options, Some(const { NonZero::new(27_647).unwrap() })),
        Validated::Fail(errors) if matches!(errors.first(), TypstError::Budget { pixels: 27_648, .. })
    );
    let files = export::bundle(&project, &warned.output, &options, Some(const { NonZero::new(27_648).unwrap() })).ok()?;
    assert_eq!(files.keys().map(VirtualPath::get_without_slash).collect::<BTreeSet<_>>(), BTreeSet::from(documents.map(|(name, _)| name)));
    Ok(())
}

#[test]
fn bundle_png_budget_counts_only_the_first_page_emitted_by_typst() -> Result<(), Failure> {
    let source = format!("#document(\"two.pdf\")[{}]", page_source(&["One", "Two"]));
    let project = project_at("main.typ", source, Features::from_iter([Feature::Bundle]))?;
    let mut compiled = compile::<Bundle>(&project)?.output;
    let path = VirtualPath::new("two.pdf")?;
    let (doc, extras) = match Arc::make_mut(&mut compiled.files).get_mut(&path) {
        Some(BundleFile::Document(BundleDocument::Paged(doc, extras))) => Ok((doc, extras)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(doc.pages().len(), 2);
    extras.format = PagedFormat::Png;
    let options = BundleOptions::default();
    assert_matches!(
        export::bundle(&project, &compiled, &options, Some(const { NonZero::new(13_823).unwrap() })),
        Validated::Fail(errors) if matches!(errors.first(), TypstError::Budget { pixels: 13_824, budget, .. } if budget.get() == 13_823)
    );
    let files = export::bundle(&project, &compiled, &options, Some(const { NonZero::new(13_824).unwrap() })).ok()?;
    assert_eq!(files.len(), 1);
    let reader = png::Decoder::new(Cursor::new(files[&path].as_slice())).read_info()?;
    assert_eq!(reader.info().size(), (144, 96));
    Ok(())
}

#[test]
fn bundle_reports_missing_pages_for_native_image_members() -> Result<(), Failure> {
    let project = project_at("main.typ", "#document(\"empty.png\")[png]\n#document(\"empty.svg\")[svg]", Features::from_iter([Feature::Bundle]))?;
    let mut output = compile::<Bundle>(&project)?.output;
    Arc::make_mut(&mut output.files)
        .values_mut()
        .filter_map(|file| match file {
            BundleFile::Document(BundleDocument::Paged(document, _)) => Some(document),
            _ => None,
        })
        .for_each(|document| **document = PagedDocument::new(EcoVec::new(), DocumentInfo::default()));
    assert_matches!(export::bundle(&project, &output, &BundleOptions::default(), None), Validated::Fail(errors)
        if errors.len().get() == 2 && errors.iter().all(|error| matches!(error, TypstError::Page { page, count: 0, .. } if *page == NonZero::<usize>::MIN)));
    Ok(())
}

// --- [INCREMENTAL_EXPORTS]

#[test]
fn switching_a_bundle_member_from_html_to_pdf_rewrites_its_incoming_link_and_reuses_assets() -> Result<(), Failure> {
    let compile_bundle = |destination| {
        let source = format!(
            r#"
#document("index.html")[#link(<details>)[Read details]]
#document("{destination}")[#figure([North elevation], caption: [Survey details]) <details>]
#asset("assets/survey.csv", "location,count\nNorth,3\n")
"#
        );
        let project = project_at("main.typ", source, Features::from_iter([Feature::Bundle, Feature::Html]))?;
        let document = project.compile::<Bundle>()?;
        let anchor = document.select("<details>")?.next().and_then(|element| element.anchor).ok_or(Location::caller())?;
        Ok::<_, Failure>((document.bundle(&BundleOptions::default(), None).ok()?, anchor))
    };

    let [index, removed, installed, asset] = ["index.html", "old/details.html", "new/details.pdf", "assets/survey.csv"].try_map(VirtualPath::new)?;
    let (original, _) = compile_bundle(removed.get_without_slash())?;
    let (revised, anchor) = compile_bundle(installed.get_without_slash())?;
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    assert!(publication.publish(&Plan::from(&original)).errors.is_empty());
    let updated = publication.publish(&Plan::from(&revised));
    assert!(updated.errors.is_empty());
    assert_eq!(updated.written, [index.clone(), installed.clone()]);
    assert_eq!(updated.retired, [(removed, Retirement::Removed)]);
    let output = publication.sink.lock();
    assert_eq!(*output, revised);
    let href = format!("href=\"{}#{}\"", installed.get_without_slash(), anchor.as_str());
    assert!(output[&index].as_str()?.contains(&href));
    let pdf = Pdf::new(Arc::new(output[&installed].clone()))?;
    let destinations = pdf
        .xref()
        .get::<Dict<'_>>(pdf.xref().root_id())
        .and_then(|catalog| catalog.get::<Dict<'_>>(b"Names"))
        .and_then(|names| names.get::<Dict<'_>>(b"Dests"))
        .and_then(|tree| tree.get::<Array<'_>>(b"Names"))
        .ok_or(Location::caller())?;
    let pair = destinations.iter::<Object<'_>>().collect::<Vec<_>>();
    assert_matches!(pair.as_slice(), [Object::String(name), Object::Array(_)] if name.as_bytes() == anchor.as_bytes());
    assert_eq!(output[&asset].as_slice(), b"location,count\nNorth,3\n");
    Ok(())
}

#[test]
fn retry_after_a_partial_write_rebuilds_only_the_missing_page() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = SvgOptions::default();
    let stem = project.main.get().vpath().clone();
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    dir.create_dir("main.2.svg")?;
    let mut publication = Publication::new(dir);
    let plan = Plan::new([Output::Svg { stem, document: &document, ranges: None, options: &options }]).ok()?;
    let [first_page, second_page] = ["main.1.svg", "main.2.svg"].try_map(VirtualPath::new)?;
    let entry = plan.get(&first_page).ok_or(Location::caller())?;
    let preview = entry.render()?;
    assert_eq!(entry.path, &preview.path);
    assert_ne!(entry.fingerprint()?, plan.get(&second_page).ok_or(Location::caller())?.fingerprint()?);
    let first = publication.publish(&plan);
    assert_matches!(first.errors.as_slice(), [TypstError::Publish { operation: Operation::Write, path, .. }] if path.get_without_slash() == "main.2.svg");
    assert_eq!(first.written, [VirtualPath::new("main.1.svg")?]);
    assert_eq!(publication.sink.read("main.1.svg")?, preview.bytes.as_slice());
    publication.sink.remove_dir("main.2.svg")?;
    let retry = publication.publish(&plan);
    assert!(retry.errors.is_empty());
    assert_eq!(retry.written, [VirtualPath::new("main.2.svg")?]);
    assert_eq!(publication.sink.read("main.2.svg")?, typst_svg::svg(&document.pages()[1], &options).as_bytes());
    Ok(())
}

#[test]
fn unchanged_document_has_no_new_or_removed_svg_artifacts() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = SvgOptions::default();
    let stem = project.main.get().vpath().clone();
    let plan = Plan::new([Output::Svg { stem, document: &document, ranges: None, options: &options }]).ok()?;
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    let first = publication.publish(&plan);
    assert!(first.errors.is_empty());
    itertools::assert_equal(first.written.iter().map(VirtualPath::get_without_slash), ["main.1.svg", "main.2.svg"]);
    let second = publication.publish(&plan);
    assert!(second.errors.is_empty() && second.written.is_empty() && second.retired.is_empty());
    Ok(())
}

#[test]
fn invalidated_path_is_restored_or_retired_using_its_original_receipt() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = SvgOptions::default();
    let stem = project.main.get().vpath().clone();
    let plan = Plan::new([Output::Svg { stem, document: &document, ranges: None, options: &options }]).ok()?;
    let [first, second] = ["main.1.svg", "main.2.svg"].try_map(VirtualPath::new)?;
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    assert!(publication.publish(&plan).errors.is_empty());

    publication.sink.lock().swap_remove(&first);
    publication.invalidate(&first);
    let restored = publication.publish(&plan);
    assert!(restored.errors.is_empty());
    assert_eq!(restored.written, core::slice::from_ref(&first));
    assert_eq!(publication.sink.lock()[&first].as_slice(), typst_svg::svg(&document.pages()[0], &options).as_bytes());

    let changed = Bytes::new(b"revised by the caller");
    publication.sink.lock().insert(second.clone(), changed.clone());
    publication.invalidate(&second);
    let empty = VirtualFs::default();
    let retired = publication.publish(&Plan::from(&empty));
    assert!(retired.errors.is_empty());
    assert_eq!(retired.retired, [(first, Retirement::Removed), (second.clone(), Retirement::Modified)]);
    assert_eq!(publication.sink.lock()[&second], changed);
    Ok(())
}

#[test]
fn selected_pages_update_published_artifacts_without_retiring_the_remainder() -> Result<(), Failure> {
    let (_, initial) = page_project(&["One", "Two"])?;
    let (project, edited) = page_project(&["One", "Revised"])?;
    let options = SvgOptions::default();
    let stem = project.main.get().vpath();
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    let all = Plan::new([Output::Svg { stem: stem.clone(), document: &initial, ranges: None, options: &options }]).ok()?;
    assert!(publication.publish(&all).errors.is_empty());

    let selection = Some(const { NonZero::new(2).unwrap() });
    let range = PageRanges::new(vec![selection..=selection]);
    let selected = Plan::new([Output::Svg { stem: stem.clone(), document: &edited, ranges: Some(&range), options: &options }]).ok()?;
    let update = publication.update(&selected);
    let [first, second] = ["main.1.svg", "main.2.svg"].try_map(VirtualPath::new)?;
    assert!(update.errors.is_empty() && update.retired.is_empty());
    assert_eq!(update.written, core::slice::from_ref(&second));
    let stored = publication.sink.lock();
    assert_eq!(stored[&first].as_slice(), typst_svg::svg(&initial.pages()[0], &options).as_bytes());
    assert_eq!(stored[&second].as_slice(), typst_svg::svg(&edited.pages()[1], &options).as_bytes());
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(24))]
fn incremental_paged_svg_cache_matches_direct_cold_export_over_page_edits(
    #[strategy = proptest::collection::vec("[a-z]{1,6}", 1..5)] before: Vec<String>,
    #[strategy = proptest::collection::vec("[a-z]{1,6}", 1..5)] after: Vec<String>,
) -> proptest::test_runner::TestCaseResult {
    let options = SvgOptions::default();
    let mut world = project(page_source(&before))?;
    let stem = world.main.get().vpath();
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    {
        let initial = compile::<PagedDocument>(&world)?.output;
        let plan = Plan::new([Output::Svg { stem: stem.clone(), document: &initial, ranges: None, options: &options }]).ok().map_err(Failure::from)?;
        prop_assert!(publication.publish(&plan).errors.is_empty())
    };

    let source = page_source(&after);
    let main = world.main;
    world.revise_files(|files| files.overlay.extend([(main, Bytes::from_string(source.clone()))]));
    let edited = compile::<PagedDocument>(&world)?.output;
    let plan = Plan::new([Output::Svg { stem: stem.clone(), document: &edited, ranges: None, options: &options }]).ok().map_err(Failure::from)?;
    prop_assert!(publication.publish(&plan).errors.is_empty());

    let cold = compile::<PagedDocument>(&project(source)?)?.output;
    let rendered = cold
        .pages()
        .iter()
        .enumerate()
        .map(|(index, page)| Ok((VirtualPath::new(format!("main.{}.svg", index + 1))?, Bytes::from_string(typst_svg::svg(page, &options)))))
        .collect::<Result<VirtualFs, Failure>>()?;
    prop_assert_eq!(&*publication.sink.lock(), &rendered);
    Ok(())
}

#[test]
fn no_selected_pages_removes_prior_pdf_artifact() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let path = VirtualPath::new("main.pdf")?;
    let all = PdfOptions::default();
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    let first = publication.publish(&Plan::new([Output::Pdf { path: path.clone(), document: (Some(&project), &document), options: &all }]).ok()?);
    assert_eq!(first.written, core::slice::from_ref(&path));
    assert!(first.errors.is_empty());
    let options = PdfOptions { page_ranges: Some(PageRanges::new(Vec::new())), ..PdfOptions::default() };
    let selected = publication.publish(&Plan::new([Output::Pdf { path: path.clone(), document: (Some(&project), &document), options: &options }]).ok()?);
    assert!(selected.written.is_empty() && selected.errors.is_empty());
    assert_eq!(selected.retired, [(path, Retirement::Removed)]);
    assert!(publication.sink.lock().is_empty());
    Ok(())
}

// --- [FILESYSTEM]

#[test]
fn replacement_retires_only_unchanged_outputs_after_recovery() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two", "Three", "Four", "Five"])?;
    let svg_options = SvgOptions::default();
    let pdf_options = PdfOptions::default();
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    let mut initial = Publication::new(dir);
    let svg = Plan::new([Output::Svg { stem: project.main.get().vpath().clone(), document: &document, ranges: None, options: &svg_options }]).ok()?;
    let pdf = Plan::new([Output::Pdf { path: VirtualPath::new("main.pdf")?, document: (Some(&project), &document), options: &pdf_options }]).ok()?;
    assert!(initial.publish(&svg).errors.is_empty());

    let receipts = initial.receipts().map(|(path, &receipt)| (path.clone(), receipt)).collect::<Vec<_>>();
    drop(initial);
    let mut publication = Publication::resume(Dir::open_ambient_dir(&folder, ambient_authority())?, receipts);
    let destination = &publication.sink;
    destination.write("main.2.svg", b"changed")?;
    destination.remove_file("main.3.svg")?;
    destination.remove_file("main.4.svg")?;
    destination.create_dir("main.4.svg")?;
    destination.copy("main.5.svg", destination, "other.svg")?;
    destination.rename("other.svg", destination, "main.5.svg")?;
    destination.create_dir("main.pdf")?;
    let failed = publication.publish(&pdf);
    assert_matches!(failed.errors.as_slice(), [TypstError::Publish { operation: Operation::Write, path, .. }] if path.get_without_slash() == "main.pdf");
    assert_matches!(&failed.retired, deref!([]));
    assert!(publication.sink.exists("main.1.svg"));

    publication.sink.remove_dir("main.pdf")?;
    let published = publication.publish(&pdf);
    assert!(published.errors.is_empty());
    assert_eq!(published.written, [VirtualPath::new("main.pdf")?]);
    assert_eq!(published.retired, [
        (VirtualPath::new("main.1.svg")?, Retirement::Removed),
        (VirtualPath::new("main.2.svg")?, Retirement::Modified),
        (VirtualPath::new("main.3.svg")?, Retirement::Missing),
        (VirtualPath::new("main.4.svg")?, Retirement::Modified),
        (VirtualPath::new("main.5.svg")?, Retirement::Modified),
    ]);
    assert_eq!(publication.sink.read("main.2.svg")?, b"changed");
    assert!(publication.sink.is_dir("main.4.svg"));
    assert!(!publication.sink.exists("main.1.svg"));

    let previous = published.written.first().ok_or(Location::caller())?;
    let nested = previous.join("preview.txt")?;
    let related = previous.join("images/cover.svg")?;
    let files = [(nested.clone(), Bytes::new(b"preview")), (related.clone(), Bytes::new(b"cover"))].into_iter().collect::<VirtualFs>();
    let revised = Plan::from(&files);
    let blocked = publication.update(&revised);
    assert_eq!(blocked.errors.len(), 2);
    assert!(blocked.written.is_empty() && blocked.retired.is_empty());

    let replaced = publication.publish(&revised);
    assert!(replaced.errors.is_empty());
    assert_eq!(replaced.retired, [(previous.clone(), Retirement::Removed)]);
    assert_eq!(replaced.written, [nested.clone(), related]);
    assert_eq!(publication.sink.read(nested.get_without_slash())?, b"preview");

    let saved = publication.receipts().map(|(path, &receipt)| (path.clone(), receipt)).collect::<Vec<_>>();
    drop(publication);
    let mut recovered = Publication::resume(Dir::open_ambient_dir(&folder, ambient_authority())?, saved);
    let outside = previous.join("notes.txt")?;
    recovered.sink.write(outside.get_without_slash(), b"editor notes")?;
    let retained = recovered.publish(&pdf);
    assert_matches!(retained.errors.as_slice(), [TypstError::Publish { operation: Operation::Remove, path, source }] if path == previous && source.kind() == ErrorKind::DirectoryNotEmpty);
    assert_eq!(recovered.sink.read(outside.get_without_slash())?, b"editor notes");
    assert_matches!(&retained.written, deref!([]));

    recovered.sink.remove_file(outside.get_without_slash())?;
    let flattened = recovered.publish(&pdf);
    assert!(flattened.errors.is_empty());
    assert_eq!(flattened.written, core::slice::from_ref(previous));
    assert_eq!(flattened.retired, [(previous.clone(), Retirement::Removed)]);
    assert!(recovered.sink.is_file(previous.get_without_slash()));
    Ok(())
}

#[test]
fn update_creates_nested_folders_and_retains_other_outputs_on_failure() -> Result<(), Failure> {
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    dir.write("blocked", "file")?;
    let want = [0_u8, 127, 255];
    let [good, bad] = ["nested/output.bin", "blocked/out.bin"].try_map(VirtualPath::new)?;
    let files = [(good.clone(), Bytes::new(want)), (bad.clone(), Bytes::new([3_u8]))].into_iter().collect::<VirtualFs>();
    let mut publication = Publication::new(dir);
    let result = publication.update(&Plan::from(&files));
    assert_matches!(result.errors.as_slice(), [TypstError::Publish { operation: Operation::Write, path, .. }] if path == &bad);
    assert_eq!(result.written, core::slice::from_ref(&good));
    assert_eq!(publication.sink.read(good.get_without_slash())?, want);
    Ok(())
}
