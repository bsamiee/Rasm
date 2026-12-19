use core::cmp::Ordering;

use either::Either;
use indexmap::{IndexMap, IndexSet};
use itertools::EitherOrBoth;
use jiff::{Timestamp, civil};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use validated::Validated;
use xot::Node;

use crate::issues::Document;
use crate::visualization::{Image, Visualization};
use crate::xml::{AndThen as _, Codec, GUID, Keyed, Reader, Writer, codec, holds_text, sides};
use crate::{BcfError, IfcGuid, Text};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const TOPIC: &str = "Topic";
pub(crate) const FILE: &str = "File";
pub(crate) const IS_EXTERNAL: &str = "IsExternal";
pub(crate) const REFERENCE: &str = "Reference";
const COMMENT: &str = "Comment";
pub(crate) const DOCUMENT_REFERENCE: &str = "DocumentReference";
pub(crate) const DOCUMENT_REFERENCES: &str = "DocumentReferences";
const DOCUMENT_GUID: &str = "DocumentGuid";
const URL: &str = "Url";
const VIEWPOINT: &str = "Viewpoint";
const SNAPSHOT: &str = "Snapshot";
const VISUALIZATION_INFO: &str = "VisualizationInfo";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Topic {
    pub files: Vec<File>,
    pub server_assigned_id: Option<Text>,
    pub r#type: Option<Text>,
    pub status: Option<Text>,
    pub reference_links: Vec<Text>,
    pub title: Text,
    pub priority: Option<Text>,
    pub index: Option<i32>,
    pub labels: IndexSet<Text>,
    pub creation_date: Either<Timestamp, civil::DateTime>,
    pub creation_author: Text,
    pub modified_date: Option<Either<Timestamp, civil::DateTime>>,
    pub modified_author: Option<Text>,
    pub due_date: Option<Either<Timestamp, civil::DateTime>>,
    pub assigned_to: Option<Text>,
    pub stage: Option<Text>,
    pub description: Option<Text>,
    pub bim_snippet: Option<BimSnippet>,
    pub document_references: IndexMap<TypedUuid<DocumentReference>, DocumentReference>,
    pub related_topics: IndexSet<TypedUuid<Self>>,
    pub comments: IndexMap<TypedUuid<Comment>, Comment>,
    pub viewpoints: IndexMap<TypedUuid<Viewpoint>, Viewpoint>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct File {
    pub ifc_project: Option<IfcGuid>,
    pub ifc_spatial_structure_element: Option<IfcGuid>,
    pub filename: Option<Text>,
    pub date: Option<Either<Timestamp, civil::DateTime>>,
    pub reference: Option<Resource<true>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BimSnippet {
    pub snippet_type: Text,
    pub reference: Resource<false>,
    pub reference_schema: Text,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Resource<const EXTERNAL: bool> {
    pub reference: Text,
    pub content: Option<Box<[u8]>>,
}

impl<const EXTERNAL: bool> Codec for Resource<EXTERNAL> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        reader
            .external(reader.xot.parent(node).unwrap_or(node))
            .map2(Text::read(reader, node), |external, reference| (!external.unwrap_or(EXTERNAL)).then(|| reader.file(&reference)).transpose().map(|content| Self { reference, content }))
            .and_then(Validated::from)
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { reference, content } = self;
        let external = content.is_none();
        writer.attribute(writer.xot.parent(node).unwrap_or(node), &[], IS_EXTERNAL, &(external != EXTERNAL).then_some(external))?;
        reference.write(writer, node)?;
        content.iter().try_for_each(|content| writer.file(reference, content, None, zip::CompressionMethod::Deflated))
    }

    fn present(xot: &xot::Xot, node: Node) -> bool { holds_text(xot, node) }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocumentReference {
    pub target: Either<TypedUuid<Document>, Text>,
    pub description: Option<Text>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Comment {
    pub date: Either<Timestamp, civil::DateTime>,
    pub author: Text,
    pub remark: EitherOrBoth<Text, TypedUuid<Viewpoint>>,
    pub modified_date: Option<Either<Timestamp, civil::DateTime>>,
    pub modified_author: Option<Text>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Viewpoint {
    pub visualization: Option<Visualization>,
    pub snapshot: Option<Image>,
}

impl TypedUuidKind for Topic {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("topic") } }
}

impl TypedUuidKind for Comment {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("comment") } }
}

