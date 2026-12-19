use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::collections::{BTreeSet, HashMap};
use std::io::Cursor;
use std::sync::Arc;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use hayro_syntax::Pdf;
use hayro_syntax::object::DateTime;
use indexmap::IndexMap;
use itertools::Itertools as _;
use proptest::{prop_assert_eq, property_test};
use rasm_typst::TypstError;
use rasm_typst::compilation::compile;
use rasm_typst::export::{File, Raster, bundle, paged, timestamp, write};
use rayon::iter::{IndexedParallelIterator, ParallelIterator};
use rstest::rstest;
use typst::foundations::Bytes;
use typst::layout::{Axes, PageRanges};
use typst::model::PagedFormat;
use typst::syntax::VirtualPath;
use typst::{Feature, Features};
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use validated::Validated;

use crate::errors::Failure;
use crate::fixture::{project, project_at, tempdir};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn page_source(pages: &[impl AsRef<str>]) -> String { format!("#set page(width: 72pt, height: 48pt, margin: 4pt)\n{}", pages.iter().map(AsRef::as_ref).format("\n#pagebreak()\n")) }

#[track_caller]
fn single_file(files: impl IndexedParallelIterator<Item = Result<File, TypstError>>) -> Result<File, Failure> {
    match files.len() {
        1 => Ok(files.find_first(|_| true).ok_or(Location::caller())??),
        count => Err(Failure::FileCount(count)),
    }
}

#[test]
fn pdf_exports_all_pages_with_exact_media_boxes_and_utc_timestamp() -> Result<(), Failure> {
    let project = project(page_source(&["One", "Two"]))?;
    let warned = compile::<PagedDocument>(&project)?;
    let options = BundleOptions { pdf: PdfOptions { timestamp: timestamp(&project.now), ..PdfOptions::default() }, ..BundleOptions::default() };
    let file = single_file(paged(&project, &warned.output, PagedFormat::Pdf, &options, &Raster::default(), &IndexMap::new()).ok()?.files)?;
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
    let project = project(page_source(&["One", "Two", "Three"]))?;
    let warned = compile::<PagedDocument>(&project)?;
    let second = Some(const { NonZero::new(2).unwrap() });
    let options = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(vec![second..=second])), ..PdfOptions::default() }, ..BundleOptions::default() };
    let file = single_file(paged(&project, &warned.output, PagedFormat::Svg, &options, &Raster::default(), &IndexMap::new()).ok()?.files)?;
    assert_eq!(file.path, VirtualPath::new("main.2.svg")?);
    let direct = typst_svg::svg(&warned.output.pages()[1], &options.svg);
    assert_eq!(file.bytes.as_slice(), direct.as_bytes());
    Ok(())
}

#[test]
fn no_selected_pages_removes_prior_pdf_artifact() -> Result<(), Failure> {
    let project = project(page_source(&["One", "Two"]))?;
    let warned = compile::<PagedDocument>(&project)?;
    let empty = IndexMap::new();
    let raster = Raster::default();
    let all = BundleOptions::default();
    let first = paged(&project, &warned.output, PagedFormat::Pdf, &all, &raster, &empty).ok()?;
    assert_eq!(first.cache.keys().map(VirtualPath::get_without_slash).collect::<Vec<_>>(), ["main.pdf"]);
    let options = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(Vec::new())), ..PdfOptions::default() }, ..BundleOptions::default() };
    let selected = paged(&project, &warned.output, PagedFormat::Pdf, &options, &raster, &first.cache).ok()?;
    assert_eq!(selected.files.collect::<Result<Vec<_>, _>>()?, Vec::new());
    assert_eq!(selected.removed, [VirtualPath::new("main.pdf")?]);
    assert_eq!(selected.cache, IndexMap::new());
    Ok(())
}

