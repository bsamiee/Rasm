use core::assert_matches;
use core::panic::Location;
use std::sync::Arc;

use krilla::configure::{Accessibility, Archival};
use krilla::tagging::Tag;
use kurbo::{Rect, Size};
use lopdf::Object;
use moxcms::ColorProfile;
use pdf_oxide::compliance::{ComplianceStatus, ConversionConfig, ErrorCode, PdfALevel, PdfUaLevel, PdfXLevel};
use pdf_writer::{Pdf, Ref};
use rasm_drawing::pages::Page;
use rasm_pdf::authoring::standards::{Press, Standards};
use rasm_pdf::authoring::{Options, Structure, author};
use rasm_pdf::conformance::{OutputIntent, Standard, Verdict, claims, convert, validate};
use rasm_pdf::{Document, PdfError};
use roxmltree::Node;
use rstest::rstest;
use xmp_writer::XmpWriter;

use crate::errors::Failure;
use crate::fixtures::{base_options, cmyk_intent, filled_layer, has_name, raw_pages, raw_pdf, simple_page};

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
    let description = "Blue rectangle inside a landscape page";
    let options = Options {
        standards: Standards { accessibility: Some(Accessibility::UA1), .. },
        metadata: base.metadata.language("en".to_owned()),
        structure: vec![Structure::Group { tag: Tag::Figure(Some(description.to_owned())).into(), children: vec![Structure::Element { page: 0, layer: 0, index: 0 }] }],
        ..base
    };
    let pdf = author([drawing()?], &options)?;
    let raw = lopdf::Document::load_mem(pdf.bytes())?;

    let bytes = metadata(&raw)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    assert_eq!(property(xmp.root(), PDFUA, "part")?, "1");
    assert_eq!(claims(&pdf)?.collect::<Result<Vec<_>, _>>()?, vec![Standard::Accessibility(PdfUaLevel::Ua1)]);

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
    assert_eq!(lopdf::decode_text_string(figure.get(b"Alt")?)?, description);
    assert_matches!(&validate(&pdf, [Standard::Accessibility(PdfUaLevel::Ua1)])?, [Verdict::Accessibility(result)] if result.level == PdfUaLevel::Ua1 && result.status == ComplianceStatus::Incomplete && result.errors.is_empty());
    Ok(())
}

#[test]
fn archival_authoring_declares_pdfa2b_and_validates() -> Result<(), Failure> {
    let options = Options { standards: Standards { archival: Some(Archival::A2_B), .. }, ..base_options()?.clone() };
    let pdf = author([drawing()?], &options)?;
    let bytes = metadata(pdf.structure()?)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    assert_eq!((property(xmp.root(), PDFA, "part")?, property(xmp.root(), PDFA, "conformance")?), ("2", "B"));
    assert_eq!(claims(&pdf)?.collect::<Result<Vec<_>, _>>()?, vec![Standard::Archival(Archival::A2_B)]);
    assert_matches!(&validate(&pdf, [Standard::Archival(Archival::A2_B)])?, [Verdict::Archival(result)] if result.level == PdfALevel::A2b && result.status == ComplianceStatus::Incomplete && result.errors.is_empty());
    Ok(())
}

#[rstest]
#[case::x4(PdfXLevel::X4, "PDF/X-4", "1.6")]
#[case::x6(PdfXLevel::X6, "PDF/X-6", "2.0")]
fn press_authoring_declares_pdfx_and_embeds_four_channel_output_intent(#[case] level: PdfXLevel, #[case] identification: &str, #[case] version: &str) -> Result<(), Failure> {
    let intent = cmyk_intent()?;
    let mut press = Press::new(level, intent.clone())?;
    press.trapped = level == PdfXLevel::X6;
    let expected_trapping = match press.trapped {
        true => "True",
        false => "False",
    };
    let options = Options { standards: Standards { press: Some(press), .. }, ..base_options()?.clone() };
    let pdf = author([drawing()?], &options)?;
    let raw = lopdf::Document::load_mem(pdf.bytes())?;

    let bytes = metadata(&raw)?;
    let xmp = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    assert_eq!(property(xmp.root(), PDFX, "GTS_PDFXVersion")?, identification);
    assert_eq!(property(xmp.root(), PDFX, "rev").ok(), (level == PdfXLevel::X6).then_some("2020"));
    assert_eq!(property(xmp.root(), "http://ns.adobe.com/pdf/1.3/", "Trapped")?, expected_trapping);
    assert_eq!(claims(&pdf)?.collect::<Result<Vec<_>, _>>()?, vec![Standard::Press(level)]);
    assert_eq!(raw.version, version);

    let intents = raw.catalog()?.get_deref(b"OutputIntents", &raw)?.as_array()?;
    let output_intents = intents.iter().map(|reference| raw.dereference(reference)?.1.as_dict()).collect::<Result<Vec<_>, _>>()?;
    let press = output_intents.into_iter().find(|entry| has_name(entry, b"S", b"GTS_PDFX")).ok_or(Location::caller())?;
    let profile = press.get_deref(b"DestOutputProfile", &raw)?.as_stream()?;
    assert_eq!(profile.dict.get(b"N")?.as_i64()?, 4);
    assert_eq!(profile.get_plain_content()?.as_slice(), &*intent.data);
    assert_matches!(&validate(&pdf, [Standard::Press(level)])?, [Verdict::Press(result)] if result.level == level && result.status == ComplianceStatus::Incomplete && result.errors.is_empty());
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
    assert_eq!(claims(&combined)?.collect::<Result<Vec<_>, _>>()?, vec![Standard::Archival(Archival::A2_B), Standard::Press(PdfXLevel::X4)]);
    Ok(())
}

