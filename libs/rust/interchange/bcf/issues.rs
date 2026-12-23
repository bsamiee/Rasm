use core::iter;
use std::io::{Read, Seek, Write};

use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use nonempty_collections::NEVec;
use strum::VariantArray as _;
use typed_path::{Utf8UnixComponent, Utf8UnixPath};
use url::Url;
use validated::Validated;
use xot::Node;
use zip::CompressionMethod;

use crate::archive::{ArchiveReader, ArchiveWriter, CENTRAL_DIRECTORY, EntryContents, WriteEntry as _, resolve};
use crate::markup::{TOPIC, Topic};
use crate::xml::{AndThen as _, Codec, GUID, Keyed, Keys, Reader, Upgrade, Writer, XmlFile, codec, named, unique};
use crate::{BcfError, Text};

// --- [VALUES] --------------------------------------------------------------------------

const DOCUMENT_INFO: XmlFile<'static> = XmlFile::new("documents.xml", "DocumentInfo");
const EXTENSIONS: XmlFile<'static> = XmlFile::new("extensions.xml", "Extensions");
const MARKUP: XmlFile<'static> = XmlFile::new("markup.bcf", "Markup");
const PROJECT_INFO: XmlFile<'static> = XmlFile::new("project.bcfp", "ProjectInfo").with_legacy_root("ProjectExtension");
const VERSION: XmlFile<'static> = XmlFile::new("bcf.version", "Version");