impl TypedUuidKind for Viewpoint {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("viewpoint") } }
}

impl TypedUuidKind for DocumentReference {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("document_reference") } }
}

codec! {
    Topic {
        element files(&["Header", "Files"], FILE),
        attribute server_assigned_id(&[TOPIC], "ServerAssignedId"),
        attribute r#type(&[TOPIC], "TopicType"),
        attribute status(&[TOPIC], "TopicStatus"),
        element reference_links(&[TOPIC, "ReferenceLinks"], "ReferenceLink"),
        element title(&[TOPIC], "Title"),
        element priority(&[TOPIC], "Priority"),
        element index(&[TOPIC], "Index"),
        element labels(&[TOPIC, "Labels"], "Label"),
        element creation_date(&[TOPIC], "CreationDate"),
        element creation_author(&[TOPIC], "CreationAuthor"),
        element modified_date(&[TOPIC], "ModifiedDate"),
        element modified_author(&[TOPIC], "ModifiedAuthor"),
        element due_date(&[TOPIC], "DueDate"),
        element assigned_to(&[TOPIC], "AssignedTo"),
        element stage(&[TOPIC], "Stage"),
        element description(&[TOPIC], "Description"),
        element bim_snippet(&[TOPIC], "BimSnippet"),
        keyed document_references(&[TOPIC, DOCUMENT_REFERENCES], DOCUMENT_REFERENCE, None),
        set related_topics(&[TOPIC, "RelatedTopics"], "RelatedTopic"),
        keyed comments(&[TOPIC, "Comments"], COMMENT, None),
        keyed viewpoints(&[TOPIC, "Viewpoints"], "ViewPoint", Some("Index")),
    }
    File {
        attribute ifc_project(&[], "IfcProject"),
        attribute ifc_spatial_structure_element(&[], "IfcSpatialStructureElement"),
        element filename(&[], "Filename"),
        element date(&[], "Date"),
        element reference(&[], REFERENCE),
    }
    BimSnippet {
        attribute snippet_type(&[], "SnippetType"),
        element reference(&[], REFERENCE),
        element reference_schema(&[], "ReferenceSchema"),
    }
    DocumentReference {
        inline target,
        element description(&[], "Description"),
    }
    Comment {
        element date(&[], "Date"),
        element author(&[], "Author"),
        inline remark,
        element modified_date(&[], "ModifiedDate"),
        element modified_author(&[], "ModifiedAuthor"),
    }
}

impl Codec for Either<TypedUuid<Document>, Text> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        const REFERENCED: &str = "ReferencedDocument";
        reader
            .element::<Option<TypedUuid<Document>>>(node, &[], DOCUMENT_GUID)
            .map4(
                reader.element::<Option<Text>>(node, &[], URL),
                reader.upgrade.map_or(Validated::Good(None), |_| reader.element::<Option<Text>>(node, &[], REFERENCED)),
                reader.upgrade.map_or(Validated::Good(None), |_| reader.external(node)),
                |guid, link, legacy, external| (guid, link, legacy, external),
            )
            .and_then(|target| {
                Validated::from(match target {
                    (Some(guid), None, None, _) => Ok(Self::Left(guid)),
                    (None, Some(link), None, _) | (None, None, Some(link), Some(true)) => Ok(Self::Right(link)),
                    (Some(_), Some(link), None, _) => Err(reader.refused(URL, Some(&link))),
                    (None, None, Some(name), _) => reader.upgrade.ok_or_else(|| reader.refused(REFERENCED, None)).and_then(|held| reader.attachment(held, &name)).map(Self::Left),
                    (_, _, Some(name), _) => Err(reader.refused(REFERENCED, Some(&name))),
                    (None, None, None, _) => Err(reader.refused(DOCUMENT_GUID, None)),
                })
            })
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        match self {
            Self::Left(guid) => writer.element(node, &[], DOCUMENT_GUID, guid),
            Self::Right(link) => writer.element(node, &[], URL, link),
        }
    }
}

