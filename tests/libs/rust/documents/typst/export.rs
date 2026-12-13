use core::assert_matches;
use core::num::NonZero;
use std::collections::BTreeMap;
use std::io::Cursor;
use std::sync::Arc;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use hayro_syntax::Pdf;
use hayro_syntax::object::DateTime;
use indexmap::IndexMap;
use itertools::Itertools as _;
use proptest::prelude::*;
use proptest::property_test;
use rasm_typst::{File, Raster, TypesetError, bundle, compile, paged, timestamp, write};
use rayon::iter::ParallelIterator as _;
use rstest::rstest;
use typst::layout::{Axes, PageRanges};
use typst::model::PagedFormat;
use typst::syntax::VirtualPath;
use typst::{Feature, Features};
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;
use validated::Validated;

use crate::fixture::{Failure, Missing, fixed_now, memory_project};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn page_source(pages: &[&str]) -> String { format!("#set page(width: 72pt, height: 48pt, margin: 4pt)\n{}", pages.iter().format("\n#pagebreak()\n")) }

#[test]
fn pdf_exports_all_pages_with_exact_media_boxes_and_utc_timestamp() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One", "Two"]))], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let options = BundleOptions { pdf: PdfOptions { timestamp: timestamp(&fixed_now()?), ..PdfOptions::default() }, ..BundleOptions::default() };
    let files = paged(&project, &warned.output, PagedFormat::Pdf, &options, &Raster::default(), &IndexMap::new()).ok().map_err(Failure::Errors)?.files.collect::<Result<Vec<_>, _>>()?;
    let [file] = files.try_into().map_err(|_| Failure::Missing(Missing::OnePdfArtifact))?;
    assert_eq!(file.path, VirtualPath::new("main.pdf")?);
    let parsed = Pdf::new(file.bytes.as_slice().to_vec()).map_err(|_| Failure::Missing(Missing::ValidPdf))?;
    assert_eq!(
        parsed
            .pages()
            .iter()
            .map(|page| {
                let bounds = page.media_box();
                (bounds.width(), bounds.height())
            })
            .collect::<Vec<_>>(),
        vec![(72.0, 48.0), (72.0, 48.0)]
    );
    assert_eq!(parsed.metadata().creation_date, Some(DateTime { year: 2026, month: 6, day: 15, hour: 12, minute: 30, second: 0, utc_offset_hour: 0, utc_offset_minute: 0 }));
    Ok(())
}

#[test]
fn selected_page_ranges_preserve_physical_page_number_in_file_path() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One", "Two", "Three"]))], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let second = NonZero::new(2);
    let options = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(vec![second..=second])), ..PdfOptions::default() }, ..BundleOptions::default() };
    let generated = paged(&project, &warned.output, PagedFormat::Svg, &options, &Raster::default(), &IndexMap::new()).ok().map_err(Failure::Errors)?.files.collect::<Result<Vec<_>, _>>()?;
    let [file] = generated.try_into().map_err(|_| Failure::Missing(Missing::OneSelectedSvgArtifact))?;
    assert_eq!(file.path, VirtualPath::new("main.2.svg")?);
    let direct = typst_svg::svg(&warned.output.pages()[1], &options.svg);
    assert_eq!(file.bytes.as_slice(), direct.as_bytes());
    Ok(())
}

#[test]
fn no_selected_pages_removes_prior_pdf_artifact() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One", "Two"]))], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let empty = IndexMap::new();
    let raster = Raster::default();
    let all = BundleOptions::default();
    let first = paged(&project, &warned.output, PagedFormat::Pdf, &all, &raster, &empty).ok().map_err(Failure::Errors)?;
    assert_eq!(first.cache.keys().map(VirtualPath::get_without_slash).collect::<Vec<_>>(), vec!["main.pdf"]);
    let options = BundleOptions { pdf: PdfOptions { page_ranges: Some(PageRanges::new(vec![])), ..PdfOptions::default() }, ..BundleOptions::default() };
    let selected = paged(&project, &warned.output, PagedFormat::Pdf, &options, &raster, &first.cache).ok().map_err(Failure::Errors)?;
    assert_eq!(selected.files.collect::<Result<Vec<_>, _>>()?, Vec::new());
    assert_eq!(selected.removed, vec![VirtualPath::new("main.pdf")?]);
    assert_eq!(selected.cache, IndexMap::new());
    Ok(())
}