const DESCRIPTION: &str = "Description";
const DOCUMENT: &str = "Document";
const DOCUMENTS: &str = "Documents";
const FILENAME: &str = "Filename";
const PROJECT: &str = "Project";
const VERSION_ID: &str = "VersionId";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::EnumString, strum::IntoStaticStr)]
enum Release {
    #[strum(serialize = "2.1")]
    V2_1,
    #[strum(serialize = "3.0")]
    V3_0,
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
        mut extensions: EnumMap<Extension, IndexSet<Text>>,
        documents: IndexMap<TypedUuid<Document>, Document>,
        topics: IndexMap<TypedUuid<Topic>, Topic>,
    ) -> Result<Self, NEVec<BcfError>> {
        topics
            .iter()
            .flat_map(|(&topic, body)| {
                let viewpoints = body.comments.values().filter_map(|comment| comment.remark.as_ref().right());
                let references = body.document_references.values().filter_map(|reference| reference.target.as_ref().left());
                viewpoints
                    .filter(|&guid| !body.viewpoints.contains_key(guid))
                    .map(|&guid| guid.into())
                    .chain(references.filter(|&guid| !documents.contains_key(guid)).map(|&guid| guid.into()))
                    .map(move |guid| Err(BcfError::Dangling { topic, guid }))
            })
            .collect::<Validated<(), _>>()
            .ok()?;

        topics
            .values()
            .flat_map(|topic| {
                let unique = [
                    (Extension::TopicType, topic.r#type.as_ref()),
                    (Extension::TopicStatus, topic.status.as_ref()),
                    (Extension::Priority, topic.priority.as_ref()),
                    (Extension::SnippetType, topic.bim_snippet.as_ref().map(|snippet| &snippet.snippet_type)),
                    (Extension::Stage, topic.stage.as_ref()),
                ];
                let users = iter::once(&topic.creation_author)
                    .chain(&topic.modified_author)
                    .chain(&topic.assigned_to)
                    .chain(topic.comments.values().flat_map(|comment| iter::once(&comment.author).chain(&comment.modified_author)));
                unique
                    .into_iter()
                    .filter_map(|(kind, value)| value.map(|value| (kind, value)))
                    .chain(topic.labels.iter().map(|label| (Extension::TopicLabel, label)))
                    .chain(users.map(|user| (Extension::User, user)))
            })
            .for_each(|(kind, value)| {
                let declared = &mut extensions[kind];
                (!declared.contains(value)).then(|| declared.insert(value.clone()));
            });
        Ok(Self { project, extensions, documents, topics })
    }

    pub fn read<R>(stream: R) -> Result<Self, NEVec<BcfError>>
    where R: Read + Seek {
        let archive = ArchiveReader::new(stream)?;
        let version = VERSION.required(&archive, None, |reader, root| reader.attribute::<Text>(root, &[], VERSION_ID)).ok()?;
        let release = version.parse::<Release>().map_err(|_| BcfError::Version { found: version.into_inner().into_boxed_str() })?;
        let upgraded = match release {
            Release::V2_1 => Some(Upgrade::default()),
            Release::V3_0 => None,
        };
        let upgrade = upgraded.as_ref();

        let topic = |entry: &str, folder: &str| {
            let expected = folder.parse::<TypedUuid<Topic>>().ok();
            MARKUP.at(entry).required(&archive, upgrade, |reader, root| {
                reader.attribute::<TypedUuid<Topic>>(root, &[TOPIC], GUID).and_then(|guid| reader.identifies(guid, expected)).map2(Topic::read(reader, root), |guid, body| (guid, body))
            })
        };
        let topics = unique(
            CENTRAL_DIRECTORY,
            archive.files().filter_map(|entry| match entry.components().collect_tuple() {
                Some((Utf8UnixComponent::Normal(folder), Utf8UnixComponent::Normal(file))) if file == MARKUP.path => Some(topic(entry.as_str(), folder)),
                _ => None,
            }),
        );

        let info = PROJECT_INFO.read(&archive, upgrade, |reader, root| {
            reader.element::<Option<Project>>(root, &[], PROJECT).map2(reader.element::<Option<Text>>(root, &[], "ExtensionSchema"), |project, schema| (project, schema))
        });
        let read_schema = |schema: Text| match Url::parse(&schema) {
            Ok(_) => Validated::Good(EnumMap::default()),
            Err(url::ParseError::RelativeUrlWithoutBase) =>
                resolve(Utf8UnixPath::new(PROJECT_INFO.path), &schema).map_or_else(Validated::fail, |entry| XmlFile::new(entry.as_str(), "schema").required(&archive, None, schema_extensions)),
            Err(source) => Validated::fail(BcfError::Uri { text: schema.as_str().into(), source }),
        };
        let project = info.and_then(|value| {
            let (project, schema) = value.unwrap_or_default();
            schema.map_or(Validated::Good(EnumMap::default()), read_schema).map(|listed| (project, listed))
        });

        let ((project, mut extensions), explicit, documents, topics) = project
            .map4(
                EXTENSIONS.read(&archive, None, EnumMap::read),
                DOCUMENT_INFO.read(&archive, None, |reader, root| reader.keyed(root, &[DOCUMENTS], DOCUMENT, Keys::Guid)),
                topics,
                |project, extensions, documents, topics| (project, extensions, documents, topics),
            )
            .ok()?;
        explicit.into_iter().flatten().for_each(|(kind, values)| extensions[kind].extend(values));
        let documents = match upgraded {
            Some(upgraded) => unique(DOCUMENT_INFO.path, documents.into_iter().flatten().chain(upgraded.into_documents()).map(Validated::Good)).ok()?,
            None => documents.unwrap_or_default(),
        };
        Self::new(project, extensions, documents, topics)
    }

    pub fn write<W>(&self, sink: W) -> Result<W, BcfError>
    where W: Write + Seek {
        let Self { project, extensions, documents, topics } = self;
        let mut archive = ArchiveWriter::new(sink);
        VERSION.write(&mut archive, |writer, root| {
            let name = writer.xot.add_name(VERSION_ID);
            writer.xot.set_attribute(root, name, <&str>::from(Release::V3_0));
            Ok(())
        })?;

        extensions.values().any(|values| !values.is_empty()).then(|| EXTENSIONS.write(&mut archive, |writer, root| extensions.write(writer, root))).transpose()?;
        project.iter().try_for_each(|info| PROJECT_INFO.write(&mut archive, |writer, root| writer.element(root, &[], PROJECT, info)))?;
        (!documents.is_empty())
            .then(|| {
                archive.store(Utf8UnixPath::new(DOCUMENTS), EntryContents::Directory)?;
                DOCUMENT_INFO.write(&mut archive, |writer, root| writer.keyed(root, &[DOCUMENTS], DOCUMENT, Keys::Guid, documents))
            })
            .transpose()?;

        topics.iter().try_for_each(|(guid, topic)| {
            let folder = guid.to_string();
            archive.store(Utf8UnixPath::new(&folder), EntryContents::Directory)?;
            MARKUP.at(&format!("{folder}/{}", MARKUP.path)).write(&mut archive, |writer, root| {
                topic.write(writer, root)?;
                writer.attribute(root, &[TOPIC], GUID, guid)
            })
        })?;
        archive.finish()
    }

    pub fn merge<F>(self, other: Self, mut topic: F) -> Result<Self, NEVec<BcfError>>
    where F: FnMut(Topic, Topic) -> Topic {
        let Self { project, mut extensions, mut documents, mut topics } = self;
        let Self { project: other_project, extensions: other_extensions, documents: other_documents, topics: other_topics } = other;
        documents.extend(other_documents);
        other_topics.into_iter().for_each(|(guid, incoming)| match topics.swap_remove_full(&guid) {
            Some((index, guid, held)) => {
                let (last, _) = topics.insert_full(guid, topic(held, incoming));
                topics.swap_indices(index, last);
            }
            None => drop(topics.insert(guid, incoming)),
        });
        other_extensions.into_iter().for_each(|(kind, values)| extensions[kind].extend(values));
        Self::new(project.or(other_project), extensions, documents, topics)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Project {
    pub id: Text,
    pub name: Option<Text>,
}

codec! {
    Project {
        attribute id(&[], "ProjectId"),
        element name(&[], "Name"),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Document {
    pub filename: Text,
    pub description: Option<Text>,
    pub content: Box<[u8]>,
}

impl TypedUuidKind for Document {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("document") } }
}

impl Keyed for Document {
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
        writer.file(&document_entry(key), content, None, CompressionMethod::Deflated)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum, strum::EnumString, strum::IntoStaticStr, strum::VariantArray)]
pub enum Extension {
    TopicType,
    TopicStatus,
    Priority,
    TopicLabel,
    #[strum(serialize = "UserIdType", to_string = "User")]
    User,
    SnippetType,
    Stage,
}

impl Extension {
    const fn container(self) -> &'static str {
        match self {
            Self::TopicType => "TopicTypes",
            Self::TopicStatus => "TopicStatuses",
            Self::Priority => "Priorities",
            Self::TopicLabel => "TopicLabels",
            Self::User => "Users",
            Self::SnippetType => "SnippetTypes",
            Self::Stage => "Stages",
        }
    }
}

