use core::ops::Range;
use core::{iter, str};
use std::collections::{HashMap, HashSet};

use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys::{METADATA, PARENT, ROOT, TYPE, VERSION};
use lopdf::{Dictionary, Object, ObjectId, dictionary};
use nonempty_collections::NEVec;
use xmlparser::XmlCharExt as _;

use crate::objects::{entry, page_id, place, resolved};
use crate::{Document, PdfError};

// --- [VALUES] --------------------------------------------------------------------------

const DPART_ROOT: &[u8] = b"DPartRoot";
const DPART_ROOT_NODE: &[u8] = b"DPartRootNode";
const DPART: &[u8] = b"DPart";
const DPARTS: &[u8] = b"DParts";
const DPM: &[u8] = b"DPM";
const START: &[u8] = b"Start";
const END: &[u8] = b"End";
const RECORD_LEVEL: &[u8] = b"RecordLevel";
const NODE_NAME_LIST: &[u8] = b"NodeNameList";
const CHILDREN_PER_ARRAY: usize = 8192;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HIERARCHY]

#[derive(Debug, Clone)]
pub struct Parts {
    pub root: Part,
    pub record_level: Option<usize> = None,
    pub level_names: Vec<String> = Vec::new(),
}

#[derive(Debug, Clone)]
pub struct Part {
    pub content: Content,
    pub metadata: Option<Dictionary> = None,
    pub properties: Option<Dictionary> = None,
}

#[derive(Debug, Clone)]
pub enum Content {
    Pages(Range<usize>),
    Children(NEVec<Part>),
}

impl Parts {
    pub fn level(&self, target: usize) -> impl Iterator<Item = &Part> {
        let mut pending = vec![(0, &self.root)];
        iter::from_fn(move || loop {
            let (depth, part) = pending.pop()?;
            match (depth == target, &part.content) {
                (true, _) => return Some(part),
                (false, Content::Children(children)) => pending.extend(children.iter().rev().map(|child| (depth + 1, child))),
                (false, Content::Pages(_)) => (),
            }
        })
    }

    pub fn records(&self) -> impl Iterator<Item = &Part> { self.record_level.into_iter().flat_map(|depth| self.level(depth)) }
}

impl Part {
    #[must_use]
    pub fn pages(&self) -> Range<usize> {
        fn boundary(part: &Part, edge: fn(&NEVec<Part>) -> &Part, index: fn(&Range<usize>) -> usize) -> usize {
            let mut part = part;
            loop {
                match &part.content {
                    Content::Pages(pages) => return index(pages),
                    Content::Children(children) => part = edge(children),
                }
            }
        }

        boundary(self, NEVec::first, |pages| pages.start)..boundary(self, NEVec::last, |pages| pages.end)
    }

    pub fn path(&self, page: usize) -> impl Iterator<Item = &Self> {
        iter::successors(self.pages().contains(&page).then_some(self), move |part| match &part.content {
            Content::Pages(_) => None,
            Content::Children(children) => {
                let children = children.iter().as_slice();
                let index = children.partition_point(|child| child.pages().end <= page);
                children.get(index).filter(|child| child.pages().contains(&page))
            }
        })
    }
}

// --- [PAGE_RANGES]

struct Pages {
    ids: Vec<ObjectId>,
    next: usize,
}

impl Pages {
    fn new(document: &Document) -> Result<Self, PdfError> {
        let ids = document.as_ref().pages().iter().map(page_id).collect::<Result<_, _>>()?;
        Ok(Self { ids, next: 0 })
    }

    fn take(&mut self, range: Range<usize>) -> Result<&[ObjectId], PdfError> {
        let pages = self.ids.get(range.clone()).filter(|pages| range.start == self.next && !pages.is_empty())
            .ok_or(PdfError::Parts("leaf ranges must partition pages in page-tree order"))?;
        self.next = range.end;
        Ok(pages)
    }

    fn complete(&self) -> Result<(), PdfError> {
        (self.next == self.ids.len()).then_some(()).ok_or(PdfError::Parts("leaf ranges must partition pages in page-tree order"))
    }
}

// --- [DECODING]

struct Decoder<'document> {
    source: &'document lopdf::Document,
    pages: Pages,
    indices: HashMap<ObjectId, usize>,
    parents: HashSet<ObjectId>,
    metadata: HashSet<ObjectId>,
    depth: usize,
}