#[rstest]
#[case::default(None, (144, 96), 5669)]
#[case::fit_both(Some(Axes::new(const { NonZero::new(36).unwrap() }, const { NonZero::new(24).unwrap() })), (36, 24), 1417)]
#[case::fit_height(Some(Axes::new(const { NonZero::new(80).unwrap() }, const { NonZero::new(20).unwrap() })), (30, 20), 1181)]
#[case::no_upscale(Some(Axes::new(const { NonZero::new(500).unwrap() }, const { NonZero::new(500).unwrap() })), (144, 96), 5669)]
fn png_dimensions_density_and_rgba_follow_page_scale(#[case] fit: Option<Axes<NonZero<u32>>>, #[case] wanted: (u32, u32), #[case] density: u32) -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One"]))], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let raster = Raster { fit, ..Raster::default() };
    let files = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &raster, &IndexMap::new()).ok().map_err(Failure::Errors)?.files.collect::<Result<Vec<_>, _>>()?;
    let [file] = files.try_into().map_err(|_| Failure::Missing(Missing::OnePngArtifact))?;
    let decoder = png::Decoder::new(Cursor::new(file.bytes.as_slice()));
    let mut reader = decoder.read_info()?;
    let info = reader.info();
    assert_eq!((info.width, info.height), wanted);
    assert_eq!((info.color_type, info.bit_depth), (png::ColorType::Rgba, png::BitDepth::Eight));
    assert_matches!(info.pixel_dims, Some(png::PixelDimensions { unit: png::Unit::Meter, xppu, yppu }) if xppu == density && yppu == density);
    let mut bytes = vec![0; reader.output_buffer_size().ok_or(Failure::Missing(Missing::PngOutputBuffer))?];
    let frame = reader.next_frame(&mut bytes)?;
    assert_eq!((frame.width, frame.height), wanted);
    Ok(())
}

#[test]
fn raster_budget_refuses_one_pixel_under_total() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One", "Two"]))], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let raster = Raster { budget: NonZero::new(27647), ..Raster::default() };
    let errors = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &raster, &IndexMap::new()).ok().err();
    assert_matches!(errors, Some(errors) if matches!(errors.first(), TypesetError::Budget { path, pixels: 27648, budget } if path.get_without_slash() == "main.typ" && budget.get() == 27647));
    Ok(())
}

#[test]
fn raster_budget_accepts_exact_total() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One", "Two"]))], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let raster = Raster { budget: NonZero::new(27648), ..Raster::default() };
    let files = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &raster, &IndexMap::new()).ok().map_err(Failure::Errors)?.files.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(files.into_iter().map(|file| file.path.get_without_slash().to_owned()).collect::<Vec<_>>(), vec!["main.1.png", "main.2.png"]);
    Ok(())
}

#[test]
fn raster_stride_limit_rejects_oversized_width_before_allocation() -> Result<(), Failure> {
    let project = memory_project("huge.typ", &[("huge.typ", "#set page(width: 600000000pt, height: 10pt, margin: 0pt)\nhi")], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let errors = paged(&project, &warned.output, PagedFormat::Png, &BundleOptions::default(), &Raster::default(), &IndexMap::new()).ok().err();
    assert_matches!(
        errors,
        Some(errors) if matches!(errors.first(), TypesetError::Raster { path, page, width: 1_200_000_000, height: 20 } if path.get_without_slash() == "huge.typ" && page.get() == 1)
    );
    Ok(())
}

#[test]
fn bundle_budget_counts_all_exported_png_files_but_not_pdf() -> Result<(), Failure> {
    let source = "\
#document(\"p1.png\")[#set page(width: 72pt, height: 48pt, margin: 4pt)\nOne]
#document(\"p2.png\")[#set page(width: 72pt, height: 48pt, margin: 4pt)\nTwo]
#document(\"doc.pdf\")[#set page(width: 72pt, height: 48pt, margin: 4pt)\nPDF]
";
    let project = memory_project("main.typ", &[("main.typ", source)], Features::from_iter([Feature::Bundle]))?;
    let warned = compile::<Bundle>(&project)?;
    let options = BundleOptions::default();
    assert_matches!(
        bundle(&project, &warned.output, &options, NonZero::new(27647)),
        Validated::Fail(errors) if matches!(errors.first(), TypesetError::Budget { pixels: 27648, .. })
    );
    let files = bundle(&project, &warned.output, &options, NonZero::new(27648)).ok().map_err(Failure::Errors)?;
    assert_eq!(files.keys().map(VirtualPath::get_without_slash).collect::<std::collections::BTreeSet<_>>(), std::collections::BTreeSet::from(["p1.png", "p2.png", "doc.pdf"]));
    Ok(())
}

#[test]
fn direct_bundle_budget_covers_all_pages_of_public_paged_document() -> Result<(), Failure> {
    let source = "#document(\"two.pdf\")[#set page(width: 72pt, height: 48pt, margin: 4pt)\nOne\n#pagebreak()\nTwo]";
    let project = memory_project("main.typ", &[("main.typ", source)], Features::from_iter([Feature::Bundle]))?;
    let mut compiled = compile::<Bundle>(&project)?.output;
    let (doc, extras) = match Arc::make_mut(&mut compiled.files).get_mut(&VirtualPath::new("two.pdf")?) {
        Some(BundleFile::Document(BundleDocument::Paged(doc, extras))) => Ok((doc, extras)),
        _ => Err(Failure::Missing(Missing::TwoPageDocument)),
    }?;
    assert_eq!(doc.pages().len(), 2);
    extras.format = PagedFormat::Png;
    assert_matches!(
        bundle(&project, &compiled, &BundleOptions::default(), NonZero::new(20000)),
        Validated::Fail(errors) if matches!(errors.first(), TypesetError::Budget { pixels: 27648, budget, .. } if budget.get() == 20000)
    );
    Ok(())
}

#[test]
fn write_creates_nested_folders_and_retains_other_outputs_on_failure() -> Result<(), Failure> {
    let folder = crate::fixture::tempdir()?;
    let dir = Dir::open_ambient_dir(folder.path(), ambient_authority())?;
    fs_err::write(folder.path().join("blocked"), "file")?;
    let good = File { path: VirtualPath::new("nested/output.bin")?, bytes: typst::foundations::Bytes::new(vec![0, 127, 255]) };
    let want = good.bytes.clone();
    let bad = File { path: VirtualPath::new("blocked/out.bin")?, bytes: typst::foundations::Bytes::new(vec![3]) };
    let result = write(&dir, vec![Ok(good), Ok(bad)]);
    assert_matches!(result, Validated::Fail(errors) if errors.len().get() == 1 && matches!(errors.first(), TypesetError::Write { path, .. } if path.get_without_slash() == "blocked/out.bin"));
    assert_eq!(fs_err::read(folder.path().join("nested/output.bin"))?, want.as_slice());
    Ok(())
}

#[test]
fn unchanged_document_has_no_new_or_removed_svg_artifacts() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", &page_source(&["One", "Two"]))], Features::default())?;
    let compiled = compile::<PagedDocument>(&project)?;
    let options = BundleOptions::default();
    let raster = Raster::default();
    let empty = IndexMap::new();
    let first = paged(&project, &compiled.output, PagedFormat::Svg, &options, &raster, &empty).ok().map_err(Failure::Errors)?;
    let second = paged(&project, &compiled.output, PagedFormat::Svg, &options, &raster, &first.cache).ok().map_err(Failure::Errors)?;
    assert_eq!(second.files.collect::<Result<Vec<_>, _>>()?, Vec::new());
    assert_eq!(second.removed, Vec::new());
    assert_eq!(second.cache, first.cache);
    assert_eq!(second.cache.keys().map(VirtualPath::get_without_slash).collect::<Vec<_>>(), vec!["main.1.svg", "main.2.svg"]);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 24, ..ProptestConfig::default() })]
