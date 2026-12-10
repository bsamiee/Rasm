use core::assert_matches;
use std::sync::Arc;

use krilla::configure::{Accessibility, Archival};
use kurbo::{Rect, Size};
use moxcms::ColorProfile;
use nonempty_collections::nev;
use pdf_oxide::compliance::{ConversionConfig, PdfALevel, PdfUaLevel, PdfXLevel};
use rasm_drawing::pages::{Layer, Page};
use rasm_pdf::{OutputIntent, PdfError, Press, Standard, Standards, Verdict, author, claims, convert, validate};
use roxmltree::Node;
use rstest::rstest;

use crate::{Failure, base_options, cmyk_intent, rect_fill, simple_page};

// --- [CONSTANTS] ------------------------------------------------------------------------

const PDFA: &str = "http://www.aiim.org/pdfa/ns/id/";
const PDFUA: &str = "http://www.aiim.org/pdfua/ns/id/";
const PDFX: &str = "http://www.npes.org/pdfx/ns/id/";
const EXTENSION: &str = "http://www.aiim.org/pdfa/ns/extension/";
const SCHEMA: &str = "http://www.aiim.org/pdfa/ns/schema#";
const PROPERTY: &str = "http://www.aiim.org/pdfa/ns/property#";
const RDF: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";

// --- [OPERATIONS] -----------------------------------------------------------------------

fn drawing() -> Result<Page, Failure> {
    simple_page(Size::new(120.0, 90.0), vec![Layer { name: Arc::from("Body"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 60.0, 50.0), [0.1, 0.3, 0.6])?], .. }])
}

fn metadata(document: &rasm_pdf::Document) -> Result<Vec<u8>, Failure> {
    let pdf = lopdf::Document::load_mem(document.data().as_ref())?;
    Ok(pdf.catalog()?.get_deref(b"Metadata", &pdf)?.as_stream()?.get_plain_content()?)
}

fn document_with_metadata(packet: &[u8]) -> Result<rasm_pdf::Document, Failure> {
    let plain = author(nev![drawing()?], &base_options()?)?;
    let mut raw = lopdf::Document::load_mem(plain.data().as_ref())?;
    let id = raw.catalog()?.get(b"Metadata")?.as_reference()?;
    raw.get_object_mut(id)?.as_stream_mut()?.set_plain_content(packet.to_vec());
    let mut bytes = Vec::new();
    raw.save_to(&mut bytes)?;
    Ok(rasm_pdf::Document::new(bytes, None)?)
}

fn property<'tree>(root: Node<'tree, '_>, namespace: &str, name: &str) -> Result<&'tree str, Failure> {
    root.descendants().find_map(|node| node.attribute((namespace, name)).or_else(|| node.text().filter(|_| node.has_tag_name((namespace, name))))).ok_or(Failure::Missing("XMP property"))
}

#[test]
fn output_intent_rejects_rgb_profile() -> Result<(), Failure> {
    let srgb_bytes = Arc::from(ColorProfile::new_srgb().encode()?);
    assert_matches!(OutputIntent::new(srgb_bytes), Err(PdfError::Intent));
    Ok(())
}

#[test]
fn press_refuses_unsupported_pdfx1a() -> Result<(), Failure> {
    assert_matches!(Press::new(PdfXLevel::X1a2001, cmyk_intent()?), Err(PdfError::Press(PdfXLevel::X1a2001)));
    Ok(())
}

#[test]
fn archival_authoring_declares_pdfa2b_and_validates() -> Result<(), Failure> {
    let options = rasm_pdf::Options { standards: Standards { archival: Some(Archival::A2_B), .. }, ..base_options()? };
    let pdf = author(nev![drawing()?], &options)?;
    let bytes = metadata(&pdf)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes).map_err(|_| Failure::Missing("UTF-8 XMP"))?)?;
    assert_eq!((property(xmp.root(), PDFA, "part")?, property(xmp.root(), PDFA, "conformance")?), ("2", "B"));
    assert_eq!(claims(&pdf)?, vec![Standard::Archival(PdfALevel::A2b)]);
    assert_matches!(validate(&pdf, [Standard::Archival(PdfALevel::A2b)])?.as_slice(), [Verdict::Archival(result)] if result.level == PdfALevel::A2b && result.is_compliant);
    Ok(())
}

