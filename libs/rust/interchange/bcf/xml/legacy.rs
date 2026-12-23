use core::cell::RefCell;
use core::iter;
use std::collections::HashMap;
use std::collections::hash_map::Entry;

use indexmap::IndexMap;
use newtype_uuid::{GenericUuid as _, TypedUuid};
use nonempty_collections::NEVec;
use sha2::digest::consts::U16;
use sha2::{Digest as _, Sha256};
use typed_path::{Utf8UnixPath, Utf8UnixPathBuf};
use uuid::{Builder, Uuid};
use xot::{Node, Xot};

use super::{Reader, ancestor, named, namespace, next_element};
use crate::archive::{archive_error, resolve};
use crate::issues::Document;
use crate::markup::{DOCUMENT_REFERENCE, DOCUMENT_REFERENCES, FILE, TOPIC};
use crate::{BcfError, Text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Upgrade {
    documents: RefCell<IndexMap<TypedUuid<Document>, Document>>,
    attachments: RefCell<HashMap<Utf8UnixPathBuf, TypedUuid<Document>>>,
}

impl Upgrade {
    pub(crate) fn attachment(&self, reader: &Reader<'_>, name: &str) -> Result<TypedUuid<Document>, BcfError> {
        let path = resolve(reader.entry, name)?;
        match self.attachments.borrow_mut().entry(path) {
            Entry::Occupied(held) => Ok(*held.get()),
            Entry::Vacant(vacant) => {
                let attachment = vacant.key();
                let content = reader.archive.read(attachment).map_err(archive_error(attachment.as_str()))?;
                let filename = Text::try_new(attachment.file_name().unwrap_or(attachment.as_str()))?;
                let identity = TypedUuid::from_untyped_uuid(derive_guid(&[&(filename.len() as u64).to_le_bytes(), filename.as_bytes(), &content]));
                self.documents.borrow_mut().entry(identity).or_insert(Document { filename, description: None, content });
                vacant.insert(identity);
                Ok(identity)
            }
        }
    }

    pub(crate) fn into_documents(self) -> IndexMap<TypedUuid<Document>, Document> { self.documents.into_inner() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn derive_guid(parts: &[&[u8]]) -> Uuid {
    let digest = parts.iter().fold(Sha256::new(), Sha256::chain_update).finalize();
    Builder::from_custom_bytes(digest.split::<U16>().0.into()).into_uuid()
}

pub(super) fn convert(xot: &mut Xot, root: Node, entry: &Utf8UnixPath) -> Result<(), BcfError> {
    const DEFAULT_VISIBILITY: &str = "DefaultVisibility";
    const UPGRADES: &[(&[&str], &str, &str, &[&str])] = &[
        (&["Header"], FILE, FILE, &["Files"]),
        (&[TOPIC], "ReferenceLink", "ReferenceLink", &["ReferenceLinks"]),
        (&[TOPIC], "Labels", "Label", &["Labels"]),
        (&[TOPIC], DOCUMENT_REFERENCE, DOCUMENT_REFERENCE, &[DOCUMENT_REFERENCES]),
        (&[TOPIC], "RelatedTopic", "RelatedTopic", &["RelatedTopics"]),
        (&[], "Comment", "Comment", &[TOPIC, "Comments"]),
        (&[], "Viewpoints", "ViewPoint", &[TOPIC, "Viewpoints"]),
        (&[], "Bitmap", "Bitmap", &["Bitmaps"]),
        (&["Components"], "ViewSetupHints", "ViewSetupHints", &["Visibility"]),
        (&["Components", "Coloring", "Color"], "Component", "Component", &["Components"]),
    ];

    let default_visibility = xot.add_name(DEFAULT_VISIBILITY);
    let group = |tree: &mut Xot, parent, child, renamed, ancestors: &[&str]| {
        let moved = NEVec::try_from_vec(named(tree, parent, child).collect());
        moved.map_or(Ok(()), |moved| {
            let unstated = ancestors == ["Visibility"] && named(tree, parent, "Visibility").next().is_none();
            let name = tree.add_name_ns(renamed, namespace(tree, parent));
            moved.iter().for_each(|&node| tree.set_element_name(node, name));
            let holder = ancestor(tree, parent, ancestors)?;
            unstated.then(|| tree.set_attribute(holder, default_visibility, "true"));
            moved.into_iter().try_for_each(|node| tree.append(holder, node))
        })
    };

    UPGRADES
        .iter()
        .try_for_each(|&(parents, child, renamed, ancestors)| {
            let first = next_element(xot, root, parents, None);
            iter::repeat(())
                .scan(first, |next, ()| {
                    let parent = (*next)?;
                    *next = next_element(xot, root, parents, Some(parent));
                    Some(group(xot, parent, child, renamed, ancestors))
                })
                .collect::<Result<(), _>>()
        })
        .map_err(|source| BcfError::Xml { entry: entry.as_str().into(), source })
}
