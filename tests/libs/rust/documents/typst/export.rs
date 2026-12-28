use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::collections::BTreeSet;
use std::io::Cursor;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use hayro_syntax::Pdf;
use hayro_syntax::object::{Array, DateTime, Dict, Object};
use itertools::Itertools as _;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_typst::compilation::compile;
use rasm_typst::export::{self, File, Plan, paged, timestamp};
use rasm_typst::export::publication::{Publication, Retirement, write};
use rasm_typst::export::raster::{Raster, changed_rows};
use rasm_typst::{Project, TypstError};
use rayon::iter::{IndexedParallelIterator, ParallelIterator as _};
use rstest::rstest;
use typst::diag::EcoVec;
use typst::foundations::Bytes;
use typst::layout::{Axes, PageRanges};
use typst::model::{DocumentInfo, PagedFormat};
use typst::syntax::VirtualPath;
use typst::{Feature, Features};
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions, VirtualFs};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use typst_render::RenderOptions;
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
    let options = BundleOptions { pdf: PdfOptions { timestamp: timestamp(&project.now), ..PdfOptions::default() }, ..BundleOptions::default() };
    let file = single_file(paged(&project, &document, PagedFormat::Pdf, &options, Raster::default()).ok()?.files())?;
    assert_eq!(file.path, VirtualPath::new("main.pdf")?);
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
fn selected_page_ranges_preserve_physical_page_number_in_file_path() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two", "Three"])?;
    let second = Some(const { NonZero::new(2).unwrap() });
    let options = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(vec![second..=second])), ..PdfOptions::default() }, ..BundleOptions::default() };
    let file = single_file(paged(&project, &document, PagedFormat::Svg, &options, Raster::default()).ok()?.files())?;
    assert_eq!(file.path, VirtualPath::new("main.2.svg")?);
    let direct = typst_svg::svg(&document.pages()[1], &options.svg);
    assert_eq!(file.bytes.as_slice(), direct.as_bytes());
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
    let file = single_file(paged(&project, &document, PagedFormat::Png, &BundleOptions::default(), raster).ok()?.files())?;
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
    let raster = Raster { fit: Some(fit), budget: NonZero::new(864), ..Raster::default() };
    let preview = document.preview(number, &options, raster)?;
    assert_eq!((preview.width(), preview.height()), (36, 24));
    let direct = typst_render::render(&document.output.pages()[1], &RenderOptions { pixel_per_pt: 0.5.into(), ..options });
    assert_eq!(preview.data(), direct.data());
    let mut presented = document.preview(NonZero::<usize>::MIN, &options, raster)?;
    let before = presented.clone();
    for ((x, y), pixels) in changed_rows(Some(before.as_ref()), preview.as_ref()) {
        let start = (y * before.width() + x).strict_cast::<usize>();
        presented.pixels_mut()[start..start + pixels.len()].copy_from_slice(pixels);
    }
    assert_eq!(presented.data(), direct.data());
    assert!(changed_rows(Some(presented.as_ref()), preview.as_ref()).next().is_none());

    let missing = document.preview(const { NonZero::new(3).unwrap() }, &options, raster);
    assert_matches!(missing, Err(TypstError::Page { page, count: 2, .. }) if page.get() == 3);
    Ok(())
}

#[rstest]
#[case::rounds_to_zero(f64::MIN_POSITIVE, None)]
#[case::infinite_with_fit(f64::INFINITY, Some(Axes::splat(NonZero::<u32>::MIN)))]
fn preview_refuses_invalid_density(#[case] density: f64, #[case] fit: Option<Axes<NonZero<u32>>>) -> Result<(), Failure> {
    let document = project("Line")?.compile::<PagedDocument>()?;
    let options = RenderOptions { pixel_per_pt: density.into(), ..RenderOptions::default() };
    let result = document.preview(NonZero::<usize>::MIN, &options, Raster { fit, ..Raster::default() });
    assert_matches!(result, Err(TypstError::Density { path, pixels_per_point }) if path.get_without_slash() == "main.typ" && pixels_per_point == density);
    Ok(())
}