#[test]
fn accessibility_authoring_declares_pdfua1_and_tags_graphics() -> Result<(), Failure> {
    let base = base_options()?;
    let options = rasm_pdf::Options { standards: Standards { accessibility: Some(Accessibility::UA1), .. }, metadata: base.metadata.language("en".to_owned()), ..base };
    let pdf = author(nev![drawing()?], &options)?;
    let bytes = metadata(&pdf)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes).map_err(|_| Failure::Missing("UTF-8 XMP"))?)?;
    assert_eq!(property(xmp.root(), PDFUA, "part")?, "1");
    assert_eq!(claims(&pdf)?, vec![Standard::Accessibility(PdfUaLevel::Ua1)]);
    let raw = lopdf::Document::load_mem(pdf.data().as_ref())?;
    let catalog = raw.catalog()?;
    let tree = catalog.get_deref(b"StructTreeRoot", &raw)?.as_dict()?;
    assert_eq!(tree.get(b"Type")?.as_name()?, b"StructTreeRoot");
    assert!(catalog.get_deref(b"MarkInfo", &raw)?.as_dict()?.get(b"Marked")?.as_bool()?);
    let figure = raw
        .objects
        .values()
        .filter_map(|object| object.as_dict().ok())
        .find(|structure| structure.get(b"S").and_then(lopdf::Object::as_name).ok() == Some(b"Figure"))
        .ok_or(Failure::Missing("accessible figure tag"))?;
    assert_eq!(lopdf::decode_text_string(figure.get(b"Alt")?)?, "Body");
    assert_matches!(validate(&pdf, [Standard::Accessibility(PdfUaLevel::Ua1)])?.as_slice(), [Verdict::Accessibility(result)] if result.level == PdfUaLevel::Ua1 && result.is_compliant);
    Ok(())
}

#[rstest]
#[case::x4(PdfXLevel::X4, "PDF/X-4", "1.6")]
#[case::x6(PdfXLevel::X6, "PDF/X-6", "2.0")]
fn press_authoring_declares_pdfx_and_embeds_four_channel_output_intent(#[case] level: PdfXLevel, #[case] identification: &str, #[case] version: &str) -> Result<(), Failure> {
    let intent = cmyk_intent()?;
    let options = rasm_pdf::Options { standards: Standards { press: Some(Press::new(level, intent.clone())?), .. }, ..base_options()? };
    let pdf = author(nev![drawing()?], &options)?;
    let bytes = metadata(&pdf)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes).map_err(|_| Failure::Missing("UTF-8 XMP"))?)?;
    assert_eq!(property(xmp.root(), PDFX, "GTS_PDFXVersion")?, identification);
    assert_eq!(claims(&pdf)?, vec![Standard::Press(level)]);
    let raw = lopdf::Document::load_mem(pdf.data().as_ref())?;
    assert_eq!(raw.version, version);
    let intents = raw.catalog()?.get_deref(b"OutputIntents", &raw)?.as_array()?;
    let press = intents
        .iter()
        .filter_map(|reference| raw.dereference(reference).ok()?.1.as_dict().ok())
        .find(|entry| entry.get(b"S").and_then(lopdf::Object::as_name).ok() == Some(b"GTS_PDFX"))
        .ok_or(Failure::Missing("PDF/X output intent"))?;
    let profile = press.get_deref(b"DestOutputProfile", &raw)?.as_stream()?;
    assert_eq!(profile.dict.get(b"N")?.as_i64()?, 4);
    assert_eq!(profile.get_plain_content()?.as_slice(), AsRef::<[u8]>::as_ref(&intent));
    assert_matches!(validate(&pdf, [Standard::Press(level)])?.as_slice(), [Verdict::Press(result)] if result.level == level && result.is_compliant);
    Ok(())
}

