use core::iter;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{DEST_OUTPUT_PROFILE, INFO, METADATA, N, OUTPUT_CONDITION, OUTPUT_CONDITION_IDENTIFIER, OUTPUT_INTENT, OUTPUT_INTENTS, RANGE, S, TYPE};
use itertools::Itertools as _;
use krilla::SerializeSettings;
use krilla::configure::{Accessibility, Archival, ConfigurationBuilder, PdfVersion, ValidationError};
use lopdf::{Dictionary, Object, Stream, dictionary, text_string};
use moxcms::ProfileText;
use pdf_oxide::compliance::PdfXLevel;
use xot::{Element, NameId, Node, Xot};

use crate::conformance::{GTS_PDFX_VERSION, OutputIntent, PDFXID_NAMESPACE};
use crate::objects::stream_content;
use crate::{PdfError, Refusal};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Standards {
    pub archival: Option<Archival> = None,
    pub accessibility: Option<Accessibility> = None,
    pub press: Option<Press> = None,
}

#[derive(Debug, Clone)]
pub struct Press {
    pub mut(self) level: PdfXLevel,
    pub mut(self) intent: OutputIntent,
}

impl Press {
    pub fn new(level: PdfXLevel, intent: OutputIntent) -> Result<Self, PdfError> {
        (level.allows_transparency() && level.allows_layers() && !level.allows_external_icc() && !level.allows_external_graphics()).ok_or(PdfError::Press(level)).map(|()| Self { level, intent })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn settings(standards: &Standards) -> Result<SerializeSettings, PdfError> {
    let stated = |level: PdfXLevel| {
        [PdfVersion::Pdf14, PdfVersion::Pdf15, PdfVersion::Pdf16, PdfVersion::Pdf17, PdfVersion::Pdf20]
            .into_iter()
            .find(|version| version.as_str().strip_prefix("PDF ") == Some(level.required_pdf_version()))
            .ok_or(PdfError::Press(level))
    };
    let dated = standards.press.as_ref().map(|press| stated(press.level)).transpose()?.into_iter().fold(ConfigurationBuilder::new(), ConfigurationBuilder::with_version);
    let archived = standards.archival.into_iter().fold(dated, ConfigurationBuilder::with_archival_validator);
    let configuration = standards.accessibility.into_iter().fold(archived, ConfigurationBuilder::with_accessibility_validator).finish().map_err(PdfError::Configuration)?;
    Ok(SerializeSettings {
        configuration,
        no_device_cs: standards.press.is_some(),
        cmyk_profile: standards.press.as_ref().map(|press| press.intent.icc.clone()),
        enable_tagging: standards.accessibility.is_some() || configuration.validators().prohibits(&ValidationError::MissingTagging).is_some(),
        render_svg_glyph_fn: krilla_svg::render_svg_glyph,
        ..SerializeSettings::default()
    })
}

pub(crate) fn close(structure: &mut lopdf::Document, standards: &Standards) -> Result<(), PdfError> {
    const CUSTOM_CONDITION: &str = "Custom";
    const TRAPPED: &str = "Trapped";
    const UNTRAPPED: &str = "False";
    const RDF_NAMESPACE: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
    const PDF_NAMESPACE: &str = "http://ns.adobe.com/pdf/1.3/";
    const EXTENSION_NAMESPACE: &str = "http://www.aiim.org/pdfa/ns/extension/";
    const PDFX_EXTENSION_SCHEMA: &str = r#"<rdf:li xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:pdfaSchema="http://www.aiim.org/pdfa/ns/schema#"
    xmlns:pdfaProperty="http://www.aiim.org/pdfa/ns/property#" rdf:parseType="Resource">
    <pdfaSchema:schema>PDF/X Identification</pdfaSchema:schema>
    <pdfaSchema:namespaceURI>http://www.npes.org/pdfx/ns/id/</pdfaSchema:namespaceURI>
    <pdfaSchema:prefix>pdfxid</pdfaSchema:prefix>
    <pdfaSchema:property>
        <rdf:Seq>
            <rdf:li rdf:parseType="Resource">
                <pdfaProperty:category>internal</pdfaProperty:category>
                <pdfaProperty:description>Version of ISO 15930 (PDF/X)</pdfaProperty:description>
                <pdfaProperty:name>GTS_PDFXVersion</pdfaProperty:name>
                <pdfaProperty:valueType>Text</pdfaProperty:valueType>
            </rdf:li>
        </rdf:Seq>
    </pdfaSchema:property>
</rdf:li>"#;

    let older = standards.archival.is_some_and(|level| level.max() < PdfVersion::Pdf20);
    standards.press.as_ref().map_or(Ok(()), |press| {
        let condition = match &press.intent.profile.description {
            Some(ProfileText::PlainString(text)) => text.as_str(),
            Some(ProfileText::Localizable(strings)) => strings.first().map_or(CUSTOM_CONDITION, |string| string.value.as_str()),
            Some(ProfileText::Description(description)) => description.ascii_string.as_str(),
            None => CUSTOM_CONDITION,
        };
        let existing_profile = structure
            .objects
            .iter()
            .filter_map(|(&id, object)| match object {
                Object::Stream(stream) if stream.dict.has(RANGE) && matches!(stream.dict.as_hashmap().get(N), Some(Object::Integer(4))) => Some((id, stream)),
                _ => None,
            })
            .map(|(id, stream)| stream_content(stream).map(|bytes| (id, bytes)))
            .process_results(|mut profiles| profiles.find(|(_, bytes)| bytes.as_ref() == press.intent.data.as_ref()).map(|(id, _)| id))?;
        let destination = existing_profile.map_or_else(
            || {
                let mut stream = Stream::new(dictionary! { N => 4 }, press.intent.data.to_vec());
                stream.compress()?;
                structure.try_add_object(stream)
            },
            Ok,
        )?;

        let described = [
            (OUTPUT_CONDITION_IDENTIFIER, text_string(CUSTOM_CONDITION)),
            (OUTPUT_CONDITION, text_string(condition)),
            (INFO, text_string(condition)),
            (DEST_OUTPUT_PROFILE, Object::Reference(destination)),
        ]
        .into_iter()
        .collect::<Dictionary>();
        let catalog = structure.catalog()?;
        let mut existing = catalog.as_hashmap().get(OUTPUT_INTENTS).map(|value| structure.dereference(value)?.1.as_array().cloned()).transpose()?.unwrap_or_default();
        existing
            .iter()
            .map(Object::as_reference)
            .collect::<Result<Vec<_>, _>>()?
            .into_iter()
            .try_for_each(|intent| structure.get_dictionary_mut(intent).map(|dictionary| dictionary.as_hashmap_mut().extend(described.clone())))?;
        let press_intent = iter::chain([(TYPE.to_vec(), Object::Name(OUTPUT_INTENT.to_vec())), (S.to_vec(), Object::from("GTS_PDFX"))], described).collect::<Dictionary>();
        structure.catalog_mut()?.set(OUTPUT_INTENTS, {
            existing.push(press_intent.into());
            existing
        });

        (standards.archival.is_none() || older)
            .then(|| {
                let entry = structure.trailer.as_hashmap().get(INFO).map(Object::as_reference).transpose()?.map_or_else(
                    || {
                        let created = structure.try_add_object(Dictionary::new())?;
                        structure.trailer.set(INFO, created);
                        Ok::<_, lopdf::Error>(created)
                    },
                    Ok,
                )?;
                let information = structure.get_dictionary_mut(entry)?;
                information.set(GTS_PDFX_VERSION, text_string(press.level.gts_pdfx_version()));
                information.set(TRAPPED, UNTRAPPED);
                Ok::<_, lopdf::Error>(())
            })
            .transpose()?;

        let element = |xot: &Xot, root: Node, name: NameId| {
            xot.descendants(root)
                .find(|&node| xot.element(node).map(Element::name) == Some(name))
                .ok_or_else(|| PdfError::Named { name: Arc::from(xot.name_ns_str(name).0), refusal: Refusal::Metadata })
        };
        let metadata = structure.catalog()?.get(METADATA)?.as_reference()?;
        let packet = stream_content(structure.get_object(metadata)?.as_stream()?)?;
        let mut xot = Xot::new();
        let document = xot.parse(str::from_utf8(&packet)?).map_err(xot::Error::from)?;
        let rdf = xot.add_namespace(RDF_NAMESPACE);
        let description_name = xot.add_name_ns("Description", rdf);
        let description = element(&xot, document, description_name)?;
        [("pdfxid", PDFXID_NAMESPACE, GTS_PDFX_VERSION, press.level.xmp_version()), ("pdf", PDF_NAMESPACE, TRAPPED, UNTRAPPED)].into_iter().try_for_each(|(prefix, namespace, name, value)| {
            let (uri, declared) = (xot.add_namespace(namespace), xot.add_prefix(prefix));
            xot.set_namespace(description, declared, uri);
            let property = xot.add_name_ns(name, uri);
            let added = xot.new_element(property);
            xot.append(description, added)?;
            xot.append_text(added, value)
        })?;
        older
            .then(|| {
                let extension = xot.add_namespace(EXTENSION_NAMESPACE);
                let schemas_name = xot.add_name_ns("schemas", extension);
                let bag_name = xot.add_name_ns("Bag", rdf);
                let schemas = element(&xot, document, schemas_name)?;
                let bag = element(&xot, schemas, bag_name)?;
                let fragment = xot.parse(PDFX_EXTENSION_SCHEMA).map_err(xot::Error::from)?;
                let schema = xot.document_element(fragment)?;
                xot.detach(schema)?;
                xot.append(bag, schema)?;
                Ok::<_, PdfError>(())
            })
            .transpose()?;
        let written = xot.to_string(document)?;
        structure.get_object_mut(metadata)?.as_stream_mut()?.set_plain_content(written.into_bytes());
        Ok(())
    })
}