#[test]
fn raster_budget_refuses_one_pixel_under_total_and_accepts_exact_total() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = BundleOptions::default();
    let export = |budget| paged(&project, &document, PagedFormat::Png, &options, Raster { budget: Some(budget), ..Raster::default() });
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
    let (width, height) = points;
    let source = format!("#set page(width: {width}pt, height: {height}pt, margin: 0pt)\n#rect(width: 1pt, height: 1pt)");
    let project = project_at("huge.typ", source, Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let errors = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), Raster::default()).ok().err();
    assert_matches!(
        errors,
        Some(errors) if matches!(errors.first(), TypstError::Raster { path, page, width, height }
            if path.get_without_slash() == "huge.typ" && page.get() == 1 && (*width, *height) == pixels)
    );
    Ok(())
}

#[test]
fn raster_fit_stays_inside_exact_integer_bounds_at_native_precision() -> Result<(), Failure> {
    let project = project("#set page(width: 1pt, height: 1pt, margin: 0pt)\n#rect(width: 1pt, height: 1pt)")?;
    let document = compile::<PagedDocument>(&project)?.output;
    let fit = const { NonZero::new(16_777_219).unwrap() };
    let raster = Raster { fit: Some(Axes::splat(fit)), budget: NonZero::new(u64::from(fit.get()).pow(2)), ..Raster::default() };
    let options = BundleOptions { png: RenderOptions { pixel_per_pt: 20_000_000.0.into(), ..RenderOptions::default() }, ..BundleOptions::default() };
    let plan = paged(&project, &document, PagedFormat::Png, &options, raster).ok()?;
    itertools::assert_equal(plan.entries.iter().map(|entry| entry.path.get_without_slash()), ["main.1.png"]);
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
        export::bundle(&project, &compiled, &options, NonZero::new(13_823)),
        Validated::Fail(errors) if matches!(errors.first(), TypstError::Budget { pixels: 13_824, budget, .. } if budget.get() == 13_823)
    );
    let files = export::bundle(&project, &compiled, &options, NonZero::new(13_824)).ok()?;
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
    let href = format!("href=\"{}#{anchor}\"", installed.get_without_slash());
    assert!(output[&index].as_str().is_ok_and(|html| html.contains(&href)));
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
    let options = BundleOptions::default();
    let raster = Raster::default();
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    dir.create_dir("main.2.svg")?;
    let mut publication = Publication::new(dir);
    let plan = paged(&project, &document, PagedFormat::Svg, &options, raster).ok()?;
    let entry = plan.entries.first().ok_or(Location::caller())?;
    let preview = entry.render()?;
    assert_eq!(entry.path, preview.path);
    assert_ne!(entry.fingerprint(), plan.entries.last().ok_or(Location::caller())?.fingerprint());
    let first = publication.publish(&plan);
    assert_matches!(first.errors.as_slice(), [TypstError::Write { path, .. }] if path.get_without_slash() == "main.2.svg");
    assert_eq!(first.written, [VirtualPath::new("main.1.svg")?]);
    assert_eq!(publication.sink.read("main.1.svg")?, preview.bytes.as_slice());
    publication.sink.remove_dir("main.2.svg")?;
    let retry = publication.publish(&plan);
    assert!(retry.errors.is_empty());
    assert_eq!(retry.written, [VirtualPath::new("main.2.svg")?]);
    assert_eq!(publication.sink.read("main.2.svg")?, typst_svg::svg(&document.pages()[1], &options.svg).as_bytes());
    Ok(())
}

