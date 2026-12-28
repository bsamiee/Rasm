use std::io::Cursor;
use std::sync::Arc;

use office_oxide::DocumentFormat;
use pdf_oxide::PdfDocument;
use pdf_oxide::converters::office::{Margins, OfficeConfig, OfficeConverter};
use rasm_pdf::Document;
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::document(DocumentFormat::Docx, PdfDocument::to_docx_bytes_flow, OfficeConverter::convert_docx_bytes)]
#[case::presentation(DocumentFormat::Pptx, PdfDocument::to_pptx_bytes_flow, OfficeConverter::convert_pptx_bytes)]
#[case::workbook(DocumentFormat::Xlsx, PdfDocument::to_xlsx_bytes_flow, OfficeConverter::convert_xlsx_bytes)]
fn edited_text_returns_from_office_without_temporary_files(
    #[case] format: DocumentFormat,
    #[case] export: fn(&PdfDocument) -> pdf_oxide::Result<Vec<u8>>,
    #[case] import: fn(&OfficeConverter, &[u8]) -> pdf_oxide::Result<Vec<u8>>,
) -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 12 Tf 10 65 Td (Original) Tj ET"])?;
    let (document, count) = document.edit(|editor| editor.replace_page_text(0, "Original", "Estimate"))?;
    assert_eq!(count, 1);
    let bytes: Arc<[u8]> = export(&document.engine()?)?.into();
    let office = office_oxide::Document::from_reader(Cursor::new(Arc::clone(&bytes)), format)?;
    assert_eq!(office.format(), format);
    assert!(office.plain_text().contains("Estimate"));
    let converter = OfficeConverter::with_config(OfficeConfig { margins: Margins::none(), ..OfficeConfig::default() });
    let reopened = Document::new(import(&converter, &bytes)?, None)?;
    assert!(reopened.engine()?.extract_text(0)?.contains("Estimate"));
    Ok(())
}

#[test]
fn positioned_word_roundtrip_retains_page_boundaries() -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 10 Tf 12 60 Td (Index) Tj ET", b"BT /F1 10 Tf 12 60 Td (Annex) Tj ET"])?;
    let word = document.engine()?.to_docx_bytes_layout()?;
    let reopened = Document::new(OfficeConverter::new().convert_docx_bytes(&word)?, None)?;
    assert_eq!(reopened.page_count(), document.page_count());
    let reader = reopened.engine()?;
    assert!(reader.extract_text(0)?.contains("Index"));
    assert!(reader.extract_text(1)?.contains("Annex"));
    Ok(())
}
