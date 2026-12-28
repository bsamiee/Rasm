use std::sync::Arc;

use hayro_syntax::object::dict::keys::{INFO, METADATA, OUTPUT_INTENTS, S, TYPE};
use krilla::SerializeSettings;
use krilla::configure::{Accessibility, Archival, ConfigurationBuilder, PdfVersion, ValidationError};
use lopdf::{Dictionary, Object, text_string};
use pdf_oxide::compliance::PdfXLevel;
use xmp_writer::{Namespace, RenditionClass, XmpWriter};
use xot::{NameId, Node, Xot};

use super::Options;
use crate::conformance::{GTS_PDFX_VERSION, OutputIntent};
use crate::metadata::Xmp;
use crate::objects::streams;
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
    pub trapped: bool = false,
}

impl Press {
    pub fn new(level: PdfXLevel, intent: OutputIntent) -> Result<Self, PdfError> {
        (level.allows_transparency() && level.allows_layers() && !level.allows_external_icc() && !level.allows_external_graphics()).ok_or(PdfError::Press(level)).map(|()| Self { level, intent, .. })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONFIGURATION]

pub(super) fn archival(options: &Options) -> Option<Archival> { options.standards.archival.or_else(|| options.serializer.as_ref().and_then(|settings| settings.configuration.validators().archival())) }

pub(super) fn settings(options: &Options, measured: bool) -> Result<SerializeSettings, PdfError> {
    let Options { standards, serializer, structure, .. } = options;
    let configured = serializer.as_ref().map(|settings| settings.configuration);
    let defaults = serializer.clone().unwrap_or_else(|| SerializeSettings { render_svg_glyph_fn: krilla_svg::render_svg_glyph, ..SerializeSettings::default() });
    let version = |level: PdfXLevel| {
        [PdfVersion::Pdf14, PdfVersion::Pdf15, PdfVersion::Pdf16, PdfVersion::Pdf17, PdfVersion::Pdf20]
            .into_iter()
            .find(|version| version.as_str().strip_prefix("PDF ") == Some(level.required_pdf_version()))
            .ok_or(PdfError::Press(level))
    };
    let desired = standards.press.as_ref().map(|press| version(press.level)).transpose()?.or_else(|| configured.map(krilla::configure::Configuration::version));
    let accessibility = standards.accessibility.or_else(|| configured.and_then(|configuration| configuration.validators().accessibility()));
    let dated = desired.into_iter().fold(ConfigurationBuilder::new(), ConfigurationBuilder::with_version);
    let archived = archival(options).into_iter().fold(dated, ConfigurationBuilder::with_archival_validator);
    let configuration = accessibility.into_iter().fold(archived, ConfigurationBuilder::with_accessibility_validator).finish().map_err(PdfError::Configuration)?;
    (!measured || configuration.version() >= PdfVersion::Pdf16).ok_or_else(|| PdfError::ViewportVersion(configuration.version()))?;
    Ok(SerializeSettings {
        configuration,
        no_device_cs: standards.press.is_some() || defaults.no_device_cs,
        cmyk_profile: standards.press.as_ref().map(|press| press.intent.icc.clone()).or(defaults.cmyk_profile),
        xmp_metadata: standards.press.is_some() || defaults.xmp_metadata,
        enable_tagging: serializer.as_ref().is_some_and(|settings| settings.enable_tagging)
            || !structure.is_empty()
            || configuration.validators().prohibits(&ValidationError::MissingTagging).is_some(),
        ..defaults
    })
}

// --- [PRESS_OUTPUT]

pub(super) fn close(structure: &mut lopdf::Document, press: &Press, archival: Option<Archival>) -> Result<(), PdfError> {
    const TRAPPED: &str = "Trapped";
    let older = archival.is_some_and(|level| level.max() < PdfVersion::Pdf20);
    let press_intent = press.intent.dictionary(structure)?;
    let described = press_intent.iter().filter(|(key, _)| ![TYPE, S].contains(&key.as_slice())).map(|(key, value)| (key.clone(), value.clone()));
    let catalog = structure.catalog()?;
    let mut existing = catalog.as_hashmap().get(OUTPUT_INTENTS).map(|value| structure.dereference(value)?.1.as_array().cloned()).transpose()?.unwrap_or_default();
    existing
        .iter()
        .map(Object::as_reference)
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .try_for_each(|intent| structure.get_dictionary_mut(intent).map(|dictionary| dictionary.as_hashmap_mut().extend(described.clone())))?;
    structure.catalog_mut()?.set(OUTPUT_INTENTS, {
        existing.push(press_intent.into());
        existing
    });

    (archival.is_none() || older)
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
            information.set(TRAPPED, ["False", "True"][usize::from(press.trapped)]);
            Ok::<_, lopdf::Error>(())
        })
        .transpose()?;

    let metadata = structure.catalog()?.get(METADATA)?.as_reference()?;
    let stream = structure.get_object(metadata)?.as_stream()?;
    let mut packet = Xmp::parse(streams::content(structure, stream)?.as_ref())?;
    let mut writer = XmpWriter::new();
    writer.pdfx_version(press.level.xmp_version()).trapped(press.trapped);
    let missing = |name| PdfError::Named { name: Arc::from(name), refusal: Refusal::Metadata };
    let modified = packet.text((Namespace::Xmp.url(), "ModifyDate")).flatten().find(|date| !date.is_empty()).ok_or_else(|| missing("xmp:ModifyDate"))?;
    writer.element("MetadataDate", Namespace::Xmp).value(modified);
    match press.level {
        PdfXLevel::X6 => {
            let (_, year) = press.level.iso_standard().rsplit_once(':').ok_or(PdfError::Press(press.level))?;
            writer.element("rev", Namespace::PdfXId).value(year);
        }
        _ => {
            packet.localized((Namespace::DublinCore.url(), "title")).any(|(_, title)| !title.trim().is_empty()).ok_or_else(|| missing("dc:title"))?;
            writer.version_id("1").rendition_class(RenditionClass::Default);
        }
    }
    packet.merge(writer)?;
    older.then(|| extend_schema(&mut packet)).transpose()?;
    structure.get_object_mut(metadata)?.as_stream_mut()?.set_plain_content(packet.serialize()?.into_bytes());
    Ok(())
}

