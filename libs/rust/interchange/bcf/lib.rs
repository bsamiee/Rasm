#![feature(deref_patterns, mut_restriction)]

use core::cell::RefCell;
use core::num::{ParseFloatError, ParseIntError, TryFromIntError};
use core::str::FromStr;
use core::{array, convert, fmt, iter};
use std::borrow::Cow;
use std::collections::HashMap;
use std::io::{Read, Seek, Write};

use data_encoding::{DecodeError, Encoding, HEXLOWER};
use enum_map::EnumMap;
use imagesize::{ImageError, ImageType};
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use nonempty_collections::NEVec;
use sha2::digest::Output;
use sha2::{Digest as _, Sha256};
use url::Url;
use validated::Validated;
use xot::{Node, Xot};
use zip::result::ZipError;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZIP64_BYTES_THR, ZipArchive, ZipWriter};

use self::xml::{Codec, Keyed, Reader, Simple, Writer, archive_error, codec, document, holds_text, normalized, required, resolve, stored, unique};

// --- [TYPES] ---------------------------------------------------------------------------

impl TypedUuidKind for Topic {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("topic") } }
}

impl TypedUuidKind for Comment {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("comment") } }
}

impl TypedUuidKind for Viewpoint {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("viewpoint") } }
}

impl TypedUuidKind for Document {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("document") } }
}

impl TypedUuidKind for DocumentReference {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("document_reference") } }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::From, derive_more::Display)]
pub enum Guid {
    #[display("topic {_0}")]
    Topic(TypedUuid<Topic>),
    #[display("comment {_0}")]
    Comment(TypedUuid<Comment>),
    #[display("viewpoint {_0}")]
    Viewpoint(TypedUuid<Viewpoint>),
    #[display("document {_0}")]
    Document(TypedUuid<Document>),
    #[display("document reference {_0}")]
    DocumentReference(TypedUuid<DocumentReference>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum, strum::IntoStaticStr)]
pub enum Extension {
    TopicType,
    TopicStatus,
    Priority,
    TopicLabel,
    User,
    SnippetType,
    Stage,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const IFC_GUID: Encoding = data_encoding_macro::new_encoding! {
    symbols: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$",
};
const GUID: &str = "Guid";
const TOPIC: &str = "Topic";
const FILE: &str = "File";
const CENTRAL_DIRECTORY: &str = "central directory";
const VERSION: (&str, &str) = ("bcf.version", "Version");
const EXTENSIONS: (&str, &str) = ("extensions.xml", "Extensions");
const PROJECT_INFO: (&str, &str) = ("project.bcfp", "ProjectInfo");
const DOCUMENT_INFO: (&str, &str) = ("documents.xml", "DocumentInfo");
const MARKUP: (&str, &str) = ("markup.bcf", "Markup");
const VERSION_ID: &str = "VersionId";
const RELEASE: &str = "3.0";
const PROJECT: &str = "Project";
const DOCUMENTS: &str = "Documents";
const DOCUMENT: &str = "Document";
const FILENAME: &str = "Filename";
const DESCRIPTION: &str = "Description";
const IS_EXTERNAL: &str = "IsExternal";
const REFERENCE: &str = "Reference";
const ORTHOGONAL_CAMERA: &str = "OrthogonalCamera";
const PERSPECTIVE_CAMERA: &str = "PerspectiveCamera";
const ASPECT_RATIO: &str = "AspectRatio";

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(
    sanitize(trim),
    validate(with = |text: &str| -> Result<(), BcfError> { (!text.is_empty()).ok_or(BcfError::Constrained(Constraint::Text)) }, error = BcfError),
    derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Display, AsRef, Deref, Borrow, FromStr, TryFrom, Into)
)]
pub struct Text(String);

impl Simple for Text {
    fn decode(text: &str) -> Result<Self, BcfError> { Self::try_new(text) }

