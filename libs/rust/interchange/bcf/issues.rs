use core::cell::RefCell;
use core::iter;
use std::borrow::Cow;
use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::io::{Read, Seek, Write};

use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use nonempty_collections::NEVec;
use sha2::Sha256;
use sha2::digest::Output;
use strum::VariantArray as _;
use url::Url;
use validated::Validated;
use xot::Node;
use zip::result::ZipError;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZIP64_BYTES_THR, ZipArchive, ZipWriter};

use crate::markup::{TOPIC, Topic};
use crate::xml::{Codec, GUID, Keyed, Reader, Writer, archive_error, codec, document, normalized, required, resolve, stored, unique};
use crate::{BcfError, Collision, Text};

const CENTRAL_DIRECTORY: &str = "central directory";
const VERSION: (&str, &str) = ("bcf.version", "Version");
const EXTENSIONS: (&str, &str) = ("extensions.xml", "Extensions");
pub(crate) const PROJECT_INFO: (&str, &str) = ("project.bcfp", "ProjectInfo");
const DOCUMENT_INFO: (&str, &str) = ("documents.xml", "DocumentInfo");
const MARKUP: (&str, &str) = ("markup.bcf", "Markup");
const VERSION_ID: &str = "VersionId";
const RELEASE: &str = "3.0";
const PROJECT: &str = "Project";
const DOCUMENTS: &str = "Documents";
const DOCUMENT: &str = "Document";
const FILENAME: &str = "Filename";
const DESCRIPTION: &str = "Description";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum, strum::IntoStaticStr, strum::VariantArray)]
pub enum Extension {
    TopicType,
    TopicStatus,
    Priority,
    TopicLabel,
    User,
    SnippetType,
    Stage,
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
        NEVec::try_from_vec(dangling).map_or(Ok(()), Err)?;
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
                    .filter_map(|(kind, value)| Some(kind).zip(value))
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
        const UPGRADED_RELEASE: &str = "2.1";
        let zip = ZipArchive::new(stream).map_err(archive_error(CENTRAL_DIRECTORY))?;
        zip.has_duplicate_names().then(|| BcfError::Duplicate { entry: CENTRAL_DIRECTORY.into(), collision: Collision::Name }).map_or(Ok(()), Err)?;
        let entries = (0..zip.len())
            .filter_map(|index| {
                zip.by_index_data(index)
                    .map_err(archive_error(CENTRAL_DIRECTORY))
                    .and_then(|entry| {
                        let raw = entry.name().map_err(archive_error(CENTRAL_DIRECTORY))?;
                        let mut path = normalized(&raw)?;
                        path.make_ascii_lowercase();
                        Ok((!entry.is_dir()).then_some((path, index)))
                    })
                    .transpose()
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        let mut names = IndexMap::with_capacity(entries.len());
        entries.into_iter().try_for_each(|(entry, index)| match names.entry(entry) {
            indexmap::map::Entry::Occupied(held) => Err(BcfError::Duplicate { entry: held.key().as_str().into(), collision: Collision::Name }),
            indexmap::map::Entry::Vacant(vacant) => {
                vacant.insert(index);
                Ok(())
            }
        })?;
        let zip = RefCell::new(zip);
        let open = |entry: &str| -> Result<Box<[u8]>, ZipError> {
            let normalized = entry.find(|letter: char| letter.is_ascii_uppercase()).map_or(Cow::Borrowed(entry), |_| Cow::Owned(entry.to_ascii_lowercase()));
            let index = *names.get(normalized.as_ref()).ok_or(ZipError::FileNotFound)?;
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
        let markups = names
            .keys()
            .filter(|name| name.split_once('/').is_some_and(|(_, file)| file == MARKUP.0))
            .map(|entry| {
                required(
                    document(&open, upgrade, (entry, MARKUP.1), |reader, root| reader.attribute::<TypedUuid<Topic>>(root, &[TOPIC], GUID).map2(Topic::read(reader, root), |guid, topic| (guid, topic))),
                    entry,
                )
            })
            .collect::<Validated<Vec<_>, _>>();
        let (project_info, schema) = document(&open, upgrade, PROJECT_INFO, |reader, root| {
            reader.element::<Option<Project>>(root, &[], PROJECT).map2(reader.element::<Option<Text>>(root, &[], "ExtensionSchema"), |project, schema| (project, schema))
        })
        .ok()
        .map(Option::unwrap_or_default)
        .map_or_else(|failures| (Validated::Fail(failures), None), |(project, schema)| (Validated::Good(project), schema));
        let listed = schema.map_or(Validated::Good(EnumMap::default()), |schema| match Url::parse(&schema) {
            Ok(_) => Validated::Good(EnumMap::default()),
            Err(url::ParseError::RelativeUrlWithoutBase) =>
                resolve(PROJECT_INFO.0, &schema).map_or_else(Validated::fail, |entry| required(document(&open, None, (&entry, "schema"), schema_extensions), &entry)),
            Err(source) => Validated::fail(BcfError::Uri { text: schema.as_str().into(), source }),
        });
        let read = project_info
            .map2(listed, |project, listed| (project, listed))
            .map4(
                document(&open, None, EXTENSIONS, EnumMap::read),
                document(&open, None, DOCUMENT_INFO, |reader, root| reader.keyed(root, &[DOCUMENTS], DOCUMENT, None)),
                markups.ok().map_or_else(Validated::Fail, |held| unique(CENTRAL_DIRECTORY, held)),
                |(project, mut listed), extensions, documents, topics| {
                    extensions.into_iter().flatten().for_each(|(kind, values)| listed[kind].extend(values));
                    (project, listed, documents.unwrap_or_default(), topics)
                },
            )
            .ok();
        read.and_then(|(project, extensions, mut documents, topics)| {
            documents.extend(upgraded.into_inner());
            Self::new(project, extensions, documents, topics)
        })
    }

    pub fn write<W>(&self, sink: W) -> Result<W, BcfError>
    where W: Write + Seek {
        let Self { project, extensions, documents, topics } = self;
        let zip = RefCell::new(ZipWriter::new(sink));
        let written = RefCell::new(HashMap::<String, Output<Sha256>>::new());
        let store = |entry: &str, content: &[u8], held: Output<Sha256>, method: CompressionMethod| -> Result<(), BcfError> {
            match written.borrow_mut().entry(entry.to_ascii_lowercase()) {
                Entry::Occupied(previous) if previous.get() == &held => Ok(()),
                Entry::Occupied(_) => Err(BcfError::Duplicate { entry: entry.into(), collision: Collision::Content }),
                Entry::Vacant(vacant) => {
                    vacant.insert(held);
                    let large = content.len() as u64 >= ZIP64_BYTES_THR;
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
        extensions.values().any(|values| !values.is_empty()).then(|| stored(&store, EXTENSIONS, |writer, root| extensions.write(writer, root))).transpose()?;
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Document {
    pub filename: Text,
    pub description: Option<Text>,
    pub content: Box<[u8]>,
}

impl TypedUuidKind for Document {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("document") } }
}

codec! {
    Project {
        attribute id(&[], "ProjectId"),
        element name(&[], "Name"),
    }
}

impl Codec for EnumMap<Extension, IndexSet<Text>> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        Extension::VARIANTS.iter().copied().map(|kind| reader.element(node, &[kind.container()], kind.into()).map(|values| (kind, values))).collect()
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.iter().try_for_each(|(kind, values)| writer.element(node, &[kind.container()], kind.into(), values)) }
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

fn document_entry(guid: TypedUuid<Document>) -> String { format!("{DOCUMENTS}/{guid}") }

fn schema_extensions(reader: &Reader<'_>, root: Node) -> Validated<EnumMap<Extension, IndexSet<Text>>, BcfError> {
    let xot = reader.xot;
    let attributes = (|| {
        let namespace = xot.namespace_for_name(xot.node_name(root)?);
        Some((xot.name_ns("simpleType", namespace)?, xot.name_ns("enumeration", namespace)?, xot.name("name")?, xot.name("value")?))
    })();
    let mut declared = EnumMap::<Extension, IndexSet<Text>>::default();
    attributes
        .into_iter()
        .flat_map(|(simple_type, enumeration, name, value)| {
            xot.descendants(root).filter(move |&node| xot.node_name(node) == Some(enumeration)).filter_map(move |node| {
                let owner = xot.ancestors(node).find(|&ancestor| xot.node_name(ancestor) == Some(simple_type))?;
                let restricted = xot.get_attribute(owner, name)?;
                let kind =
                    Extension::VARIANTS.iter().copied().find(|&kind| (kind != Extension::User && restricted == <&str>::from(kind)) || (kind == Extension::User && restricted == "UserIdType"))?;
                Some((kind, xot.get_attribute(node, value)?))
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