impl Decoder<'_> {
    #[stacksafe::stacksafe]
    fn node(&mut self, id: ObjectId, parent: ObjectId, depth: usize) -> Result<Part, PdfError> {
        self.parents.insert(id).then_some(()).ok_or(PdfError::Parts("a DPart is referenced more than once"))?;
        self.depth = self.depth.max(depth);
        let raw = self.source.get_dictionary(id)?;
        kind(self.source, raw, DPART)?;
        (reference(raw, PARENT)? == Some(parent)).then_some(()).ok_or(PdfError::Parts("a DPart must refer to its immediate parent"))?;
        let content = match (reference(raw, START)?, reference(raw, END)?, children(self.source, raw)?) {
            (Some(first), end, None) => {
                let index = |id| self.indices.get(&id).copied().ok_or(PdfError::Parts("a DPart endpoint must refer to a page object"));
                let range = index(first)?..index(end.unwrap_or(first))? + 1;
                self.pages.take(range.clone())?.iter().try_for_each(|&page| {
                    (reference(self.source.get_dictionary(page)?, DPART)? == Some(id)).then_some(()).ok_or(PdfError::Parts("a page must refer to its own leaf DPart"))
                })?;
                Content::Pages(range)
            }
            (None, None, Some(children)) => {
                let children = children.into_iter().map(|child| self.node(child, id, depth + 1)).collect::<Result<Vec<_>, _>>()?;
                Content::Children(NEVec::try_from_vec(children).ok_or(PdfError::Parts("a branch must have at least one child"))?)
            }
            _ => return Err(PdfError::Parts("a DPart must have either a page range or children")),
        };
        let metadata = entry(self.source, raw, DPM)?.map(Object::as_dict).transpose()?;
        metadata.iter().try_for_each(|dictionary| dpm(self.source, dictionary, &mut self.metadata))?;
        let properties = raw.iter().filter(|(key, _)| !managed(key)).map(|(key, value)| (key.clone(), value.clone())).collect::<Dictionary>();
        let properties = (!properties.is_empty()).then_some(properties);
        Ok(Part { content, metadata: metadata.cloned(), properties })
    }
}

// --- [ENCODING]

struct Encoder<'document> {
    source: &'document lopdf::Document,
    updates: &'document mut lopdf::Document,
    pages: Pages,
    metadata: HashSet<ObjectId>,
    depth: usize,
}