#[rstest]
#[case::default(None, (144, 96), 5669)]
#[case::fit_both(Some(Axes::new(const { NonZero::new(36).unwrap() }, const { NonZero::new(24).unwrap() })), (36, 24), 1417)]
#[case::fit_height(Some(Axes::new(const { NonZero::new(80).unwrap() }, const { NonZero::new(20).unwrap() })), (30, 20), 1181)]
#[case::no_upscale(Some(Axes::new(const { NonZero::new(500).unwrap() }, const { NonZero::new(500).unwrap() })), (144, 96), 5669)]
fn png_dimensions_density_and_rgba_follow_page_scale(#[case] fit: Option<Axes<NonZero<u32>>>, #[case] wanted: (u32, u32), #[case] density: u32) -> Result<(), Failure> {
    let project = project(page_source(&["One"]))?;
    let warned = compile::<PagedDocument>(&project)?;
    let raster = Raster { fit, ..Raster::default() };
    let file = single_file(paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &raster, &IndexMap::new()).ok()?.files)?;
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

#[test]
fn raster_budget_refuses_one_pixel_under_total() -> Result<(), Failure> {
    let project = project(page_source(&["One", "Two"]))?;
    let warned = compile::<PagedDocument>(&project)?;
    let raster = Raster { budget: Some(const { NonZero::new(27_647).unwrap() }), ..Raster::default() };
    assert_matches!(paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &raster, &IndexMap::new()).ok().err(),
        Some(errors) if matches!(errors.first(), TypstError::Budget { path, pixels: 27_648, budget } if path.get_without_slash() == "main.typ" && budget.get() == 27_647));
    Ok(())
}

#[test]
fn raster_budget_accepts_exact_total() -> Result<(), Failure> {
    let project = project(page_source(&["One", "Two"]))?;
    let warned = compile::<PagedDocument>(&project)?;
    let raster = Raster { budget: Some(const { NonZero::new(27_648).unwrap() }), ..Raster::default() };
    let files = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &raster, &IndexMap::new()).ok()?.files.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(files.iter().map(|file| file.path.get_without_slash()).collect::<Vec<_>>(), ["main.1.png", "main.2.png"]);
    Ok(())
}

#[test]
fn raster_stride_limit_rejects_oversized_width_before_allocation() -> Result<(), Failure> {
    let project = project_at("huge.typ", "#set page(width: 600000000pt, height: 10pt, margin: 0pt)\nhi", Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let errors = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &Raster::default(), &IndexMap::new()).ok().err();
    assert_matches!(
        errors,
        Some(errors) if matches!(errors.first(), TypstError::Raster { path, page, width: 1_200_000_000, height: 20 } if path.get_without_slash() == "huge.typ" && page.get() == 1)
    );
    Ok(())
}

#[test]
fn bundle_budget_counts_all_exported_png_files_but_not_pdf() -> Result<(), Failure> {
    let documents = [("p1.png", "One"), ("p2.png", "Two"), ("doc.pdf", "PDF")];
    let source = documents.iter().format_with("\n", |(name, content), formatter| formatter(&format_args!("#document(\"{name}\")[{}]", page_source(&[content])))).to_string();
    let project = project_at("main.typ", source, Features::from_iter([Feature::Bundle]))?;
    let warned = compile::<Bundle>(&project)?;
    let options = BundleOptions::default();
    assert_matches!(
        bundle(&project, &warned.output, &options, Some(const { NonZero::new(27_647).unwrap() })),
        Validated::Fail(errors) if matches!(errors.first(), TypstError::Budget { pixels: 27_648, .. })
    );
    let files = bundle(&project, &warned.output, &options, Some(const { NonZero::new(27_648).unwrap() })).ok()?;
    assert_eq!(files.keys().map(VirtualPath::get_without_slash).collect::<BTreeSet<_>>(), BTreeSet::from(documents.map(|(name, _)| name)));
    Ok(())
}