impl Codec for EitherOrBoth<Text, TypedUuid<Viewpoint>> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> { sides(reader, reader.element(node, &[], COMMENT), reader.attribute(node, &[VIEWPOINT], GUID), COMMENT) }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let (text, viewpoint) = self.as_ref().left_and_right();
        text.into_iter().try_for_each(|text| writer.element(node, &[], COMMENT, text))?;
        viewpoint.into_iter().try_for_each(|viewpoint| writer.attribute(node, &[VIEWPOINT], GUID, viewpoint))
    }
}

impl Keyed for Comment {
    fn read_keyed(reader: &Reader<'_>, node: Node, _: TypedUuid<Self>) -> Validated<Self, BcfError> { Self::read(reader, node) }

    fn write_keyed(&self, _: TypedUuid<Self>, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.write(writer, node) }
}

impl Keyed for DocumentReference {
    fn key(reader: &Reader<'_>, node: Node, position: usize) -> Validated<TypedUuid<Self>, BcfError> { reader.legacy_key(node, position) }

    fn read_keyed(reader: &Reader<'_>, node: Node, _: TypedUuid<Self>) -> Validated<Self, BcfError> { Self::read(reader, node) }

    fn write_keyed(&self, _: TypedUuid<Self>, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.write(writer, node) }
}

impl Keyed for Viewpoint {
    fn read_keyed(reader: &Reader<'_>, node: Node, key: TypedUuid<Self>) -> Validated<Self, BcfError> {
        let read = |nested: &Reader<'_>, root| {
            nested.attribute(root, &[], GUID).and_then(|found| nested.identifies(found, Some(key))).map2(Visualization::read(nested, root), |_, visualization| visualization)
        };
        let visualization = reader.element::<Option<Text>>(node, &[], VIEWPOINT).and_then(|file| match file {
            Some(name) => reader.document(&name, VISUALIZATION_INFO, read).map(Some),
            None => Validated::Good(None),
        });
        visualization.map2(reader.element(node, &[], SNAPSHOT), |visualization, snapshot| Self { visualization, snapshot })
    }

    fn write_keyed(&self, key: TypedUuid<Self>, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { visualization, snapshot } = self;
        visualization.iter().try_for_each(|shown| {
            let name = format!("{key}.bcfv");
            writer.text(node, VIEWPOINT, &name)?;
            writer.document(&name, VISUALIZATION_INFO, |nested, root| {
                shown.write(nested, root)?;
                nested.attribute(root, &[], GUID, &key)
            })
        })?;
        writer.element(node, &[], SNAPSHOT, snapshot)
    }
}

impl Topic {
    #[must_use]
    pub fn merge_latest(self, other: Self) -> Self {
        let chronology = |held: Option<Either<Timestamp, civil::DateTime>>, stated: Option<Either<Timestamp, civil::DateTime>>| match (held, stated) {
            (Some(Either::Left(_)), Some(Either::Right(_))) | (Some(Either::Right(_)), Some(Either::Left(_))) => Ordering::Equal,
            _ => held.cmp(&stated),
        };
        let (mut newer, mut older) = match chronology(self.modified_date, other.modified_date) {
            Ordering::Less => (other, self),
            Ordering::Equal | Ordering::Greater => (self, other),
        };
        newer.comments.retain(|guid, comment| older.comments.get(guid).is_none_or(|held| chronology(comment.modified_date, held.modified_date).is_ge()));
        older.comments.extend(newer.comments);
        older.viewpoints.extend(newer.viewpoints);
        older.document_references.extend(newer.document_references);
        older.related_topics.extend(newer.related_topics);
        Self { document_references: older.document_references, related_topics: older.related_topics, comments: older.comments, viewpoints: older.viewpoints, ..newer }
    }
}
