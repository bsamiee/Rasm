use core::panic::Location;
use std::io::Cursor;
use std::sync::Arc;

use color::OpaqueColor;
use linebender_resource_handle::Blob;
use office_oxide::edit::EditableDocument;
use office_oxide::xlsx::edit::CellValue;
use office_oxide::{DocumentFormat, DocumentIR};
use pdf_oxide::PdfDocument;
use pdf_oxide::document::ReadingOrder;
use rasm_drafting::text::{Lettering, Typesetter};
use rasm_drawing::Color;
use rasm_pdf::authoring::office;
use rasm_pdf::extraction::text::pages;
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, frame};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::errors::Failure;
use crate::fixtures::{base_options, raster, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn transcribed(source: DocumentIR) -> Result<Document, Failure> {
    let family = "Libertinus Serif";
    let fonts = typst_kit::fonts::embedded().filter_map(|(font, info)| (info.family == family).then(|| Blob::new(Arc::new(font.data().clone()))));
    let mut typesetter = Typesetter::new(fonts, [], []).map_err(|_| Location::caller())?;
    let lettering = Lettering { family: family.into(), size: StrictlyPositiveFinite::new(8.0)?, color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. };
    Ok(office::text(&mut typesetter, &lettering, base_options()?, source, [1, 1])?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::document(DocumentFormat::Docx, PdfDocument::to_docx_bytes_flow)]
#[case::presentation(DocumentFormat::Pptx, PdfDocument::to_pptx_bytes_flow)]
#[case::workbook(DocumentFormat::Xlsx, PdfDocument::to_xlsx_bytes_flow)]
fn edited_text_returns_from_office_without_temporary_files(#[case] format: DocumentFormat, #[case] export: fn(&PdfDocument) -> pdf_oxide::Result<Vec<u8>>) -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 12 Tf 10 65 Td (Original) Tj ET"])?;
    let (document, count) = document.edit(|editor| editor.replace_page_text(0, "Original", "Estimate"))?;
    assert_eq!(count, 1);
    let bytes = export(&document.engine()?)?;
    let mut edit = EditableDocument::from_reader(Cursor::new(&bytes), format)?;
    let office = office_oxide::Document::from_reader(Cursor::new(bytes), format)?;
    assert_eq!(office.format(), format);
    assert!(office.plain_text().contains("Estimate"));
    let revised = "Estimate révisé";
    match format {
        DocumentFormat::Xlsx => edit.set_cell(0, "A1", CellValue::String(revised.to_owned()))?,
        _ => assert_eq!(edit.replace_text("Estimate", revised)?, 1),
    }
    let mut updated = Cursor::new(Vec::new());
    edit.write_to(&mut updated)?;
    let reopened = transcribed(office_oxide::Document::from_reader(Cursor::new(updated.into_inner()), format)?.to_ir())?;
    assert_eq!(reopened.page_count(), document.page_count());
    assert_eq!(reopened.engine()?.extract_text(0)?.trim(), revised);
    let proof = Renderer::new(&reopened, &raster(72.0)?)?.render(0, None)?;
    assert!(proof.image.pixels().any(|pixel| pixel[0] < 128));
    Ok(())
}

#[test]
fn positioned_word_roundtrip_retains_page_boundaries() -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 10 Tf 12 60 Td (Index) Tj ET", b"BT /F1 10 Tf 12 60 Td (Annex) Tj ET"])?;
    let word = document.engine()?.to_docx_bytes_layout()?;
    let reopened = transcribed(office_oxide::Document::from_reader(Cursor::new(word), DocumentFormat::Docx)?.to_ir())?;
    assert_eq!(reopened.page_count(), document.page_count());
    let text = pages(&reopened, [0, 1], ReadingOrder::ContentStream)?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(text.iter().map(AsRef::as_ref).collect::<Vec<_>>(), ["Index", "Annex"]);
    text.iter().try_for_each(|page| {
        assert_eq!(page.size, frame(document.page(page.index)?).1);
        let [start, ..] = page.regions(0..1).next().ok_or(Location::caller())?;
        approx::assert_abs_diff_eq!(start.x, 12.0, epsilon = 1.0);
        Ok::<_, Failure>(())
    })?;
    Ok(())
}
