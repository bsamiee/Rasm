use core::assert_matches;
use core::panic::Location;
use std::sync::Arc;

use krilla::configure::{Accessibility, Archival};
use kurbo::{Rect, Size};
use lopdf::Object;
use moxcms::ColorProfile;
use pdf_oxide::compliance::{ConversionConfig, PdfALevel, PdfUaLevel, PdfXLevel};
use pdf_writer::{Pdf, Ref};
use rasm_drawing::pages::Page;
use rasm_pdf::authoring::standards::{Press, Standards};
use rasm_pdf::authoring::{Options, author};
use rasm_pdf::conformance::{OutputIntent, Standard, Verdict, claims, convert, validate};
use rasm_pdf::{Document, PdfError};
use roxmltree::Node;
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{base_options, cmyk_intent, filled_layer, has_name, raw_pages, simple_page};

// --- [VALUES] --------------------------------------------------------------------------

const PDFA: &str = "http://www.aiim.org/pdfa/ns/id/";

const PDFX: &str = "http://www.npes.org/pdfx/ns/id/";

// --- [OPERATIONS] ----------------------------------------------------------------------

fn metadata(pdf: &lopdf::Document) -> Result<Vec<u8>, Failure> { Ok(pdf.catalog()?.get_deref(b"Metadata", pdf)?.as_stream()?.get_plain_content()?) }

fn property<'tree>(root: Node<'tree, '_>, namespace: &str, name: &str) -> Result<&'tree str, Failure> {
    root.descendants().find_map(|node| node.attribute((namespace, name)).or_else(|| node.text().filter(|_| node.has_tag_name((namespace, name))))).ok_or(Failure::Missing(Location::caller()))
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn document_with_metadata(packet: &[u8]) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [120.0, 90.0], [b"0.1 0.3 0.6 rg 10 40 50 40 re f"], |_, _| {})?;
    let metadata = ids.bump();
    pdf.metadata(metadata, packet);
    pdf.catalog(ids.bump()).pages(tree).metadata(metadata);
    Ok(Document::new(pdf.finish(), None)?)
}

fn drawing() -> Result<Page, Failure> { simple_page(Size::new(120.0, 90.0), vec![filled_layer("Body".into(), [(Rect::new(10.0, 10.0, 60.0, 50.0), [0.1, 0.3, 0.6])])?]) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STANDARD_OPTIONS]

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

// --- [AUTHORING]

#[test]
fn accessibility_authoring_declares_pdfua1_and_tags_graphics() -> Result<(), Failure> {
    const PDFUA: &str = "http://www.aiim.org/pdfua/ns/id/";
    let base = base_options()?.clone();
    let options = Options { standards: Standards { accessibility: Some(Accessibility::UA1), .. }, metadata: base.metadata.language("en".to_owned()), ..base };
    let pdf = author([drawing()?], &options)?;
    let raw = lopdf::Document::load_mem(pdf.bytes())?;

    let bytes = metadata(&raw)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    assert_eq!(property(xmp.root(), PDFUA, "part")?, "1");
    assert_eq!(claims(&pdf)?, vec![Standard::Accessibility(PdfUaLevel::Ua1)]);

    let catalog = raw.catalog()?;
    let tree = catalog.get_deref(b"StructTreeRoot", &raw)?.as_dict()?;
    assert_eq!(tree.get(b"Type")?.as_name()?, b"StructTreeRoot");
    assert!(catalog.get_deref(b"MarkInfo", &raw)?.as_dict()?.get(b"Marked")?.as_bool()?);
    let figure = raw
        .objects
        .values()
        .find_map(|object| match object {
            Object::Dictionary(structure) if has_name(structure, b"S", b"Figure") => Some(structure),
            _ => None,
        })
        .ok_or(Location::caller())?;
    assert_eq!(lopdf::decode_text_string(figure.get(b"Alt")?)?, "Body");
    assert_matches!(&validate(&pdf, [Standard::Accessibility(PdfUaLevel::Ua1)])?, [Verdict::Accessibility(result)] if result.level == PdfUaLevel::Ua1 && result.is_compliant);
    Ok(())
}

#[test]
fn archival_authoring_declares_pdfa2b_and_validates() -> Result<(), Failure> {
    let options = Options { standards: Standards { archival: Some(Archival::A2_B), .. }, ..base_options()?.clone() };
    let pdf = author([drawing()?], &options)?;
    let bytes = metadata(pdf.structure()?)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    assert_eq!((property(xmp.root(), PDFA, "part")?, property(xmp.root(), PDFA, "conformance")?), ("2", "B"));
    assert_eq!(claims(&pdf)?, vec![Standard::Archival(PdfALevel::A2b)]);
    assert_matches!(&validate(&pdf, [Standard::Archival(PdfALevel::A2b)])?, [Verdict::Archival(result)] if result.level == PdfALevel::A2b && result.is_compliant);
    Ok(())
}

