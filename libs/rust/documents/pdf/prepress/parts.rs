use core::ops::Range;
use core::{iter, slice, str};
use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{METADATA, PARENT, ROOT, TYPE, VERSION};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, dictionary};
use nonempty_collections::NEVec;
use xmlparser::XmlCharExt as _;

use crate::objects::{PDF_2_0, entry, nested, page_id, place, resolved, version};
use crate::{Document, PdfError};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const DPART: &[u8] = b"DPart";
pub(crate) const DPART_ROOT: &[u8] = b"DPartRoot";
const DPART_ROOT_NODE: &[u8] = b"DPartRootNode";
const DPARTS: &[u8] = b"DParts";
const DPM: &[u8] = b"DPM";
const END: &[u8] = b"End";
const NODE_NAME_LIST: &[u8] = b"NodeNameList";
const RECORD_LEVEL: &[u8] = b"RecordLevel";
const START: &[u8] = b"Start";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HIERARCHY]

#[derive(Debug, Clone)]
pub struct Parts {
    pub root: Part,
    pub record_level: Option<usize> = None,
    pub level_names: Vec<String> = Vec::new(),
}

impl Parts {
    pub fn level(&self, target: usize) -> impl Iterator<Item = &Part> {
        nodes(slice::from_ref(&self.root).iter(), target, |part| match &part.content {
            Content::Children(children) => Some(children.iter()),
            Content::Pages(_) => None,
        })
    }

    pub fn level_mut(&mut self, target: usize) -> impl Iterator<Item = &mut Part> { nodes(slice::from_mut(&mut self.root).iter_mut(), target, |part| part.content.children_mut()) }

    pub fn records(&self) -> impl Iterator<Item = &Part> { self.record_level.into_iter().flat_map(|depth| self.level(depth)) }

    pub fn records_mut(&mut self) -> impl Iterator<Item = &mut Part> { self.record_level.map(move |depth| self.level_mut(depth)).into_iter().flatten() }

    pub(crate) fn values(&mut self) -> impl Iterator<Item = &mut Object> {
        let mut pending = vec![&mut self.root];
        iter::from_fn(move || {
            let Part { content, metadata, properties } = pending.pop()?;
            pending.extend(content.children_mut().into_iter().flatten());
            Some(iter::chain(metadata, properties))
        })
        .flatten()
        .flat_map(Dictionary::iter_mut)
        .map(|(_, value)| value)
    }

    pub(crate) fn selected(&self, selections: &[(usize, ObjectId)], offset: usize) -> Result<Vec<Self>, PdfError> {
        let span = self.root.pages();
        selections.iter().try_for_each(|&(page, _)| span.contains(&page).ok_or(PartError::Selection { page, start: span.start, end: span.end }))?;
        offset.checked_add(selections.len()).ok_or(PartError::Overflow)?;
        selections
            .chunk_by(|left, right| self.record_level != Some(0) || left.0 < right.0)
            .map(|run| {
                let mut projection = Projection { selections, offset, depth: 0 };
                let root = projection.node(&self.root, run, 0)?;
                let record_level = self.record_level.filter(|&record| record <= projection.depth);
                let level_names = self.level_names.iter().take(projection.depth + 1).cloned().collect();
                Ok(Self { root, record_level, level_names })
            })
            .collect()
    }
}

#[derive(Debug, Clone)]
pub struct Part {
    pub content: Content,
    pub metadata: Option<Dictionary> = None,
    pub properties: Option<Dictionary> = None,
}

impl Part {
    #[must_use]
    pub fn pages(&self) -> Range<usize> { self.boundary(NEVec::first).start..self.boundary(NEVec::last).end }

    pub fn path(&self, page: usize) -> impl Iterator<Item = &Self> {
        iter::successors(self.pages().contains(&page).then_some(self), move |part| match &part.content {
            Content::Pages(_) => None,
            Content::Children(children) => child_at(children, page).filter(|child| child.boundary(NEVec::first).start <= page),
        })
    }