    fn encode(&self) -> Cow<'_, str> { Cow::Borrowed(self.as_str()) }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::From, derive_more::Into)]
pub struct IfcGuid(Uuid);

impl IfcGuid {
    pub const LENGTH: usize = 22;
}

impl FromStr for IfcGuid {
    type Err = BcfError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.as_bytes().as_array::<{ Self::LENGTH }>() {
            None => s.parse().map(Self).map_err(|source| BcfError::Uuid { text: s.into(), source }),
            Some(text) => {
                let mut bytes = [0; 18];
                IFC_GUID.decode_mut(&array::from_fn::<u8, 24, _>(|index| index.checked_sub(2).map_or(b'0', |at| text[at])), &mut bytes).map_err(|source| BcfError::Encoded {
                    text: s.into(),
                    alphabet: Alphabet::IfcGuid,
                    source: source.error,
                })?;
                match bytes {
                    [0, 0, uuid @ ..] => Ok(Self(Uuid::from_bytes(uuid))),
                    _ => Err(BcfError::Constrained(Constraint::IfcGuid(s.into()))),
                }
            }
        }
    }
}

impl fmt::Display for IfcGuid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(IFC_GUID.encode_mut_str(&array::from_fn::<u8, 18, _>(|index| index.checked_sub(2).map_or(0, |at| self.0.as_bytes()[at])), &mut [0; 24]).split_at(2).1)
    }
}

impl Simple for IfcGuid {
    fn decode(text: &str) -> Result<Self, BcfError> { text.parse() }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase")]
pub enum ImageFormat {
    Png,
    Jpg,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Image {
    pub mut(self) format: ImageFormat,
    pub mut(self) content: Box<[u8]>,
}

impl TryFrom<Box<[u8]>> for Image {
    type Error = Box<[u8]>;

    fn try_from(value: Box<[u8]>) -> Result<Self, Self::Error> {
        match imagesize::image_type(&value) {
            Ok(ImageType::Png) => Ok(Self { format: ImageFormat::Png, content: value }),
            Ok(ImageType::Jpeg) => Ok(Self { format: ImageFormat::Jpg, content: value }),
            Ok(_) | Err(ImageError::NotSupported | ImageError::CorruptedImage | ImageError::IoError(_)) => Err(value),
        }
    }
}

impl Codec for Image {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        let text = reader.xot.string_value(node);
        Validated::from(
            reader
                .file(text.trim())
                .and_then(|content| Self::try_from(content).map_err(|_: Box<[u8]>| reader.local_name(node).map_or_else(convert::identity, |element| reader.refused(element, Some(text.trim()))))),
        )
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { format, content } = self;
        let held = Sha256::digest(content);
        let name = format!("{}.{}", HEXLOWER.encode_display(held.as_ref()), <&str>::from(format));
        writer.xot.append_text(node, &name).map_err(writer.xml())?;
        (writer.store)(&resolve(writer.entry, &name)?, content, held, CompressionMethod::Stored)
    }