#[rstest]
#[case::x4(PdfXLevel::X4, "PDF/X-4", "1.6")]
#[case::x6(PdfXLevel::X6, "PDF/X-6", "2.0")]
fn press_authoring_declares_pdfx_and_embeds_four_channel_output_intent(#[case] level: PdfXLevel, #[case] identification: &str, #[case] version: &str) -> Result<(), Failure> {
    let intent = cmyk_intent()?;
    let options = Options { standards: Standards { press: Some(Press::new(level, intent.clone())?), .. }, ..base_options()?.clone() };
    let pdf = author([drawing()?], &options)?;
    let raw = lopdf::Document::load_mem(pdf.bytes())?;

    let bytes = metadata(&raw)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    assert_eq!(property(xmp.root(), PDFX, "GTS_PDFXVersion")?, identification);
    assert_eq!(claims(&pdf)?, vec![Standard::Press(level)]);
    assert_eq!(raw.version, version);

    let intents = raw.catalog()?.get_deref(b"OutputIntents", &raw)?.as_array()?;
    let output_intents = intents.iter().map(|reference| raw.dereference(reference)?.1.as_dict()).collect::<Result<Vec<_>, _>>()?;
    let press = output_intents.into_iter().find(|entry| has_name(entry, b"S", b"GTS_PDFX")).ok_or(Location::caller())?;
    let profile = press.get_deref(b"DestOutputProfile", &raw)?.as_stream()?;
    assert_eq!(profile.dict.get(b"N")?.as_i64()?, 4);
    assert_eq!(profile.get_plain_content()?.as_slice(), &*intent.data);
    assert_matches!(&validate(&pdf, [Standard::Press(level)])?, [Verdict::Press(result)] if result.level == level && result.is_compliant);
    Ok(())
}

#[test]
fn combined_pdfx4_pdfa2b_declares_pdfx_extension_schema_alongside_archival_schema() -> Result<(), Failure> {
    const EXTENSION: &str = "http://www.aiim.org/pdfa/ns/extension/";
    const SCHEMA: &str = "http://www.aiim.org/pdfa/ns/schema#";
    const PROPERTY: &str = "http://www.aiim.org/pdfa/ns/property#";
    const RDF: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
    let options = Options { standards: Standards { archival: Some(Archival::A2_B), press: Some(Press::new(PdfXLevel::X4, cmyk_intent()?)?), .. }, ..base_options()?.clone() };
    let combined = author([drawing()?], &options)?;
    let bytes = metadata(combined.structure()?)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    let root = xmp.root();
    assert_eq!((property(root, PDFA, "part")?, property(root, PDFA, "conformance")?, property(root, PDFX, "GTS_PDFXVersion")?), ("2", "B", "PDF/X-4"));
    let extension = root
        .descendants()
        .find(|node| node.has_tag_name((EXTENSION, "schemas")))
        .and_then(|node| node.children().find(|child| child.has_tag_name((RDF, "Bag"))))
        .and_then(|bag| bag.children().find(|child| child.has_tag_name((RDF, "li")) && property(*child, SCHEMA, "namespaceURI").ok() == Some(PDFX)))
        .ok_or(Location::caller())?;
    assert_eq!((property(extension, SCHEMA, "prefix")?, property(extension, PROPERTY, "name")?, property(extension, PROPERTY, "valueType")?), ("pdfxid", "GTS_PDFXVersion", "Text"));
    assert_eq!(claims(&combined)?, vec![Standard::Archival(PdfALevel::A2b), Standard::Press(PdfXLevel::X4)]);
    Ok(())
}

// --- [CONVERSION]

#[test]
fn conversion_retains_page_extent_and_adds_pdfa2b_identification() -> Result<(), Failure> {
    let plain = author([drawing()?], base_options()?)?;
    let (converted, report) = convert(&plain, PdfALevel::A2b, ConversionConfig::default())?;
    assert_eq!(report.level, PdfALevel::A2b);
    let page = converted.as_ref().pages().first().ok_or(Location::caller())?;
    assert_eq!(page.render_dimensions(), (120.0, 90.0));
    assert_eq!(claims(&converted)?, vec![Standard::Archival(PdfALevel::A2b)]);
    Ok(())
}

// --- [CLAIMS]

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
    assert_matches!(claims(&fixture).err(), Some(PdfError::Refused(errors)) if errors.len().get() == 2
        && matches!(&errors[0], (rasm_pdf::Subject::Metadata, PdfError::Claim { family: rasm_pdf::conformance::Family::Archival, claim }) if claim.as_ref() == "99Z")
        && matches!(&errors[1], (rasm_pdf::Subject::Metadata, PdfError::Claim { family: rasm_pdf::conformance::Family::Accessibility, claim }) if claim.as_ref() == "7"));
    Ok(())
}