    #[stacksafe::stacksafe]
    fn boundary(&self, edge: fn(&NEVec<Self>) -> &Self) -> &Range<usize> {
        match &self.content {
            Content::Pages(pages) => pages,
            Content::Children(children) => edge(children).boundary(edge),
        }
    }
}

#[derive(Debug, Clone)]
pub enum Content {
    Pages(Range<usize>),
    Children(NEVec<Part>),
}

impl Content {
    fn branch(parts: impl Iterator<Item = Result<Part, PdfError>>) -> Result<Self, PdfError> {
        NEVec::try_from_vec(parts.collect::<Result<_, _>>()?).map(Self::Children).ok_or(PartError::Empty.into())
    }

    fn children_mut(&mut self) -> Option<slice::IterMut<'_, Part>> {
        match self {
            Self::Children(children) => Some(children.iter_mut()),
            Self::Pages(_) => None,
        }
    }
}

struct Projection<'pages> {
    selections: &'pages [(usize, ObjectId)],
    offset: usize,
    depth: usize,
}

impl Projection<'_> {
    #[stacksafe::stacksafe]
    fn node(&mut self, part: &Part, run: &[(usize, ObjectId)], depth: usize) -> Result<Part, PdfError> {
        self.depth = self.depth.max(depth);
        let content = match &part.content {
            Content::Pages(_) => {
                let range = self.selections.subslice_range(run).ok_or(PartError::Empty)?;
                Content::Pages(self.offset + range.start..self.offset + range.end)
            }
            Content::Children(children) => self.branch(children, run, depth + 1)?,
        };
        Ok(Part { content, metadata: part.metadata.clone(), properties: part.properties.clone() })
    }

    fn branch(&mut self, children: &NEVec<Part>, mut run: &[(usize, ObjectId)], depth: usize) -> Result<Content, PdfError> {
        Content::branch(iter::from_fn(|| {
            let &(first, _) = run.first()?;
            Some(
                child_at(children, first)
                    .ok_or_else(|| PartError::Selection { page: first, start: children.first().boundary(NEVec::first).start, end: children.last().boundary(NEVec::last).end }.into())
                    .and_then(|child| {
                        let end = child.boundary(NEVec::last).end;
                        let count = run.chunk_by(|left, right| left.0 < right.0 && right.0 < end).next().ok_or(PartError::Empty)?.len();
                        self.node(child, run.split_off(..count).ok_or(PartError::Empty)?, depth)
                    }),
            )
        }))
    }
}

// --- [FAILURES]

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum PartError {
    #[error("leaf ranges must partition the page tree starting at page {0}")]
    Partition(usize),
    #[error("page {page} lies outside the part hierarchy from {start} to {end} (exclusive)")]
    Selection { page: usize, start: usize, end: usize },
    #[error("the projected page range exceeds the page index representation")]
    Overflow,
    #[error("object {id:?} {violation}")]
    Object { id: ObjectId, violation: Violation },
    #[error("page {page:?} must refer to its leaf part {part:?}")]
    Backlink { page: ObjectId, part: ObjectId },
    #[error("a child array must contain at least one part")]
    Empty,
    #[error("part properties cannot replace structural entries, DPM or XMP")]
    Properties,
    #[error("record level {level} exceeds the hierarchy depth {depth}")]
    RecordLevel { level: usize, depth: usize },
    #[error("node names must supply one XML name token per hierarchy level")]
    NodeNames,
    #[error("DPM keys must be XML name tokens")]
    Key,
    #[error("DPM contains a value without a PDF metadata representation")]
    Value,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Violation {
    #[display("occurs more than once in the part hierarchy")]
    Repeated,
    #[display("must refer to its immediate parent")]
    Parent,
    #[display("must have either a page range or children")]
    Content,
    #[display("does not refer to a page in this range")]
    Endpoint,
    #[display("must omit its end reference for a single page")]
    End,
    #[display("has the wrong part dictionary type")]
    Type,
}

// --- [DOCUMENTS]

struct Tree<'document> {
    source: &'document lopdf::Document,
    ids: &'document [ObjectId],
    next: usize,
    metadata: HashSet<ObjectId>,
    depth: usize,
}