    fn present(xot: &Xot, node: Node) -> bool { holds_text(xot, node) }
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Issues {
    pub mut(self) project: Option<Project>,
    pub mut(self) extensions: EnumMap<Extension, IndexSet<Text>>,
    pub mut(self) documents: IndexMap<TypedUuid<Document>, Document>,
    pub mut(self) topics: IndexMap<TypedUuid<Topic>, Topic>,
}

impl Issues {
    pub fn new(
        project: Option<Project>,
        extensions: EnumMap<Extension, IndexSet<Text>>,
        documents: IndexMap<TypedUuid<Document>, Document>,
        topics: IndexMap<TypedUuid<Topic>, Topic>,
    ) -> Result<Self, NEVec<BcfError>> {
        let dangling = topics
            .iter()
            .flat_map(|(&topic, body)| {
                let viewpoints = body
                    .comments
                    .values()
                    .filter_map(|comment| comment.remark.as_ref().right())
                    .filter(|&guid| !body.viewpoints.contains_key(guid))
                    .map(move |&guid| BcfError::Dangling { topic, guid: guid.into() });
                let references = body
                    .document_references
                    .values()
                    .filter_map(|reference| reference.target.as_ref().left())
                    .filter(|&guid| !documents.contains_key(guid))
                    .map(move |&guid| BcfError::Dangling { topic, guid: guid.into() });
                viewpoints.chain(references)
            })
            .collect::<Vec<_>>();
        NEVec::try_from_vec(dangling).map_or(Ok(Self { project, extensions, documents, topics }), Err)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Project {
    pub id: Text,
    pub name: Option<Text>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Document {
    pub filename: Text,
    pub description: Option<Text>,
    pub content: Box<[u8]>,
}

codec! {
    Project {
        attribute id(&[], "ProjectId"),
        element name(&[], "Name"),
    }
}

impl Codec for EnumMap<Extension, IndexSet<Text>> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        EnumMap::from_fn(|kind| {
            let [plural, _] = names(kind);
            reader.element(node, &[plural], kind.into()).map(|values| (kind, values))
        })
        .into_values()
        .collect()
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        self.iter().try_for_each(|(kind, values)| {
            let [plural, _] = names(kind);
            writer.element(node, &[plural], kind.into(), values)
        })
    }
}

impl Keyed<TypedUuid<Self>> for Document {
    fn read_keyed(reader: &Reader<'_>, node: Node, key: TypedUuid<Self>) -> Validated<Self, BcfError> {
        reader.element(node, &[], FILENAME).map3(reader.element(node, &[], DESCRIPTION), Validated::from(reader.file(&document_entry(key))), |filename, description, content| Self {
            filename,
            description,
            content,
        })
    }

