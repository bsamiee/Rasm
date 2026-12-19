use core::cell::RefCell;

use indexmap::IndexMap;
use newtype_uuid::{GenericUuid as _, TypedUuid};
use sha2::digest::consts::U16;
use sha2::{Digest as _, Sha256};
use typed_path::Utf8UnixPath;
use uuid::Builder;
use xot::{Node, Xot};
use zip::result::ZipError;

use super::{GUID, Simple as _, ancestor, archive_error, elements, named, resolve};
use crate::markup::{DOCUMENT_GUID, FILE, IS_EXTERNAL, TOPIC, URL};
use crate::{BcfError, Document, Text};

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFERENCE: &str = "DocumentReference";

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rename(xot: &mut Xot, node: Node, name: &str) {
    let id = xot.add_name(name);
    xot.set_element_name(node, id);
}

pub(super) fn convert(
    xot: &mut Xot,
    root: Node,
    entry: &str,
    open: &(dyn Fn(&str) -> Result<Box<[u8]>, ZipError> + '_),
    held: &RefCell<IndexMap<TypedUuid<Document>, Document>>,
) -> Result<(), BcfError> {
    const REFERENCED: &str = "ReferencedDocument";
    const VISIBILITY_PATH: &[&str] = &["Components", "Visibility"];
    const DEFAULT_VISIBILITY: &str = "DefaultVisibility";
    const UPGRADES: &[(&[&str], &str, &str, &[&str])] = &[
        (&["Header"], FILE, FILE, &["Header", "Files"]),
        (&[TOPIC], "ReferenceLink", "ReferenceLink", &[TOPIC, "ReferenceLinks"]),
        (&[TOPIC], "Labels", "Label", &[TOPIC, "Labels"]),
        (&[TOPIC], REFERENCE, REFERENCE, &[TOPIC, "DocumentReferences"]),
        (&[TOPIC], "RelatedTopic", "RelatedTopic", &[TOPIC, "RelatedTopics"]),
        (&[], "Comment", "Comment", &[TOPIC, "Comments"]),
        (&[], "Viewpoints", "ViewPoint", &[TOPIC, "Viewpoints"]),
        (&[], "Bitmap", "Bitmap", &["Bitmaps"]),
        (&["Components"], "ViewSetupHints", "ViewSetupHints", VISIBILITY_PATH),
    ];
    let xml = |source| BcfError::Xml { entry: entry.into(), source };
    let default_visibility = xot.add_name(DEFAULT_VISIBILITY);
    UPGRADES
        .iter()
        .try_for_each(|&(parents, child, renamed, ancestors)| -> Result<(), xot::Error> {
            let tree = &*xot;
            let moved = elements(tree, root, parents).flat_map(|parent| named(tree, parent, child)).collect::<Vec<_>>();
            moved.iter().filter(|_| child != renamed).for_each(|&node| rename(xot, node, renamed));
            let unstated = ancestors == VISIBILITY_PATH && elements(xot, root, ancestors).next().is_none();
            let target = (!moved.is_empty()).then(|| ancestor(xot, root, ancestors)).transpose()?;
            target.filter(|_| unstated).into_iter().for_each(|holder| xot.set_attribute(holder, default_visibility, "true"));
            target.map_or(Ok(()), |holder| moved.into_iter().try_for_each(|node| xot.append(holder, node)))
        })
        .map_err(xml)?;
    elements(xot, root, &["Components", "Coloring", "Color"])
        .try_for_each(|color| {
            let components = named(xot, color, "Component").collect::<Vec<_>>();
            let holder = (!components.is_empty()).then(|| ancestor(xot, color, &["Components"])).transpose()?;
            holder.map_or(Ok(()), |holder| components.into_iter().try_for_each(|node| xot.append(holder, node)))
        })
        .map_err(xml)?;
    let derived = |parts: &[&[u8]]| {
        let digest = parts.iter().fold(Sha256::new(), Sha256::chain_update).finalize();
        Builder::from_custom_bytes(digest.split::<U16>().0.into()).into_uuid()
    };
    let external = xot.add_name("isExternal");
    let edits = xot
        .descendants(root)
        .enumerate()
        .filter_map(|(position, node)| {
            let name = xot.element(node)?.name();
            let local = xot.local_name_str(name);
            (matches!(local, REFERENCE | REFERENCED) || xot.get_attribute(node, external).is_some()).then_some((position, node, name))
        })
        .collect::<Vec<_>>();
    let (is_external, guid, document_guid) = (xot.add_name(IS_EXTERNAL), xot.add_name(GUID), xot.add_name(DOCUMENT_GUID));
    edits.iter().try_for_each(|&(position, node, name)| {
        xot.attributes_mut(node).remove(external).into_iter().for_each(|value| xot.set_attribute(node, is_external, value));
        match xot.local_name_str(name) {
            REFERENCE if xot.get_attribute(node, guid).is_none() => {
                xot.set_attribute(node, guid, derived(&[entry.as_bytes(), &position.to_le_bytes()]).to_string());
                Ok(())
            }
            REFERENCED if xot.parent(node).and_then(|holder| xot.get_attribute(holder, is_external)).map(str::trim).map(bool::decode).transpose()? == Some(true) => {
                rename(xot, node, URL);
                Ok(())
            }
            REFERENCED => {
                let location = resolve(entry, xot.string_value(node).trim())?;
                let content = open(&location).map_err(archive_error(&location))?;
                let filename = Text::try_new(Utf8UnixPath::new(&location).file_name().unwrap_or(&location))?;
                let identity = TypedUuid::<Document>::from_untyped_uuid(derived(&[&(filename.len() as u64).to_le_bytes(), filename.as_bytes(), &content]));
                let replacement = xot.new_element(document_guid);
                xot.append_text(replacement, &identity.to_string()).map_err(xml)?;
                xot.replace(node, replacement).map_err(xml)?;
                drop(held.borrow_mut().insert(identity, Document { filename, description: None, content }));
                Ok(())
            }
            _ => Ok(()),
        }
    })
}