impl<'document> Tree<'document> {
    fn new(source: &'document lopdf::Document, ids: &'document [ObjectId]) -> Self { Self { source, ids, next: 0, metadata: HashSet::new(), depth: 0 } }

    fn pages(&mut self, range: &Range<usize>) -> Result<&'document [ObjectId], PartError> {
        let pages = self.ids.get(range.clone()).filter(|pages| range.start == self.next && !pages.is_empty()).ok_or(PartError::Partition(self.next))?;
        self.next = range.end;
        Ok(pages)
    }

    fn complete(&self, record: Option<usize>, names: Option<&[String]>) -> Result<(), PartError> {
        (self.next == self.ids.len()).ok_or(PartError::Partition(self.next))?;
        record.into_iter().try_for_each(|level| (level <= self.depth).ok_or(PartError::RecordLevel { level, depth: self.depth }))?;
        names.is_none_or(|names| names.len() == self.depth + 1 && names.iter().all(|name| token(name))).ok_or(PartError::NodeNames)
    }

    #[stacksafe::stacksafe]
    fn decode(&mut self, seen: &mut HashSet<ObjectId>, id: ObjectId, parent: ObjectId, depth: usize) -> Result<Part, PdfError> {
        seen.insert(id).ok_or(PartError::Object { id, violation: Violation::Repeated })?;
        self.depth = self.depth.max(depth);
        let raw = part_dictionary(self.source, id, DPART)?;
        (reference(raw, PARENT)? == Some(parent)).ok_or(PartError::Object { id, violation: Violation::Parent })?;
        let content = match (reference(raw, START)?, reference(raw, END)?, children(self.source, raw)?) {
            (Some(first), end, None) => {
                (end != Some(first)).ok_or(PartError::Object { id, violation: Violation::End })?;
                let start = self.next;
                (self.ids.get(start) == Some(&first)).ok_or(PartError::Object { id: first, violation: Violation::Endpoint })?;
                let last = end.unwrap_or(first);
                let stop = self.ids[start..].iter().position(|&page| page == last).ok_or(PartError::Object { id: last, violation: Violation::Endpoint })?;
                let range = start..start + stop + 1;
                self.pages(&range)?.iter().try_for_each(|&page| {
                    let target = reference(self.source.get_dictionary(page)?, DPART)?;
                    (target == Some(id)).ok_or(PdfError::from(PartError::Backlink { page, part: id }))
                })?;
                Ok(Content::Pages(range))
            }
            (None, None, Some(children)) => Content::branch(children.map(|child| self.decode(seen, child?, id, depth + 1))),
            _ => Err(PartError::Object { id, violation: Violation::Content }.into()),
        }?;
        let metadata = nested(self.source, raw, &[DPM])?;
        metadata.into_iter().try_for_each(|fields| dpm(self.source, fields, &mut self.metadata))?;
        let properties = raw.iter().filter(|(key, _)| !managed(key)).map(|(key, value)| (key.clone(), value.clone())).collect::<Dictionary>();
        let properties = (!properties.is_empty()).then_some(properties);
        Ok(Part { content, metadata: metadata.cloned(), properties })
    }

    fn install(mut self, updates: &mut lopdf::Document, parts: Parts, previous: Option<ObjectId>) -> Result<(), PdfError> {
        let previous_dictionary = previous.map(|id| self.source.get_dictionary(id)).transpose()?;
        let root = previous.map_or_else(|| updates.try_new_object_id(), Ok)?;
        let previous_node = previous_dictionary.map(|dictionary| dictionary.get(DPART_ROOT_NODE)?.as_reference()).transpose()?;
        let node = self.encode(updates, parts.root, previous_node, root, 0)?;
        let names = (!parts.level_names.is_empty()).then_some(parts.level_names);
        self.complete(parts.record_level, names.as_deref())?;
        let mut dictionary = previous_dictionary.cloned().unwrap_or_else(|| dictionary! { TYPE => Object::Name(DPART_ROOT.to_vec()) });
        dictionary.set(DPART_ROOT_NODE, node);
        let record = parts.record_level.map(i64::try_from).transpose().map_err(lopdf::Error::from)?;
        (record_level(self.source, &dictionary)? != parts.record_level).then(|| place(&mut dictionary, RECORD_LEVEL, record.map(Object::Integer)));
        (level_names(self.source, &dictionary)? != names).then(|| {
            let list = names.map(|values| Object::Array(values.into_iter().map(|name| Object::Name(name.into_bytes())).collect()));
            place(&mut dictionary, NODE_NAME_LIST, list);
        });
        updates.set_object(root, dictionary);
        previous
            .is_none()
            .then(|| {
                let mut catalog = self.source.catalog()?.clone();
                catalog.set(DPART_ROOT, root);
                (version(self.source)? < PDF_2_0).then(|| catalog.set(VERSION, PDF_2_0));
                updates.set_object(self.source.trailer.get(ROOT)?.as_reference()?, catalog);
                Ok::<_, PdfError>(())
            })
            .transpose()?;
        Ok(())
    }

    #[stacksafe::stacksafe]
    fn encode(&mut self, updates: &mut lopdf::Document, part: Part, previous: Option<ObjectId>, parent: ObjectId, depth: usize) -> Result<ObjectId, PdfError> {
        self.depth = self.depth.max(depth);
        let raw = previous.map(|id| self.source.get_dictionary(id)).transpose()?;
        let id = previous.map_or_else(|| updates.try_new_object_id(), Ok)?;
        let mut dictionary = part.properties.unwrap_or_default();
        dictionary.iter().all(|(key, _)| !managed(key)).ok_or(PartError::Properties)?;
        let kind = raw.map_or_else(|| Some(Object::Name(DPART.to_vec())), |fields| fields.as_hashmap().get(TYPE).cloned());
        place(&mut dictionary, TYPE, kind);
        dictionary.set(PARENT, parent);
        let metadata = match (part.metadata, raw) {
            (Some(fields), Some(prior)) if nested(self.source, prior, &[DPM])? == Some(&fields) => Some(match prior.get(DPM)? {
                reference @ Object::Reference(_) => reference.clone(),
                _ => Object::Dictionary(fields),
            }),
            (Some(fields), _) => {
                dpm(self.source, &fields, &mut self.metadata)?;
                Some(Object::Dictionary(fields))
            }
            (None, _) => None,
        };
        place(&mut dictionary, DPM, metadata);
        match part.content {
            Content::Pages(range) => {
                let pages = self.pages(&range)?;
                let (&first, remaining) = pages.split_first().ok_or(PartError::Partition(range.start))?;
                dictionary.set(START, first);
                place(&mut dictionary, END, remaining.last().copied().map(Object::Reference));
                pages.iter().try_for_each(|&page| backlink(self.source, updates, page, Some(id)))?;
            }
            Content::Children(parts) => {
                let prior = raw.map(|fields| children(self.source, fields)).transpose()?.flatten().into_iter().flatten().collect::<Result<Vec<_>, _>>()?;
                let count = parts.len().get();
                let mut refs = parts.into_iter().enumerate().map(|(index, child)| self.encode(updates, child, prior.get(index).copied(), id, depth + 1));
                let value = match raw {
                    Some(fields) if count == prior.len() => {
                        refs.try_for_each(|child| child.and(Ok(())))?;
                        fields.get(DPARTS)?.clone()
                    }
                    _ => groups(&refs.collect::<Result<Vec<_>, _>>()?),
                };
                dictionary.set(DPARTS, value);
            }
        }
        let unchanged = raw.is_some_and(|raw| {
            let original = raw.iter().filter(|(key, value)| key.as_slice() != METADATA && !value.is_null()).count();
            let current = dictionary.iter().filter(|(_, value)| !value.is_null()).count();
            original == current && dictionary.iter().all(|(key, value)| value.is_null() || raw.as_hashmap().get(key) == Some(value))
        });
        (!unchanged).then(|| updates.set_object(id, dictionary));
        Ok(id)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

pub fn read(document: &Document) -> Result<Option<Parts>, PdfError> {
    let source = document.structure()?;
    source.catalog()?.has(DPART_ROOT).then(|| declared(source, &page_ids(document)?)).transpose().map(Option::flatten)
}

pub fn edit<T>(document: &Document, edit: impl FnOnce(&mut Option<Parts>) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    document.revise(|source, updates| {
        let ids = page_ids(document)?;
        let mut plan = declared(source, &ids)?;
        let result = edit(&mut plan)?;
        let catalog = source.catalog()?;
        let previous = reference(catalog, DPART_ROOT)?;
        match (previous, plan) {
            (None, None) => (),
            (previous, Some(plan)) => Tree::new(source, &ids).install(updates, plan, previous)?,
            (Some(_), None) => {
                let mut catalog = catalog.clone();
                drop(catalog.remove(DPART_ROOT));
                updates.set_object(source.trailer.get(ROOT)?.as_reference()?, catalog);
                ids.into_iter().try_for_each(|page| backlink(source, updates, page, None))?;
            }
        }
        Ok(result)
    })
}

pub(crate) fn declared(source: &lopdf::Document, ids: &[ObjectId]) -> Result<Option<Parts>, PdfError> {
    directory(source)?
        .map(|(root, directory, node)| {
            let mut tree = Tree::new(source, ids);
            let root = tree.decode(&mut HashSet::new(), node, root, 0)?;
            let record_level = record_level(source, directory)?;
            let names = level_names(source, directory)?;
            tree.complete(record_level, names.as_deref())?;
            Ok(Parts { root, record_level, level_names: names.unwrap_or_default() })
        })
        .transpose()
}

pub(crate) fn write(structure: &mut lopdf::Document, ids: &[ObjectId], plan: Parts) -> Result<(), PdfError> {
    let mut updates = lopdf::Document::new_from_prev(structure);
    Tree::new(structure, ids).install(&mut updates, plan, None)?;
    structure.max_id = updates.max_id;
    structure.objects.extend(updates.objects);
    Ok(())
}

pub(crate) fn contains(source: &lopdf::Document, id: ObjectId) -> Result<bool, PdfError> {
    let mut pending = directory(source)?.into_iter().map(|(_, _, node)| node).collect::<Vec<_>>();
    let mut seen = HashSet::new();
    iter::from_fn(|| {
        let node = pending.pop()?;
        Some((node != id && seen.insert(node)).then(|| children(source, source.get_dictionary(node)?)?.into_iter().flatten().process_results(|ids| pending.extend(ids))).transpose().map(|_| node))
    })
    .process_results(|mut ids| ids.any(|node| node == id))
}

// --- [HIERARCHY]

fn nodes<I>(root: I, target: usize, children: impl Fn(I::Item) -> Option<I>) -> impl Iterator<Item = I::Item>
where I: Iterator {
    let mut pending = vec![root];
    iter::from_fn(move || {
        let depth = pending.len().checked_sub(1)?;
        Some(match pending.last_mut()?.next() {
            Some(part) if depth == target => Some(part),
            Some(part) => {
                pending.extend(children(part));
                None
            }
            None => {
                drop(pending.pop());
                None
            }
        })
    })
    .flatten()
}

fn child_at(children: &NEVec<Part>, page: usize) -> Option<&Part> {
    let parts = children.iter().as_slice();
    parts.get(parts.partition_point(|child| child.boundary(NEVec::last).end <= page))
}

// --- [PAGE_REFERENCES]

fn page_ids(document: &Document) -> Result<Vec<ObjectId>, PdfError> { document.as_ref().pages().iter().map(page_id).collect::<Result<_, _>>().map_err(PdfError::from) }

fn backlink(source: &lopdf::Document, updates: &mut lopdf::Document, page: ObjectId, part: Option<ObjectId>) -> Result<(), PdfError> {
    let dictionary = source.get_dictionary(page)?;
    let target = part.map(Object::Reference);
    (dictionary.as_hashmap().get(DPART) != target.as_ref()).then(|| {
        let mut dictionary = dictionary.clone();
        place(&mut dictionary, DPART, target);
        updates.set_object(page, dictionary);
    });
    Ok(())
}

// --- [DICTIONARIES]

fn directory(source: &lopdf::Document) -> Result<Option<(ObjectId, &Dictionary, ObjectId)>, PdfError> {
    reference(source.catalog()?, DPART_ROOT)?
        .map(|root| {
            let directory = part_dictionary(source, root, DPART_ROOT)?;
            Ok((root, directory, directory.get(DPART_ROOT_NODE)?.as_reference()?))
        })
        .transpose()
}

fn part_dictionary<'document>(source: &'document lopdf::Document, id: ObjectId, name: &[u8]) -> Result<&'document Dictionary, PdfError> {
    let dictionary = source.get_dictionary(id)?;
    let actual = entry(source, dictionary, TYPE)?.map(Object::as_name).transpose()?;
    actual.is_none_or(|actual| actual == name).ok_or(PartError::Object { id, violation: Violation::Type })?;
    Ok(dictionary)
}