fn incremental_paged_svg_cache_matches_direct_cold_export_over_page_edits(
    #[strategy = prop::collection::vec("[a-z]{1,6}", 1..5)] before: Vec<String>,
    #[strategy = prop::collection::vec("[a-z]{1,6}", 1..5)] after: Vec<String>,
) -> Result<(), TestCaseError> {
    let first_refs = before.iter().map(String::as_str).collect::<Vec<_>>();
    let second_refs = after.iter().map(String::as_str).collect::<Vec<_>>();
    let options = BundleOptions::default();
    let empty = IndexMap::new();
    let default_raster = Raster::default();
    let project_1 = memory_project("main.typ", &[("main.typ", &page_source(&first_refs))], Features::default()).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let doc_1 = compile::<PagedDocument>(&project_1).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let export_1 = paged(&project_1, &doc_1.output, PagedFormat::Svg, &options, &default_raster, &empty).ok().map_err(|error| TestCaseError::fail(error.first().to_string()))?;
    let mut store = export_1
        .files
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| TestCaseError::fail(error.to_string()))?
        .into_iter()
        .map(|file| (file.path.get_without_slash().to_owned(), file.bytes.as_slice().to_vec()))
        .collect::<BTreeMap<_, _>>();
    let project_2 = memory_project("main.typ", &[("main.typ", &page_source(&second_refs))], Features::default()).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let doc_2 = compile::<PagedDocument>(&project_2).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let export_2 = paged(&project_2, &doc_2.output, PagedFormat::Svg, &options, &default_raster, &export_1.cache).ok().map_err(|error| TestCaseError::fail(error.first().to_string()))?;
    export_2.removed.iter().for_each(|removed| {
        store.remove(removed.get_without_slash());
    });
    export_2.files.collect::<Result<Vec<_>, _>>().map_err(|error| TestCaseError::fail(error.to_string()))?.into_iter().for_each(|file| {
        store.insert(file.path.get_without_slash().to_owned(), file.bytes.as_slice().to_vec());
    });
    let cold = doc_2.output.pages().iter().enumerate().map(|(index, page)| (format!("main.{}.svg", index + 1), typst_svg::svg(page, &options.svg).into_bytes())).collect::<BTreeMap<_, _>>();
    prop_assert_eq!(store, cold);
    Ok(())
}