    fn write_keyed(&self, key: TypedUuid<Self>, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { filename, description, content } = self;
        writer.element(node, &[], FILENAME, filename)?;
        writer.element(node, &[], DESCRIPTION, description)?;
        writer.file(&document_entry(key), content, CompressionMethod::Deflated)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, derive_more::Display)]
pub enum Constraint {
    #[display("number {_0} is not finite")]
    Finite(f64),
    #[display("length {_0} m is not positive")]
    Length(f64),
    #[display("aspect ratio {_0} is not positive")]
    AspectRatio(f64),
    #[display("field of view {_0}° lies outside 0° to 180°")]
    FieldOfView(f64),
    #[display("BCF text is empty")]
    Text,
    #[display("{_0} is no boolean")]
    Boolean(Box<str>),
    #[display("color holds {_0} bytes")]
    Color(usize),
    #[display("IfcGuid {_0} holds more than 128 bits")]
    IfcGuid(Box<str>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Placement {
    #[display("repeats another entry name")]
    Ambiguous,
    #[display("is stored twice with different content")]
    Conflicting,
    #[display("escapes the archive root")]
    Escaping,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Alphabet {
    #[display("IfcGuid")]
    IfcGuid,
    #[display("hexadecimal")]
    Hexadecimal,
}

#[derive(Debug, thiserror::Error)]
pub enum BcfError {
    #[error("{0}")]
    Constrained(Constraint),
    #[error("{text} is no number")]
    Number { text: Box<str>, source: ParseFloatError },
    #[error("{text} is no integer")]
    Integer { text: Box<str>, source: ParseIntError },
    #[error("{text} is no timestamp")]
    Timestamp { text: Box<str>, source: jiff::Error },
    #[error("{text} is no UUID")]
    Uuid { text: Box<str>, source: uuid::Error },
    #[error("{text} is no URI")]
    Uri { text: Box<str>, source: url::ParseError },
    #[error("{text} is no {alphabet} text")]
    Encoded { text: Box<str>, alphabet: Alphabet, source: DecodeError },
    #[error("BCF entry {entry} exceeds the ZIP64 size range")]
    Size { entry: Box<str>, source: TryFromIntError },
    #[error("BCF {found} is no BCF release this crate reads")]
    Version { found: Box<str> },
    #[error("BCF entry {entry} is unreadable")]
    Archive { entry: Box<str>, source: ZipError },
    #[error("BCF entry {entry} {placement}")]
    Entry { entry: Box<str>, placement: Placement },
    #[error("BCF entry {entry} holds malformed XML")]
    Xml { entry: Box<str>, source: xot::Error },
    #[error("BCF entry {entry} holds {element} as {}", .text.as_deref().unwrap_or("nothing"))]
    Element { entry: Box<str>, element: Box<str>, text: Option<Box<str>> },
    #[error("BCF entry {entry} holds a malformed {element}")]
    Content { entry: Box<str>, element: Box<str>, source: Box<Self> },
    #[error("BCF entry {entry} repeats {guid}")]
    Duplicate { entry: Box<str>, guid: Guid },
    #[error("BCF topic {topic} names absent {guid}")]
    Dangling { topic: TypedUuid<Topic>, guid: Guid },
}

impl From<BcfError> for NEVec<BcfError> {
    fn from(value: BcfError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARCHIVES]

pub fn read<R>(stream: R) -> Result<Issues, NEVec<BcfError>>
where R: Read + Seek {
    const UPGRADED_RELEASE: &str = "2.1";
    let zip = ZipArchive::new(stream).map_err(archive_error(CENTRAL_DIRECTORY))?;
    zip.has_duplicate_names().then(|| BcfError::Entry { entry: CENTRAL_DIRECTORY.into(), placement: Placement::Ambiguous }).map_or(Ok(()), Err)?;
    let entry_names = zip
        .file_names()
        .enumerate()
        .map(|(index, name)| name.map_err(archive_error(CENTRAL_DIRECTORY)).and_then(|raw| normalized(&raw).map(|clean| (clean.to_ascii_lowercase(), index))))
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    entry_names.iter().map(|(entry, _)| entry).duplicates().next().map_or(Ok(()), |entry| Err(BcfError::Entry { entry: entry.as_str().into(), placement: Placement::Ambiguous }))?;
    let entries: IndexMap<_, _> = entry_names.into_iter().collect();
    let zip = RefCell::new(zip);
    let open = |entry: &str| -> Result<Box<[u8]>, ZipError> {
        let index = *entries.get(&entry.to_ascii_lowercase()).ok_or(ZipError::FileNotFound)?;
        let mut archive = zip.borrow_mut();
        let mut file = archive.by_index(index)?;
        let mut content = Vec::new();
        file.read_to_end(&mut content)?;
        Ok(content.into_boxed_slice())
    };
    let found = required(document(&open, None, VERSION, |reader, root| reader.attribute::<Text>(root, &[], VERSION_ID)), VERSION.0).ok()?;
    let upgraded = RefCell::<IndexMap<TypedUuid<Document>, Document>>::default();
    let upgrade = match found.as_str() {
        RELEASE => Ok(None),
        UPGRADED_RELEASE => Ok(Some(&upgraded)),
        _ => Err(BcfError::Version { found: found.into_inner().into_boxed_str() }),
    }?;
    let markups = entries
        .keys()
        .filter(|name| name.split_once('/').is_some_and(|(_, file)| file == MARKUP.0))
        .map(|entry| {
            required(
                document(&open, upgrade, (entry, MARKUP.1), |reader, root| reader.attribute::<TypedUuid<Topic>>(root, &[TOPIC], GUID).map2(Topic::read(reader, root), |guid, topic| (guid, topic))),
                entry,
            )
        })
        .collect::<Validated<Vec<_>, _>>();
    let enumerations = |schema: &Text| -> Validated<EnumMap<Extension, IndexSet<Text>>, BcfError> {
        let mut xot = Xot::new();
        let (name, value) = (xot.add_name("name"), xot.add_name("value"));
        let parsed = match Url::parse(schema) {
            Ok(_) => Ok(None),
            Err(url::ParseError::RelativeUrlWithoutBase) => resolve(PROJECT_INFO.0, schema).and_then(|entry| {
                open(&entry).map_err(archive_error(&entry)).and_then(|bytes| {
                    xot.parse_bytes(&bytes)
                        .map_err(xot::Error::from)
                        .and_then(|document| xot.document_element(document))
                        .map(Some)
                        .map_err(|source| BcfError::Xml { entry: entry.as_str().into(), source })
                })
            }),
            Err(source) => Err(BcfError::Uri { text: schema.as_str().into(), source }),
        };
        parsed.map_or_else(Validated::fail, |root| {
            root.and_then(|element| {
                let namespace = xot.namespace_for_name(xot.node_name(element)?);
                Some((element, xot.name_ns("simpleType", namespace)?, xot.name_ns("enumeration", namespace)?))
            })
            .map_or_else(
                || Validated::Good(EnumMap::default()),
                |(document, simple_type, enumeration)| {
                    EnumMap::from_fn(|kind| {
                        let [_, restricted] = names(kind);
                        xot.descendants(document)
                            .filter(|&node| xot.node_name(node) == Some(simple_type) && xot.get_attribute(node, name) == Some(restricted))
                            .flat_map(|node| xot.descendants(node))
                            .filter(|&node| xot.node_name(node) == Some(enumeration))
                            .filter_map(|node| xot.get_attribute(node, value))
                            .map(|text| Validated::from(Text::try_new(text)))
                            .collect::<Validated<IndexSet<_>, _>>()
                            .map(|values| (kind, values))
                    })
                    .into_values()
                    .collect()
                },
            )
        })
    };
    let project_info = document(&open, upgrade, PROJECT_INFO, |reader, root| {
        reader.element::<Option<Project>>(root, &[], PROJECT).map2(reader.element::<Option<Text>>(root, &[], "ExtensionSchema"), |project, schema| (project, schema))
    })
    .ok()
    .map_or_else(Validated::Fail, |info| {
        let (project, schema) = info.unwrap_or_default();
        schema.map_or(Validated::Good(EnumMap::default()), |schema| enumerations(&schema)).map(|listed| (project, listed))
    });
    let read = project_info
        .map4(
            document(&open, upgrade, EXTENSIONS, EnumMap::read),
            document(&open, upgrade, DOCUMENT_INFO, |reader, root| reader.keyed(root, &[DOCUMENTS], DOCUMENT, None)),
            markups.ok().map_or_else(Validated::Fail, |held| unique(CENTRAL_DIRECTORY, held)),
            |(project, mut listed), extensions, documents, topics| {
                extensions.into_iter().flatten().for_each(|(kind, values)| listed[kind].extend(values));
                (project, listed, documents.unwrap_or_default(), topics)
            },
        )
        .ok();
    read.and_then(|(project, extensions, mut documents, topics)| {
        documents.extend(upgraded.into_inner());
        Issues::new(project, extensions, documents, topics)
    })
}

pub fn write<W>(issues: &Issues, sink: W) -> Result<W, BcfError>
where W: Write + Seek {
    let Issues { project, extensions, documents, topics } = issues;
    let zip = RefCell::new(ZipWriter::new(sink));
    let written = RefCell::new(HashMap::<String, Output<Sha256>>::new());
    let store = |entry: &str, content: &[u8], held: Output<Sha256>, method: CompressionMethod| -> Result<(), BcfError> {
        let key = entry.to_ascii_lowercase();
        match written.borrow_mut().insert(key, held) {
            Some(previous) if previous == held => Ok(()),
            Some(_) => Err(BcfError::Entry { entry: entry.into(), placement: Placement::Conflicting }),
            None => {
                let large = u64::try_from(content.len()).map_err(|source| BcfError::Size { entry: entry.into(), source })? >= ZIP64_BYTES_THR;
                let mut archive = zip.borrow_mut();
                archive.start_file(entry, SimpleFileOptions::DEFAULT.compression_method(method).large_file(large)).map_err(archive_error(entry))?;
                archive.write_all(content).map_err(|source| archive_error(entry)(source.into()))
            }
        }
    };
    let directory = |folder: &str| zip.borrow_mut().add_directory(folder, SimpleFileOptions::DEFAULT).map_err(archive_error(folder));
    stored(&store, VERSION, |writer, root| {
        let name = writer.xot.add_name(VERSION_ID);
        writer.xot.set_attribute(root, name, RELEASE);
        Ok(())
    })?;
    let predefined = topics
        .values()
        .flat_map(|topic| {
            let users = iter::once(&topic.creation_author).chain(&topic.modified_author).chain(&topic.assigned_to);
            topic
                .r#type
                .iter()
                .map(|kind| (Extension::TopicType, kind))
                .chain(topic.status.iter().map(|status| (Extension::TopicStatus, status)))
                .chain(topic.priority.iter().map(|priority| (Extension::Priority, priority)))
                .chain(topic.labels.iter().map(|label| (Extension::TopicLabel, label)))
                .chain(users.chain(topic.comments.values().flat_map(|comment| iter::once(&comment.author).chain(&comment.modified_author))).map(|user| (Extension::User, user)))
                .chain(topic.bim_snippet.iter().map(|snippet| (Extension::SnippetType, &snippet.snippet_type)))
                .chain(topic.stage.iter().map(|stage| (Extension::Stage, stage)))
        })
        .fold(extensions.clone(), |mut listed, (kind, value)| {
            listed[kind].insert(value.clone());
            listed
        });
    predefined.values().any(|values| !values.is_empty()).then(|| stored(&store, EXTENSIONS, |writer, root| predefined.write(writer, root))).transpose()?;
    project.iter().try_for_each(|info| stored(&store, PROJECT_INFO, |writer, root| writer.element(root, &[], PROJECT, info)))?;
    (!documents.is_empty()).then(|| directory(DOCUMENTS).and_then(|()| stored(&store, DOCUMENT_INFO, |writer, root| writer.keyed(root, &[DOCUMENTS], DOCUMENT, None, documents)))).transpose()?;
    topics.iter().try_for_each(|(guid, topic)| {
        let folder = guid.to_string();
        directory(&folder)?;
        stored(&store, (&format!("{folder}/{}", MARKUP.0), MARKUP.1), |writer, root| {
            topic.write(writer, root)?;
            writer.attribute(root, &[TOPIC], GUID, guid)
        })
    })?;
    zip.into_inner().finish().map_err(archive_error(CENTRAL_DIRECTORY))
}

pub fn merge<F>(left: Issues, right: Issues, mut topic: F) -> Result<Issues, NEVec<BcfError>>
where F: FnMut(Topic, Topic) -> Topic {
    let Issues { project, mut extensions, mut documents, mut topics } = left;
    let Issues { project: other_project, extensions: other_extensions, documents: other_documents, topics: other_topics } = right;
    documents.extend(other_documents);
    other_topics.into_iter().for_each(|(guid, incoming)| match topics.swap_remove_full(&guid) {
        Some((index, guid, held)) => {
            let (last, _) = topics.insert_full(guid, topic(held, incoming));
            topics.swap_indices(index, last);
        }
        None => drop(topics.insert(guid, incoming)),
    });
    other_extensions.into_iter().for_each(|(kind, values)| extensions[kind].extend(values));
    Issues::new(project.or(other_project), extensions, documents, topics)
}

// --- [NAMES]

fn document_entry(guid: TypedUuid<Document>) -> String { format!("{DOCUMENTS}/{guid}") }

const fn names(kind: Extension) -> [&'static str; 2] {
    match kind {
        Extension::TopicType => ["TopicTypes", "TopicType"],
        Extension::TopicStatus => ["TopicStatuses", "TopicStatus"],
        Extension::Priority => ["Priorities", "Priority"],
        Extension::TopicLabel => ["TopicLabels", "TopicLabel"],
        Extension::User => ["Users", "UserIdType"],
        Extension::SnippetType => ["SnippetTypes", "SnippetType"],
        Extension::Stage => ["Stages", "Stage"],
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod markup;
mod visualization;
mod xml;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use markup::{BimSnippet, Comment, DocumentReference, File, Resource, Topic, Viewpoint, newest};
pub use uuid::Uuid;
pub use visualization::{
    AspectRatio, Bitmap, Camera, ClippingPlane, Coloring, Component, Components, FieldOfView, Line, Presentation, Projection, ViewSetupHint, Visibility, Visualization, presentation, visibility,
};
