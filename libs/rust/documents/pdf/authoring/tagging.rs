use core::ops::Range;
use core::{fmt, mem};
use std::collections::BTreeMap;
use std::collections::btree_map::Entry;

use krilla::surface::Surface;
use krilla::tagging::{Artifact, ContentTag, Identifier, Node, TagGroup, TagKind, TagTree};
use validated::Validated;

use crate::{PdfError, Subject};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum Structure {
    Group { tag: TagKind, children: Vec<Self> },
    Element { page: usize, layer: usize, index: usize },
    Link { page: usize, index: usize, description: String },
}

#[derive(Debug, thiserror::Error)]
pub enum TagError {
    #[error("{}", fmt::from_fn(|out| {
        match layer {
            Some(layer) => write!(out, "element {index} in layer {layer} on page {page}")?,
            None => write!(out, "link {index} on page {page}")?,
        }
        out.write_str(duplicate.then_some(" appears twice in the structure tree").unwrap_or(" has no marked content"))
    }))]
    Content { page: usize, layer: Option<usize>, index: usize, duplicate: bool },
    #[error("link {index} on page {page} needs {}", ["a Link parent in the structure tree", "a description"][usize::from(*missing_description)])]
    Link { page: usize, index: usize, missing_description: bool },
}

#[derive(Default)]
pub(super) struct Marks<'structure> {
    elements: BTreeMap<[usize; 3], Option<Identifier>>,
    links: BTreeMap<[usize; 2], (&'structure str, Option<Identifier>)>,
}

impl<'structure> Marks<'structure> {
    pub(super) fn new(roots: &'structure [Structure]) -> Result<Self, TagError> {
        let mut marks = Self::default();
        roots.iter().try_for_each(|root| marks.add(root, false))?;
        Ok(marks)
    }

    #[stacksafe::stacksafe]
    fn add(&mut self, region: &'structure Structure, link: bool) -> Result<(), TagError> {
        match region {
            Structure::Group { tag, children } => children.iter().try_for_each(|child| self.add(child, matches!(tag, TagKind::Link(_)))),
            &Structure::Element { page, layer, index } => insert(self.elements.entry([page, layer, index]), None, TagError::Content { page, layer: Some(layer), index, duplicate: true }),
            Structure::Link { page, index, description } => {
                let (page, index) = (*page, *index);
                link.ok_or(TagError::Link { page, index, missing_description: false })?;
                (!description.trim().is_empty()).ok_or(TagError::Link { page, index, missing_description: true })?;
                insert(self.links.entry([page, index]), (description, None), TagError::Content { page, layer: None, index, duplicate: true })
            }
        }
    }

    // --- [CONTENT_IDENTIFIERS]

    pub(super) fn ranges(&mut self, page: usize, layer: usize, count: usize) -> impl Iterator<Item = (Range<usize>, Option<&mut Option<Identifier>>)> {
        self.elements
            .range_mut([page, layer, 0]..[page, layer, count])
            .map(|(&[_, _, index], id)| (index, Some(id)))
            .chain([(count, None)])
            .scan(0, |next, (index, id)| {
                let end = index + usize::from(id.is_some());
                Some([(mem::replace(next, end)..index, None), (index..end, id)])
            })
            .flatten()
            .filter(|(range, _)| !range.is_empty())
    }

    pub(super) fn element(&mut self, address: [usize; 3]) -> Option<&mut Option<Identifier>> { self.elements.get_mut(&address) }

    pub(super) fn link(&mut self, address: [usize; 2]) -> Option<(&'structure str, &mut Option<Identifier>)> { self.links.get_mut(&address).map(|(description, id)| (*description, id)) }

    // --- [TAG_TREE]

    pub(super) fn tree(&self, roots: &[Structure]) -> Result<TagTree, TagError> { roots.iter().map(|root| self.node(root)).collect::<Result<Vec<_>, _>>().map(TagTree::from) }

    #[stacksafe::stacksafe]
    fn node(&self, region: &Structure) -> Result<Node, TagError> {
        match region {
            Structure::Group { tag, children } => children.iter().map(|child| self.node(child)).collect::<Result<_, _>>().map(|children| TagGroup::with_children(tag.clone(), children).into()),
            &Structure::Element { page, layer, index } =>
                self.elements.get(&[page, layer, index]).copied().flatten().map(Node::from).ok_or(TagError::Content { page, layer: Some(layer), index, duplicate: false }),
            &Structure::Link { page, index, .. } => self.links.get(&[page, index]).and_then(|&(_, id)| id).map(Node::from).ok_or(TagError::Content { page, layer: None, index, duplicate: false }),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn marked(
    surface: &mut Surface<'_>,
    slot: Option<&mut Option<Identifier>>,
    enabled: bool,
    paint: impl FnOnce(&mut Surface<'_>) -> Validated<bool, (Subject, PdfError)>,
) -> Validated<(), (Subject, PdfError)> {
    let id = enabled.then(|| surface.start_tagged(slot.as_ref().map_or_else(|| ContentTag::Artifact(Artifact::default()), |_| ContentTag::Other)));
    let drawn = paint(surface);
    enabled.then(|| surface.end_tagged());
    drawn.map(|painted| slot.zip(id.filter(|_| painted)).into_iter().for_each(|(slot, id)| *slot = Some(id)))
}

fn insert<T, const N: usize>(entry: Entry<'_, [usize; N], T>, value: T, error: TagError) -> Result<(), TagError> {
    match entry {
        Entry::Vacant(slot) => {
            slot.insert(value);
            Ok(())
        }
        Entry::Occupied(_) => Err(error),
    }
}