impl Encoder<'_> {
    fn tree(&mut self, parts: &Parts, previous: Option<ObjectId>) -> Result<ObjectId, PdfError> {
        let previous_dictionary = previous.map(|id| self.source.get_dictionary(id)).transpose()?;
        let root = previous.map_or_else(|| self.updates.try_new_object_id(), Ok)?;
        let previous_node = previous_dictionary.map(|dictionary| dictionary.get(DPART_ROOT_NODE)?.as_reference()).transpose()?;
        let node = self.node(&parts.root, previous_node, root, 0)?;
        self.pages.complete()?;
        let names = (!parts.level_names.is_empty()).then_some(parts.level_names.as_slice());
        scope(parts.record_level, names, self.depth)?;
        let mut dictionary = previous_dictionary.cloned().unwrap_or_else(|| dictionary! { "Type" => Object::Name(DPART_ROOT.to_vec()) });
        dictionary.set(DPART_ROOT_NODE, node);
        (record_level(self.source, &dictionary)? != parts.record_level).then(|| {
            let record = parts.record_level.map(i64::try_from).transpose()?.map(Object::Integer);
            place(&mut dictionary, RECORD_LEVEL, record);
            Ok::<_, lopdf::Error>(())
        }).transpose()?;
        (level_names(self.source, &dictionary)?.as_deref() != names).then(|| {
            let names = names.map(|names| Object::Array(names.iter().map(|name| Object::Name(name.as_bytes().to_vec())).collect()));
            place(&mut dictionary, NODE_NAME_LIST, names);
        });
        self.updates.set_object(root, dictionary);
        Ok(root)
    }

    #[stacksafe::stacksafe]
    fn node(&mut self, part: &Part, previous: Option<ObjectId>, parent: ObjectId, depth: usize) -> Result<ObjectId, PdfError> {
        self.depth = self.depth.max(depth);
        let raw = previous.map(|id| self.source.get_dictionary(id)).transpose()?;
        let id = previous.map_or_else(|| self.updates.try_new_object_id(), Ok)?;
        let retained = |key| raw.and_then(|dictionary| dictionary.get(key).ok()).cloned();
        let mut dictionary = part.properties.clone().unwrap_or_default();
        dictionary.iter().all(|(key, _)| !managed(key)).then_some(()).ok_or(PdfError::Parts("part properties cannot replace structural entries, DPM or XMP"))?;
        place(&mut dictionary, TYPE, retained(TYPE).or_else(|| raw.is_none().then(|| Object::Name(DPART.to_vec()))));
        dictionary.set(PARENT, parent);
        let existing = raw.map(|dictionary| entry(self.source, dictionary, DPM)?.map(Object::as_dict).transpose()).transpose()?.flatten();
        part.metadata.iter().try_for_each(|dictionary| dpm(self.source, dictionary, &mut self.metadata))?;
        let metadata = match existing == part.metadata.as_ref() {
            true => retained(DPM),
            false => part.metadata.clone().map(Object::Dictionary),
        };
        place(&mut dictionary, DPM, metadata);
        match &part.content {
            Content::Pages(range) => {
                let pages = self.pages.take(range.clone())?;
                let (&first, remaining) = pages.split_first().ok_or(PdfError::Parts("a leaf must have at least one page"))?;
                dictionary.set(START, first);
                place(&mut dictionary, END, remaining.last().copied().map(Object::Reference));
                pages.iter().try_for_each(|&page| backlink(self.source, self.updates, page, Some(id)))?;
            }
            Content::Children(parts) => {
                let previous = raw.map(|dictionary| children(self.source, dictionary)).transpose()?.flatten().unwrap_or_default();
                let refs = parts.iter().enumerate().map(|(index, part)| self.node(part, previous.get(index).copied(), id, depth + 1)).collect::<Result<Vec<_>, _>>()?;
                let value = match refs == previous {
                    true => retained(DPARTS),
                    false => Some(Object::Array(refs.chunks(CHILDREN_PER_ARRAY).map(|chunk| Object::Array(chunk.iter().copied().map(Object::Reference).collect())).collect())),
                };
                place(&mut dictionary, DPARTS, value);
            }
        }
        let unchanged = raw.is_some_and(|raw| raw.len() == dictionary.len() + usize::from(raw.has(METADATA)) && dictionary.iter().all(|(key, value)| raw.get(key).ok() == Some(value)));
        (!unchanged).then(|| self.updates.set_object(id, dictionary));
        Ok(id)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

pub fn read(document: &Document) -> Result<Option<Parts>, PdfError> {
    let source = document.structure()?;
    directory(source)?.map(|(root, directory, node)| {
        let pages = Pages::new(document)?;
        let indices = pages.ids.iter().copied().enumerate().map(|(index, id)| (id, index)).collect();
        let mut decoder = Decoder { source, pages, indices, parents: HashSet::new(), metadata: HashSet::new(), depth: 0 };
        let root = decoder.node(node, root, 0)?;
        decoder.pages.complete()?;
        let record_level = record_level(source, directory)?;
        let names = level_names(source, directory)?;
        scope(record_level, names.as_deref(), decoder.depth)?;
        Ok(Parts { root, record_level, level_names: names.unwrap_or_default() })
    }).transpose()
}

pub fn edit<T>(document: &Document, edit: impl FnOnce(&mut Option<Parts>) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    document.revise(|source, updates| {
        let mut plan = read(document)?;
        let result = edit(&mut plan)?;
        let catalog = source.catalog()?;
        let previous = reference(catalog, DPART_ROOT)?;
        match (previous, plan) {
            (None, None) => (),
            (previous, Some(plan)) => {
                let mut encoder = Encoder { source, updates, pages: Pages::new(document)?, metadata: HashSet::new(), depth: 0 };
                let root = encoder.tree(&plan, previous)?;
                let mut catalog = catalog.clone();
                catalog.set(DPART_ROOT, root);
                (previous.is_none() && document.as_ref().version() < PdfVersion::Pdf20).then(|| catalog.set(VERSION, "2.0"));
                updates.set_object(source.trailer.get(ROOT)?.as_reference()?, catalog);
            }
            (Some(_), None) => {
                let mut catalog = catalog.clone();
                drop(catalog.remove(DPART_ROOT));
                updates.set_object(source.trailer.get(ROOT)?.as_reference()?, catalog);
                Pages::new(document)?.ids.into_iter().try_for_each(|page| backlink(source, updates, page, None))?;
            }
        }
        Ok(result)
    })
}

pub(crate) fn contains(source: &lopdf::Document, id: ObjectId) -> Result<bool, PdfError> {
    let mut pending = directory(source)?.into_iter().map(|(_, _, node)| node).collect::<Vec<_>>();
    let mut seen = HashSet::new();
    while let Some(node) = pending.pop() {
        match (node == id, seen.insert(node)) {
            (true, _) => return Ok(true),
            (false, true) => pending.extend(children(source, source.get_dictionary(node)?)?.into_iter().flatten()),
            (false, false) => (),
        }
    }
    Ok(false)
}

fn backlink(source: &lopdf::Document, updates: &mut lopdf::Document, page: ObjectId, part: Option<ObjectId>) -> Result<(), PdfError> {
    let dictionary = source.get_dictionary(page)?;
    let target = part.map(Object::Reference);
    (dictionary.get(DPART).ok() != target.as_ref()).then(|| {
        let mut dictionary = dictionary.clone();
        place(&mut dictionary, DPART, target);
        updates.set_object(page, dictionary);
    });
    Ok(())
}

// --- [DICTIONARIES]

fn directory(source: &lopdf::Document) -> Result<Option<(ObjectId, &Dictionary, ObjectId)>, PdfError> {
    reference(source.catalog()?, DPART_ROOT)?.map(|root| {
        let directory = source.get_dictionary(root)?;
        kind(source, directory, DPART_ROOT)?;
        Ok((root, directory, directory.get(DPART_ROOT_NODE)?.as_reference()?))
    }).transpose()
}

fn reference(dictionary: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> {
    dictionary.get(key).ok().filter(|value| !value.is_null()).map(Object::as_reference).transpose()
}

fn children(source: &lopdf::Document, dictionary: &Dictionary) -> Result<Option<Vec<ObjectId>>, PdfError> {
    entry(source, dictionary, DPARTS)?.map(|item| {
        let arrays = item.as_array()?;
        arrays.iter().try_fold(Vec::new(), |mut children, group| {
            let group = resolved(source, group)?.as_array()?;
            (!group.is_empty()).then_some(()).ok_or(PdfError::Parts("a DParts array cannot contain empty child groups"))?;
            group.iter().map(Object::as_reference).try_for_each(|reference| reference.map(|id| children.push(id)))?;
            Ok(children)
        })
    }).transpose()
}

fn record_level(source: &lopdf::Document, dictionary: &Dictionary) -> Result<Option<usize>, lopdf::Error> {
    entry(source, dictionary, RECORD_LEVEL)?.map(|value| usize::try_from(value.as_i64()?).map_err(lopdf::Error::from)).transpose()
}

fn level_names(source: &lopdf::Document, dictionary: &Dictionary) -> Result<Option<Vec<String>>, PdfError> {
    entry(source, dictionary, NODE_NAME_LIST)?.map(|value| value.as_array()?.iter().map(|name| Ok(str::from_utf8(resolved(source, name)?.as_name()?)?.to_owned())).collect()).transpose()
}

fn scope(record: Option<usize>, names: Option<&[String]>, depth: usize) -> Result<(), PdfError> {
    record.is_none_or(|record| record <= depth).then_some(()).ok_or(PdfError::Parts("record level lies outside the part hierarchy"))?;
    names.is_none_or(|names| names.len() == depth + 1 && names.iter().all(|name| token(name)))
        .then_some(()).ok_or(PdfError::Parts("node names must supply one XML name token per hierarchy level"))
}

fn kind(source: &lopdf::Document, dictionary: &Dictionary, name: &[u8]) -> Result<(), PdfError> {
    let actual = entry(source, dictionary, TYPE)?.map(Object::as_name).transpose()?;
    actual.is_none_or(|actual| actual == name).then_some(()).ok_or(PdfError::Parts("a document part dictionary has the wrong type"))
}

fn managed(key: &[u8]) -> bool { matches!(key, TYPE | PARENT | DPARTS | START | END | DPM | METADATA) }

fn token(name: &str) -> bool { !name.is_empty() && name.chars().all(|character| character.is_xml_name()) }

fn dpm(source: &lopdf::Document, metadata: &Dictionary, known: &mut HashSet<ObjectId>) -> Result<(), PdfError> {
    fn fields<'document>(dictionary: &'document Dictionary, pending: &mut Vec<&'document Object>) -> Result<(), PdfError> {
        dictionary.iter().try_for_each(|(key, value)| {
            token(str::from_utf8(key)?).then_some(()).ok_or(PdfError::Parts("DPM keys must be XML name tokens"))?;
            pending.push(value);
            Ok(())
        })
    }

    let mut pending = Vec::new();
    fields(metadata, &mut pending)?;
    while let Some(value) = pending.pop() {
        match value {
            Object::Reference(id) if known.insert(*id) => pending.push(resolved(source, value)?),
            Object::Array(items) => pending.extend(items),
            Object::Dictionary(dictionary) => fields(dictionary, &mut pending)?,
            Object::Name(name) => str::from_utf8(name).map(|_| ())?,
            Object::Reference(_) | Object::String(..) | Object::Boolean(_) | Object::Integer(_) => (),
            Object::Real(number) if number.is_finite() => (),
            _ => return Err(PdfError::Parts("DPM contains a value without a PDF metadata representation")),
        }
    }
    Ok(())
}