impl Codec for EnumMap<Extension, IndexSet<Text>> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        Extension::VARIANTS.iter().copied().map(|kind| reader.element(node, &[kind.container()], kind.into()).map(|values| (kind, values))).collect()
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.iter().try_for_each(|(kind, values)| writer.element(node, &[kind.container()], kind.into(), values)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn document_entry(guid: TypedUuid<Document>) -> String { format!("{DOCUMENTS}/{guid}") }

fn schema_extensions(reader: &Reader<'_>, root: Node) -> Validated<EnumMap<Extension, IndexSet<Text>>, BcfError> {
    let xot = reader.xot;
    let attributes = xot.name("name").zip(xot.name("value"));
    let types = || named(xot, root, "redefine").chain(iter::once(root)).flat_map(|scope| named(xot, scope, "simpleType"));
    let mut declared = EnumMap::<Extension, IndexSet<Text>>::default();
    attributes
        .into_iter()
        .flat_map(|(name, value)| {
            types().filter_map(move |node| Some((node, xot.get_attribute(node, name)?.parse::<Extension>().ok()?))).flat_map(move |(node, kind)| {
                named(xot, node, "restriction").flat_map(move |child| named(xot, child, "enumeration")).filter_map(move |item| Some((kind, xot.get_attribute(item, value)?)))
            })
        })
        .map(|(kind, text)| {
            Text::try_new(text).map(|text| {
                declared[kind].insert(text);
            })
        })
        .collect::<Validated<(), _>>()
        .map(|()| declared)
}