fn extend_schema(packet: &mut Xmp) -> Result<(), PdfError> {
    fn element(xot: &Xot, root: Node, name: NameId) -> Result<Node, PdfError> {
        xot.descendants(root).find(|&node| xot.node_name(node) == Some(name)).ok_or_else(|| PdfError::Named { name: Arc::from(xot.name_ns_str(name).0), refusal: Refusal::Metadata })
    }

    let schemas = (Namespace::PdfAExtension.url(), "schemas");
    let mut writer = XmpWriter::new();
    writer
        .extension_schemas()
        .add_schema()
        .namespace(Namespace::PdfXId)
        .properties()
        .add_property()
        .category(true)
        .name(GTS_PDFX_VERSION)
        .value_type("Text")
        .description("Version of ISO 15930 (PDF/X)");
    let existing = packet.property(schemas).next();
    match existing {
        None => packet.merge(writer),
        Some(_) => packet.edit_property(schemas, |xot, container| {
            let fragment = xot.parse(&writer.finish(None)).map_err(xot::Error::from)?;
            let rdf = xot.add_namespace(Namespace::Rdf.url());
            let bag_name = xot.add_name_ns("Bag", rdf);
            let item_name = xot.add_name_ns("li", rdf);
            let bag = element(xot, container, bag_name)?;
            let addition = xot.clone_with_prefixes(element(xot, fragment, item_name)?);
            xot.append(bag, addition)?;
            xot.remove(fragment)?;
            Ok(())
        }),
    }
}