fn managed(key: &[u8]) -> bool { matches!(key, TYPE | PARENT | DPARTS | START | END | DPM | METADATA) }

fn reference(dictionary: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> { dictionary.as_hashmap().get(key).filter(|value| !value.is_null()).map(Object::as_reference).transpose() }

fn children<'document>(source: &'document lopdf::Document, dictionary: &'document Dictionary) -> Result<Option<impl Iterator<Item = Result<ObjectId, PdfError>>>, PdfError> {
    let group = move |item: &'document Object| {
        let entries = resolved(source, item)?.as_array()?;
        (!entries.is_empty()).ok_or(PartError::Empty)?;
        Ok::<_, PdfError>(entries)
    };
    Ok(entry(source, dictionary, DPARTS)?.map(Object::as_array).transpose()?.map(|arrays| arrays.iter().map(group).flatten_ok().map(|item| Ok(item?.as_reference()?))))
}

fn groups(refs: &[ObjectId]) -> Object {
    const CHILDREN_PER_ARRAY: usize = 8192;
    Object::Array(refs.chunks(CHILDREN_PER_ARRAY).map(|chunk| Object::Array(chunk.iter().copied().map(Object::Reference).collect())).collect())
}

// --- [LEVELS]

fn record_level(source: &lopdf::Document, dictionary: &Dictionary) -> Result<Option<usize>, lopdf::Error> {
    entry(source, dictionary, RECORD_LEVEL)?.map(|value| usize::try_from(value.as_i64()?).map_err(lopdf::Error::from)).transpose()
}

