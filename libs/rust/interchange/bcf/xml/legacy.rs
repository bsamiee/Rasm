use sha2::digest::consts::U16;
use sha2::{Digest as _, Sha256};
use typed_path::Utf8UnixPath;
use uuid::{Builder, Uuid};
use xot::{Node, Xot};

use super::{ancestor, elements, named, namespace};
use crate::BcfError;
use crate::markup::{DOCUMENT_REFERENCE, DOCUMENT_REFERENCES, FILE, TOPIC};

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
        let moved = named(tree, parent, child).collect::<Vec<_>>();
        match &moved {
            deref!([]) => Ok(()),
            deref!([_, ..]) => {
                let unstated = ancestors == ["Visibility"] && named(tree, parent, "Visibility").next().is_none();
                let name = tree.add_name_ns(renamed, namespace(tree, parent));
                moved.iter().for_each(|&node| tree.set_element_name(node, name));
                let holder = ancestor(tree, parent, ancestors)?;
                unstated.then(|| tree.set_attribute(holder, default_visibility, "true"));
                moved.into_iter().try_for_each(|node| tree.append(holder, node))
            }
        }
    };
    UPGRADES
        .iter()
        .try_for_each(|&(parents, child, renamed, ancestors)| elements(xot, root, parents).try_for_each(|parent| group(xot, parent, child, renamed, ancestors)))
        .map_err(|source| BcfError::Xml { entry: entry.as_str().into(), source })
}