// --- [CONVERSION]

#[test]
fn conversion_retains_page_extent_and_adds_pdfa2b_identification() -> Result<(), Failure> {
    let plain = author([drawing()?], base_options()?)?;
    let (converted, report) = convert(&plain, Archival::A2_B, ConversionConfig::default())?;
    assert_eq!(report.level, PdfALevel::A2b);
    assert!(report.success, "{report:?}");
    assert_eq!(report.validation.status, ComplianceStatus::Incomplete);
    let converted = converted.ok_or(Location::caller())?;
    let page = converted.as_ref().pages().first().ok_or(Location::caller())?;
    assert_eq!(page.render_dimensions(), (120.0, 90.0));
    assert_eq!(claims(&converted)?.collect::<Result<Vec<_>, _>>()?, vec![Standard::Archival(Archival::A2_B)]);
    Ok(())
}

#[test]
fn conversion_replaces_wrong_archival_identification_and_keeps_the_creator_sequence() -> Result<(), Failure> {
    const DC: &str = "http://purl.org/dc/elements/1.1/";
    const RDF: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
    let original = author([drawing()?], base_options()?)?;
    let (source, ()) = rasm_pdf::metadata::edit(&original, |metadata| {
        let mut writer = XmpWriter::new();
        writer.pdfa_part(3).pdfa_conformance("B").creator(["Esther", "Hina"]);
        metadata.xmp.as_mut().ok_or_else(|| lopdf::Error::DictKey("Metadata".to_owned()))?.merge(writer)
    })?;
    let (converted, report) = convert(&source, Archival::A2_B, ConversionConfig::default())?;
    assert!(report.success, "{report:?}");
    let converted = converted.ok_or(Location::caller())?;
    assert_eq!(claims(&converted)?.collect::<Result<Vec<_>, _>>()?, [Standard::Archival(Archival::A2_B)]);
    let bytes = metadata(converted.structure()?)?;
    let xml = roxmltree::Document::parse(str::from_utf8(&bytes)?)?;
    let creator = xml.descendants().find(|node| node.has_tag_name((DC, "creator"))).ok_or(Location::caller())?;
    assert_eq!(creator.descendants().filter(|node| node.has_tag_name((RDF, "li"))).filter_map(|node| node.text()).collect::<Vec<_>>(), ["Esther", "Hina"]);
    Ok(())
}

#[test]
fn conversion_without_font_embedding_returns_diagnostics_without_an_archival_document() -> Result<(), Failure> {
    let source = raw_pdf([b"BT /F1 12 Tf 10 20 Td (Document text) Tj ET"])?;
    let (converted, report) = convert(&source, Archival::A2_B, ConversionConfig::default().embed_fonts(false))?;
    assert!(converted.is_none() && !report.success);
    assert!(report.validation.errors.iter().any(|error| error.code == ErrorCode::FontNotEmbedded));
    assert!(claims(&source)?.next().is_none());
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
    assert_eq!(claims(&fixture)?.collect::<Result<Vec<_>, _>>()?, vec![Standard::Archival(Archival::A2_B), Standard::Accessibility(PdfUaLevel::Ua1)]);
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
    let findings = claims(&fixture)?.collect::<Vec<_>>();
    assert_matches!(findings.as_slice(), [
        Err(PdfError::Claim { family: rasm_pdf::conformance::Family::Archival, claim: archival }),
        Err(PdfError::Claim { family: rasm_pdf::conformance::Family::Accessibility, claim: accessibility }),
    ] if archival.as_ref() == "part=99, conformance=Z" && accessibility.as_ref() == "part=7");
    Ok(())
}