#[test]
fn combined_pdfx4_pdfa2b_declares_pdfx_extension_schema_alongside_archival_schema() -> Result<(), Failure> {
    let options = rasm_pdf::Options { standards: Standards { archival: Some(Archival::A2_B), press: Some(Press::new(PdfXLevel::X4, cmyk_intent()?)?), .. }, ..base_options()? };
    let combined = author(nev![drawing()?], &options)?;
    let bytes = metadata(&combined)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes).map_err(|_| Failure::Missing("UTF-8 XMP"))?)?;
    let root = xmp.root();
    assert_eq!((property(root, PDFA, "part")?, property(root, PDFA, "conformance")?, property(root, PDFX, "GTS_PDFXVersion")?), ("2", "B", "PDF/X-4"));
    let extension = root
        .descendants()
        .find(|node| node.has_tag_name((EXTENSION, "schemas")))
        .and_then(|node| node.children().find(|child| child.has_tag_name((RDF, "Bag"))))
        .and_then(|bag| bag.children().find(|child| child.has_tag_name((RDF, "li")) && property(*child, SCHEMA, "namespaceURI").ok() == Some(PDFX)))
        .ok_or(Failure::Missing("PDF/X identification extension schema"))?;
    assert_eq!((property(extension, SCHEMA, "prefix")?, property(extension, PROPERTY, "name")?, property(extension, PROPERTY, "valueType")?), ("pdfxid", "GTS_PDFXVersion", "Text"));
    assert_eq!(claims(&combined)?, vec![Standard::Archival(PdfALevel::A2b), Standard::Press(PdfXLevel::X4)]);
    Ok(())
}

#[test]
fn conversion_retains_page_extent_and_adds_pdfa2b_identification() -> Result<(), Failure> {
    let plain = author(nev![drawing()?], &base_options()?)?;
    let (converted, report) = convert(&plain, PdfALevel::A2b, ConversionConfig::default())?;
    assert_eq!(report.level, PdfALevel::A2b);
    let page = converted.pages().first().ok_or(Failure::Missing("converted page"))?;
    assert_eq!(page.render_dimensions(), (120.0, 90.0));
    assert_eq!(claims(&converted)?, vec![Standard::Archival(PdfALevel::A2b)]);
    Ok(())
}

#[test]
fn claims_resolve_namespaces_and_accept_element_or_attribute_identification() -> Result<(), Failure> {
    let fixture = document_with_metadata(
        br#"<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:a="http://www.aiim.org/pdfa/ns/id/" a:part="2">
                <a:conformance>B</a:conformance>
            </rdf:Description>
            <rdf:Description xmlns:u="http://www.aiim.org/pdfua/ns/id/" u:part="1"/>
        </rdf:RDF>"#,
    )?;
    assert_eq!(claims(&fixture)?, vec![Standard::Archival(PdfALevel::A2b), Standard::Accessibility(PdfUaLevel::Ua1)]);
    Ok(())
}

#[test]
fn claims_report_each_unsupported_identification() -> Result<(), Failure> {
    let fixture = document_with_metadata(
        br#"<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:a="http://www.aiim.org/pdfa/ns/id/" a:part="99" a:conformance="Z"/>
            <rdf:Description xmlns:u="http://www.aiim.org/pdfua/ns/id/" u:part="7"/>
        </rdf:RDF>"#,
    )?;
    let Err(PdfError::Refused(errors)) = claims(&fixture) else {
        return Err(Failure::Missing("unsupported identification refusals"));
    };
    assert_eq!(errors.len().get(), 2);
    assert_matches!(&errors[0], (rasm_pdf::Subject::Metadata, PdfError::Claim { family: rasm_pdf::Family::Archival, claim }) if claim.as_ref() == "99Z");
    assert_matches!(&errors[1], (rasm_pdf::Subject::Metadata, PdfError::Claim { family: rasm_pdf::Family::Accessibility, claim }) if claim.as_ref() == "7");
    Ok(())
}