#[test]
fn direct_bundle_budget_covers_all_pages_of_public_paged_document() -> Result<(), Failure> {
    let source = format!("#document(\"two.pdf\")[{}]", page_source(&["One", "Two"]));
    let project = project_at("main.typ", source, Features::from_iter([Feature::Bundle]))?;
    let mut compiled = compile::<Bundle>(&project)?.output;
    let (doc, extras) = match Arc::make_mut(&mut compiled.files).get_mut(&VirtualPath::new("two.pdf")?) {
        Some(BundleFile::Document(BundleDocument::Paged(doc, extras))) => Ok((doc, extras)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(doc.pages().len(), 2);
    extras.format = PagedFormat::Png;
    assert_matches!(
        bundle(&project, &compiled, &BundleOptions::default(), Some(const { NonZero::new(20_000).unwrap() })),
        Validated::Fail(errors) if matches!(errors.first(), TypstError::Budget { pixels: 27_648, budget, .. } if budget.get() == 20_000)
    );
    Ok(())
}

#[test]
fn write_creates_nested_folders_and_retains_other_outputs_on_failure() -> Result<(), Failure> {
    let folder = tempdir()?;
    let dir = Dir::open_ambient_dir(&folder, ambient_authority())?;
    fs_err::write(folder.path().join("blocked"), "file")?;
    let want = [0_u8, 127, 255];
    let good = File { path: VirtualPath::new("nested/output.bin")?, bytes: Bytes::new(want) };
    let bad = File { path: VirtualPath::new("blocked/out.bin")?, bytes: Bytes::new([3_u8]) };
    let result = write(&dir, [Ok(good), Ok(bad)]);
    assert_matches!(result, Validated::Fail(errors) if errors.len().get() == 1 && matches!(errors.first(), TypstError::Write { path, .. } if path.get_without_slash() == "blocked/out.bin"));
    assert_eq!(fs_err::read(folder.path().join("nested/output.bin"))?, want);
    Ok(())
}

#[test]
fn unchanged_document_has_no_new_or_removed_svg_artifacts() -> Result<(), Failure> {
    let project = project(page_source(&["One", "Two"]))?;
    let compiled = compile::<PagedDocument>(&project)?;
    let options = BundleOptions::default();
    let raster = Raster::default();
    let empty = IndexMap::new();
    let first = paged(&project, &compiled.output, PagedFormat::Svg, &options, &raster, &empty).ok()?;
    let second = paged(&project, &compiled.output, PagedFormat::Svg, &options, &raster, &first.cache).ok()?;
    assert_eq!(second.files.collect::<Result<Vec<_>, _>>()?, Vec::new());
    assert_eq!(second.removed, Vec::new());
    assert_eq!(second.cache, first.cache);
    assert_eq!(second.cache.keys().map(VirtualPath::get_without_slash).collect::<Vec<_>>(), ["main.1.svg", "main.2.svg"]);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(24))]
fn incremental_paged_svg_cache_matches_direct_cold_export_over_page_edits(
    #[strategy = proptest::collection::vec("[a-z]{1,6}", 1..5)] before: Vec<String>,
    #[strategy = proptest::collection::vec("[a-z]{1,6}", 1..5)] after: Vec<String>,
) -> proptest::test_runner::TestCaseResult {
    let options = BundleOptions::default();
    let empty = IndexMap::new();
    let raster = Raster::default();
    let before = project(page_source(&before))?;
    let initial = compile::<PagedDocument>(&before)?;
    let first = paged(&before, &initial.output, PagedFormat::Svg, &options, &raster, &empty).ok().map_err(Failure::from)?;
    let mut store = HashMap::new();
    apply_export(&mut store, first.files, &first.removed)?;
    let after = project(page_source(&after))?;
    let edited = compile::<PagedDocument>(&after)?;
    let next = paged(&after, &edited.output, PagedFormat::Svg, &options, &raster, &first.cache).ok().map_err(Failure::from)?;
    apply_export(&mut store, next.files, &next.removed)?;
    let cold = edited
        .output
        .pages()
        .iter()
        .enumerate()
        .map(|(index, page)| Ok((VirtualPath::new(format!("main.{}.svg", index + 1))?, Bytes::from_string(typst_svg::svg(page, &options.svg)))))
        .collect::<Result<HashMap<_, _>, Failure>>()?;
    prop_assert_eq!(store, cold);
    Ok(())
}

fn apply_export<I>(store: &mut HashMap<VirtualPath, Bytes>, files: I, removed: &[VirtualPath]) -> Result<(), TypstError>
where I: ParallelIterator<Item = Result<File, TypstError>> {
    let files = files.collect::<Result<Vec<_>, _>>()?;
    removed.iter().for_each(|path| {
        store.remove(path);
    });
    store.extend(files.into_iter().map(|file| (file.path, file.bytes)));
    Ok(())
}