#[rstest]
#[case::standard("", Archival::A4)]
#[case::attachment("F", Archival::A4F)]
#[case::engineering("E", Archival::A4E)]
fn pdfa4_claims_are_recognized_without_a_native_validation_report(#[case] conformance: &str, #[case] level: Archival) -> Result<(), Failure> {
    let fixture = document_with_metadata(
        format!(r#"<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:a="{PDFA}"><rdf:Description rdf:about="" a:part="4" a:conformance="{conformance}" a:rev="2020"/></rdf:RDF>"#).as_bytes(),
    )?;
    let standard = Standard::Archival(level);
    assert_eq!(claims(&fixture)?.collect::<Result<Vec<_>, _>>()?, vec![standard]);
    assert_matches!(validate(&fixture, [standard])?.as_slice(), [Verdict::Unsupported(archival)] if *archival == standard);
    Ok(())
}

#[test]
fn identification_is_scoped_to_one_subject_and_records_conflicting_values() -> Result<(), Failure> {
    let fixture = document_with_metadata(
        br##"<x:xmpmeta xmlns:x="adobe:ns:meta/">
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:a="http://www.aiim.org/pdfa/ns/id/" xmlns:u="http://www.aiim.org/pdfua/ns/id/" xmlns:t="urn:tools">
                <r:Description r:about="#not-document" a:part="3" a:conformance="B"/>
                <r:Description r:about="" a:part="2" u:part="2">
                    <a:conformance>B</a:conformance><u:rev>2024</u:rev>
                    <t:record r:parseType="Resource"><a:part>1</a:part></t:record>
                </r:Description>
                <r:Description a:conformance="U"/>
            </r:RDF>
        </x:xmpmeta>"##,
    )?;
    assert_matches!(claims(&fixture)?.collect::<Vec<_>>().as_slice(), [
        Err(PdfError::Claim { family: rasm_pdf::conformance::Family::Archival, claim }),
        Ok(Standard::Accessibility(PdfUaLevel::Ua2)),
    ] if claim.contains("conformance=B / U"));
    Ok(())
}

#[test]
fn dated_revisions_are_distinct_from_supported_editions() -> Result<(), Failure> {
    let fixture = document_with_metadata(
        br#"<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
            xmlns:a="http://www.aiim.org/pdfa/ns/id/" xmlns:u="http://www.aiim.org/pdfua/ns/id/" xmlns:x="http://www.npes.org/pdfx/ns/id/">
            <rdf:Description a:part="4" a:rev="2099" u:part="2" u:rev="2099" x:GTS_PDFXVersion="PDF/X-6" x:rev="2099"/>
        </rdf:RDF>"#,
    )?;
    let findings = claims(&fixture)?.collect::<Vec<_>>();
    assert_eq!(findings.len(), 3);
    assert!(findings.iter().all(|finding| matches!(finding, Err(PdfError::Claim { claim, .. }) if claim.contains("rev=2099"))));
    Ok(())
}

#[rstest]
#[case::pdfx_one(None)]
#[case::pdfx_one_a(Some("PDF/X-1a:2001"))]
fn legacy_press_claim_uses_the_distinct_conformance_entry(#[case] conformance: Option<&str>) -> Result<(), Failure> {
    let (document, ()) = rasm_pdf::metadata::edit(&raw_pdf([b""])?, |metadata| {
        let mut info = lopdf::dictionary! { b"GTS_PDFXVersion" => lopdf::text_string("PDF/X-1:2001") };
        conformance.map(|value| info.set(b"GTS_PDFXConformance", lopdf::text_string(value)));
        metadata.information = Some(info);
        Ok(())
    })?;
    let findings = claims(&document)?.collect::<Vec<_>>();
    match conformance {
        None => assert_matches!(findings.as_slice(), [Err(PdfError::Claim { family: rasm_pdf::conformance::Family::Press, claim })] if claim.as_ref() == "PDF/X-1:2001"),
        Some(_) => assert_matches!(findings.as_slice(), [Ok(Standard::Press(PdfXLevel::X1a2001))]),
    }
    Ok(())
}