#[test]
fn unchanged_document_has_no_new_or_removed_svg_artifacts() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let options = BundleOptions::default();
    let raster = Raster::default();
    let plan = paged(&project, &document, PagedFormat::Svg, &options, raster).ok()?;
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
    let options = BundleOptions::default();
    let plan = paged(&project, &document, PagedFormat::Svg, &options, Raster::default()).ok()?;
    let [first, second] = ["main.1.svg", "main.2.svg"].try_map(VirtualPath::new)?;
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    assert!(publication.publish(&plan).errors.is_empty());

    publication.sink.lock().swap_remove(&first);
    publication.invalidate(&first);
    let restored = publication.publish(&plan);
    assert!(restored.errors.is_empty());
    assert_eq!(restored.written, [first.clone()]);
    assert_eq!(publication.sink.lock()[&first].as_slice(), typst_svg::svg(&document.pages()[0], &options.svg).as_bytes());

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
    let options = BundleOptions::default();
    let raster = Raster::default();
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    let all = paged(&project, &initial, PagedFormat::Svg, &options, raster).ok()?;
    assert!(publication.publish(&all).errors.is_empty());

    let second = Some(const { NonZero::new(2).unwrap() });
    let range = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(vec![second..=second])), ..PdfOptions::default() }, ..BundleOptions::default() };
    let selected = paged(&project, &edited, PagedFormat::Svg, &range, raster).ok()?;
    let update = publication.update(&selected);
    let [first, second] = ["main.1.svg", "main.2.svg"].try_map(VirtualPath::new)?;
    assert!(update.errors.is_empty() && update.retired.is_empty());
    assert_eq!(update.written, [second.clone()]);
    let stored = publication.sink.lock();
    assert_eq!(stored[&first].as_slice(), typst_svg::svg(&initial.pages()[0], &options.svg).as_bytes());
    assert_eq!(stored[&second].as_slice(), typst_svg::svg(&edited.pages()[1], &options.svg).as_bytes());
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(24))]
fn incremental_paged_svg_cache_matches_direct_cold_export_over_page_edits(
    #[strategy = proptest::collection::vec("[a-z]{1,6}", 1..5)] before: Vec<String>,
    #[strategy = proptest::collection::vec("[a-z]{1,6}", 1..5)] after: Vec<String>,
) -> proptest::test_runner::TestCaseResult {
    let options = BundleOptions::default();
    let raster = Raster::default();
    let mut world = project(page_source(&before))?;
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    {
        let initial = compile::<PagedDocument>(&world)?.output;
        let plan = paged(&world, &initial, PagedFormat::Svg, &options, raster).ok().map_err(Failure::from)?;
        prop_assert!(publication.publish(&plan).errors.is_empty());
    }

    let source = page_source(&after);
    let main = world.main;
    world.revise_files(|files| files.overlay.extend([(main, Bytes::from_string(source.clone()))]));
    let edited = compile::<PagedDocument>(&world)?.output;
    let plan = paged(&world, &edited, PagedFormat::Svg, &options, raster).ok().map_err(Failure::from)?;
    prop_assert!(publication.publish(&plan).errors.is_empty());

    let cold = compile::<PagedDocument>(&project(source)?)?.output;
    let rendered = cold
        .pages()
        .iter()
        .enumerate()
        .map(|(index, page)| Ok((VirtualPath::new(format!("main.{}.svg", index + 1))?, Bytes::from_string(typst_svg::svg(page, &options.svg)))))
        .collect::<Result<VirtualFs, Failure>>()?;
    prop_assert_eq!(&*publication.sink.lock(), &rendered);
    Ok(())
}

#[test]
fn no_selected_pages_removes_prior_pdf_artifact() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two"])?;
    let raster = Raster::default();
    let all = BundleOptions::default();
    let mut publication = Publication::new(Mutex::<VirtualFs>::default());
    let first = publication.publish(&paged(&project, &document, PagedFormat::Pdf, &all, raster).ok()?);
    assert_eq!(first.written, [VirtualPath::new("main.pdf")?]);
    assert!(first.errors.is_empty());
    let options = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(Vec::new())), ..PdfOptions::default() }, ..BundleOptions::default() };
    let selected = publication.publish(&paged(&project, &document, PagedFormat::Pdf, &options, raster).ok()?);
    assert!(selected.written.is_empty() && selected.errors.is_empty());
    assert_eq!(selected.retired, [(VirtualPath::new("main.pdf")?, Retirement::Removed)]);
    assert!(publication.sink.lock().is_empty());
    Ok(())
}