fn level_names(source: &lopdf::Document, dictionary: &Dictionary) -> Result<Option<Vec<String>>, PdfError> {
    entry(source, dictionary, NODE_NAME_LIST)?.map(|value| value.as_array()?.iter().map(|name| Ok(str::from_utf8(resolved(source, name)?.as_name()?)?.to_owned())).collect()).transpose()
}

// --- [METADATA]

fn token(name: &str) -> bool { !name.is_empty() && name.chars().all(|character| character.is_xml_name()) }

fn dpm(source: &lopdf::Document, metadata: &Dictionary, known: &mut HashSet<ObjectId>) -> Result<(), PdfError> {
    #[stacksafe::stacksafe]
    fn field(source: &lopdf::Document, value: &Object, known: &mut HashSet<ObjectId>) -> Result<(), PdfError> {
        match value {
            Object::Reference(id) if known.insert(*id) => field(source, resolved(source, value)?, known),
            Object::Array(items) => items.iter().try_for_each(|item| field(source, item, known)),
            Object::Dictionary(dictionary) => dpm(source, dictionary, known),
            Object::Name(name) => str::from_utf8(name).map(|_| ()).map_err(PdfError::from),
            Object::Reference(_) | Object::String(..) | Object::Boolean(_) | Object::Integer(_) => Ok(()),
            Object::Real(number) if number.is_finite() => Ok(()),
            _ => Err(PartError::Value.into()),
        }
    }

    metadata.iter().try_for_each(|(key, value)| {
        token(str::from_utf8(key)?).ok_or(PartError::Key)?;
        field(source, value, known)
    })
}