// --- [FILESYSTEM]

#[test]
fn replacement_retires_only_unchanged_outputs_after_recovery() -> Result<(), Failure> {
    let (project, document) = page_project(&["One", "Two", "Three", "Four", "Five"])?;
    let options = BundleOptions::default();
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    let mut publication = Publication::new(dir);
    let svg = paged(&project, &document, PagedFormat::Svg, &options, Raster::default()).ok()?;
    let pdf = paged(&project, &document, PagedFormat::Pdf, &options, Raster::default()).ok()?;
    assert!(publication.publish(&svg).errors.is_empty());

    let receipts = publication.receipts().map(|(path, receipt)| (path.clone(), *receipt)).collect::<Vec<_>>();
    drop(publication);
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
    assert_matches!(failed.errors.as_slice(), [TypstError::Write { path, .. }] if path.get_without_slash() == "main.pdf");
    assert!(failed.retired.is_empty());
    assert!(publication.sink.exists("main.1.svg"));

    publication.sink.remove_dir("main.pdf")?;
    let published = publication.publish(&pdf);
    assert!(published.errors.is_empty());
    assert_eq!(published.written, [VirtualPath::new("main.pdf")?]);
    assert_eq!(
        published.retired,
        [
            (VirtualPath::new("main.1.svg")?, Retirement::Removed),
            (VirtualPath::new("main.2.svg")?, Retirement::Modified),
            (VirtualPath::new("main.3.svg")?, Retirement::Missing),
            (VirtualPath::new("main.4.svg")?, Retirement::Modified),
            (VirtualPath::new("main.5.svg")?, Retirement::Modified),
        ]
    );
    assert_eq!(publication.sink.read("main.2.svg")?, b"changed");
    assert!(publication.sink.is_dir("main.4.svg"));
    assert!(!publication.sink.exists("main.1.svg"));

    let previous = published.written.first().ok_or(Location::caller())?;
    let nested = previous.join("preview.txt")?;
    let files = [(nested.clone(), Bytes::new(b"preview"))].into_iter().collect::<VirtualFs>();
    let revised = Plan::from(&files);
    let blocked = publication.publish(&revised);
    assert_matches!(blocked.errors.as_slice(), [TypstError::Write { path, .. }] if path == &nested);
    assert!(blocked.written.is_empty() && blocked.retired.is_empty());

    assert_eq!(publication.retire(previous)?, Some(Retirement::Removed));
    let replaced = publication.publish(&revised);
    assert!(replaced.errors.is_empty() && replaced.retired.is_empty());
    assert_eq!(replaced.written, [nested.clone()]);
    assert_eq!(publication.sink.read(nested.get_without_slash())?, b"preview");
    Ok(())
}

#[test]
fn write_creates_nested_folders_and_retains_other_outputs_on_failure() -> Result<(), Failure> {
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    dir.write("blocked", "file")?;
    let want = [0_u8, 127, 255];
    let good = File { path: VirtualPath::new("nested/output.bin")?, bytes: Bytes::new(want) };
    let bad = File { path: VirtualPath::new("blocked/out.bin")?, bytes: Bytes::new([3_u8]) };
    let result = write(&dir, [Ok(good), Ok(bad)]);
    assert_matches!(result, Validated::Fail(errors) if errors.len().get() == 1 && matches!(errors.first(), TypstError::Write { path, .. } if path.get_without_slash() == "blocked/out.bin"));
    assert_eq!(dir.read("nested/output.bin")?, want);
    Ok(())
}
