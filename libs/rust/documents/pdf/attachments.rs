use core::ptr;
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashSet};

use hayro_syntax::object::dict::keys::{
    AF, AF_RELATIONSHIP, ANNOT, ANNOTS, CONTENTS, CREATION_DATE, DESC, DOS, EF, EMBEDDED_FILE, EMBEDDED_FILES, F, FILESPEC, FS, K, MAC, MOD_DATE, NAME, NAMES,
    OBJ, OBJR, P, PARAMS, PARENT_TREE, RECT, S, SIZE, STRUCT_ELEM, STRUCT_PARENT, STRUCT_TREE_ROOT, SUBTYPE, TYPE, UF, UNIX,
};
use indexmap::IndexMap;
use itertools::Itertools as _;
use jiff::Timestamp;
use kurbo::Rect;
use lopdf::{DateTime, Dictionary, Object, ObjectId, Stream, decode_text_string, dictionary, text_string};
use nonempty_collections::NEVec;

use crate::document::frame;
use crate::objects::{graph, streams};
use crate::objects::trees::{self, Kind, Leaf};
use crate::objects::{dictionary, dictionary_mut, entry, nested, page_id, place, present, resolved};
use crate::{Document, PdfError, Scope};

// --- [MODULES] -------------------------------------------------------------------------

mod association;
mod names;
pub mod portfolio;
mod revision;

// --- [VALUES] --------------------------------------------------------------------------

const FILE_ATTACHMENT: &[u8] = b"FileAttachment";
const BINARY_MEDIA_TYPE: &[u8] = b"application/octet-stream";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Location<'document> {
    Name(String),
    Associated { object: ObjectId, path: Vec<Step<'document>>, property: &'document [u8] },
    Annotation { page: usize, index: usize },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Step<'document> {
    Key(&'document [u8]),
    Index(usize),
}

#[derive(derive_more::Debug)]
pub struct Attachment<'document> {
    pub id: Option<ObjectId>,
    pub description: Option<String>,
    pub relationship: Option<&'document [u8]>,
    pub locations: Vec<Location<'document>>,
    pub files: NEVec<File<'document>>,
    #[debug(skip)]
    specification: &'document Object,
}

#[derive(derive_more::Debug)]
pub struct File<'document> {
    pub name: Option<String>,
    pub media_type: Option<&'document [u8]>,
    pub size: Option<usize>,
    pub created: Option<DateTime>,
    pub modified: Option<DateTime>,
    #[debug(skip)]
    structure: &'document lopdf::Document,
    #[debug(skip)]
    stream: &'document Stream,
}

impl<'document> File<'document> {
    pub fn bytes(&self) -> Result<Cow<'document, [u8]>, PdfError> { streams::content(self.structure, self.stream).map_err(PdfError::from) }
}

#[derive(Debug, Clone)]
pub struct Embedding<'data> {
    pub filename: &'data str,
    pub bytes: Vec<u8>,
    pub names: &'data [&'data str] = &[],
    pub associated_with: &'data [Scope] = &[],
    pub annotations: &'data [Marker<'data>] = &[],
    pub media_type: Option<&'data [u8]> = None,
    pub description: Option<&'data str> = None,
    pub relationship: Option<&'data [u8]> = None,
    pub created: Option<Timestamp> = None,
    pub modified: Option<Timestamp> = None,
}

#[derive(Debug, Clone, Copy)]
pub struct Marker<'data> {
    pub page: usize,
    pub area: Rect,
    pub icon: Option<&'data [u8]> = None,
    pub description: Option<&'data str> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read(document: &Document) -> Result<Vec<Attachment<'_>>, PdfError> {
    let structure = document.structure()?;
    let mut candidates = IndexMap::<_, (_, _, Vec<_>)>::new();
    let mut bind = |file, location| -> Result<(), lopdf::Error> {
        let (id, specification) = structure.dereference(file)?;
        candidates.entry(ptr::from_ref(specification)).or_insert_with(|| (id, specification, Vec::new())).2.push(location);
        Ok(())
    };
    directory(structure)?.try_for_each(|leaf| {
        let Leaf { key, value, .. } = leaf?;
        bind(value, Location::Name(decode_text_string(key)?))
    })?;
    association::gather(structure, &mut bind)?;
    structure.page_iter().enumerate().try_for_each(|(page, id)| {
        array(structure, structure.get_dictionary(id)?, ANNOTS)?.iter().enumerate().try_for_each(|(index, annotation)| {
            match annotation_specification(structure, annotation)? {
                Some(specification) => bind(specification, Location::Annotation { page, index }),
                None => Ok(()),
            }
        })
    })?;
    candidates.into_values().filter_map(|(id, specification, locations)| described(structure, id, specification, locations).transpose()).collect::<Result<_, _>>().map_err(PdfError::from)
}

pub fn add<'data>(document: &Document, files: impl IntoIterator<Item = Embedding<'data>>) -> Result<Document, PdfError> {
    let mut files = files.into_iter().peekable();
    match files.peek() {
        None => Ok(document.clone()),
        Some(_) => document.rewrite(|structure| attach(document, structure, files)).map(|(document, ())| document),
    }
}

pub fn remove(document: &Document, mut select: impl FnMut(&Attachment<'_>) -> bool) -> Result<Document, PdfError> {
    let mut removed = read(document)?.into_iter().filter(|attachment| select(attachment)).peekable();
    match removed.peek() {
        None => Ok(document.clone()),
        Some(_) => document.rewrite(|structure| detach(document.structure()?, structure, removed)).map(|(document, ())| document),
    }
}

// --- [PLACEMENTS]

fn attach<'data>(document: &Document, structure: &mut lopdf::Document, mut files: impl Iterator<Item = Embedding<'data>>) -> Result<(), PdfError> {
    let mut names = Vec::new();
    let mut placements = BTreeMap::<_, Vec<_>>::new();
    files.try_for_each(|file| {
        let Embedding { filename, names: offered, associated_with, annotations, .. } = file;
        let specification = Object::Reference(embedded(structure, file)?);
        let offered = match (offered, associated_with, annotations) {
            ([], [], []) => core::slice::from_ref(&filename),
            _ => offered,
        };
        names.extend(offered.iter().copied().unique().map(|name| (name, specification.clone())));
        associated_with.iter().map(|scope| scope.resolve(document)).collect::<Result<BTreeSet<_>, _>>()?.into_iter().for_each(|owner| {
            placements.entry((owner, AF)).or_default().push(specification.clone());
        });
        annotations.iter().try_for_each(|marker| {
            let (page, annotation) = annotated(document, structure, *marker, &specification)?;
            placements.entry((page, ANNOTS)).or_default().push(Object::Reference(annotation));
            Ok::<_, PdfError>(())
        })
    })?;
    placements.into_iter().try_for_each(|((id, key), added)| {
        let mut combined = array(structure, dictionary(structure.get_object(id)?)?, key)?.to_vec();
        combined.extend(added);
        set_array(structure, id, key, combined)
    })?;
    (!names.is_empty()).then(|| register_names(structure, names)).transpose()?;
    Ok(())
}

fn register_names<'data>(structure: &mut lopdf::Document, added: impl IntoIterator<Item = (&'data str, Object)>) -> Result<(), lopdf::Error> {
    let (mut indexed, taken): (BTreeMap<_, _>, Vec<_>) = directory(structure)?.map(|leaf| {
        let Leaf { key, value, .. } = leaf?;
        Ok::<_, lopdf::Error>(((key.as_str()?.to_vec(), value.clone()), decode_text_string(key)?))
    }).process_results(|entries| entries.unzip())?;
    let offered = added.into_iter().map(|(name, object)| (name.to_owned(), object));
    trees::aliases(taken, offered, |name, ordinal| format!("{name} ({ordinal})")).try_for_each(|entry| {
        let (alias, object) = entry?;
        indexed.insert(text_string(&alias).as_str()?.to_vec(), object);
        Ok::<_, lopdf::Error>(())
    })?;
    write_directory(structure, indexed)
}

// --- [REMOVAL]

fn detach<'document>(previous: &'document lopdf::Document, structure: &mut lopdf::Document, removed: impl Iterator<Item = Attachment<'document>>) -> Result<(), PdfError> {
    let mut selected = HashSet::new();
    let mut owners = BTreeSet::new();
    let mut pages = BTreeMap::<_, BTreeSet<_>>::new();
    let mut named = false;
    removed.for_each(|attachment| {
        selected.insert(ptr::from_ref(attachment.specification));
        attachment.locations.into_iter().for_each(|location| match location {
            Location::Name(_) => named = true,
            Location::Associated { object, path, property } => { owners.insert((object, path, property)); }
            Location::Annotation { page, index } => { pages.entry(page).or_default().insert(index); }
        });
    });
    let keep = |file| resolved(previous, file).map(|file| !selected.contains(&ptr::from_ref(file)));
    let formerly_reachable = structure.traverse_objects(|_| {});
    association::edit(previous, structure, owners.into_iter().map(|owner| (owner, &selected)), |removed, file, entry| {
        (!removed.contains(&ptr::from_ref(file))).then(|| entry.clone())
    })?;
    named.then(|| remove_names(previous, structure, keep)).transpose()?;
    remove_markers(previous, structure, &pages)?;
    remove_orphans(structure, formerly_reachable);
    Ok(())
}

fn remove_markers(previous: &lopdf::Document, structure: &mut lopdf::Document, pages: &BTreeMap<usize, BTreeSet<usize>>) -> Result<(), lopdf::Error> {
    let mut annotations = HashSet::new();
    let mut parent_keys = HashSet::new();
    previous.page_iter().enumerate().filter_map(|(page, id)| pages.get(&page).map(|slots| (id, slots))).try_for_each(|(id, slots)| {
        let prior = array(previous, previous.get_dictionary(id)?, ANNOTS)?;
        slots.iter().try_for_each(|&index| {
            let (identity, removed) = previous.dereference(&prior[index])?;
            annotations.extend(identity);
            parent_keys.extend(entry(previous, removed.as_dict()?, STRUCT_PARENT)?.map(Object::as_i64).transpose()?);
            Ok::<_, lopdf::Error>(())
        })?;
        let retained = array(structure, structure.get_dictionary(id)?, ANNOTS)?.iter().enumerate().filter(|(index, _)| !slots.contains(index)).map(|(_, annotation)| annotation.clone()).collect();
        set_array(structure, id, ANNOTS, retained)
    })?;
    (!annotations.is_empty()).then(|| untag(structure, &annotations)).transpose()?;
    (!parent_keys.is_empty()).then(|| drop_parent_keys(structure, &parent_keys)).transpose()?;
    Ok(())
}

fn remove_names<'document>(previous: &'document lopdf::Document, structure: &mut lopdf::Document, keep: impl Fn(&'document Object) -> Result<bool, lopdf::Error>) -> Result<(), lopdf::Error> {
    let withdrawn = directory(previous)?.map(|leaf| {
        let Leaf { key, value, .. } = leaf?;
        keep(value).map(|kept| (!kept).then_some(key))
    }).filter_map(Result::transpose).map(|key| key.and_then(Object::as_str).map(|key| (key.to_vec(), None))).collect::<Result<_, _>>()?;
    names::change(structure, withdrawn)
}

// --- [FILE_SPECIFICATIONS]

fn described<'document>(
    structure: &'document lopdf::Document, id: Option<ObjectId>, specification: &'document Object, locations: Vec<Location<'document>>,
) -> Result<Option<Attachment<'document>>, lopdf::Error> {
    specification.as_dict().ok().map(|fields| {
        let files = nested(structure, fields, &[EF])?.map(|streams| variants(structure, fields, streams)).transpose()?.flatten();
        files.map(|files| -> Result<_, lopdf::Error> {
            Ok(Attachment {
                id,
                description: entry(structure, fields, DESC)?.map(decode_text_string).transpose()?,
                relationship: entry(structure, fields, AF_RELATIONSHIP)?.map(Object::as_name).transpose()?,
                locations,
                files,
                specification,
            })
        }).transpose()
    }).transpose().map(Option::flatten)
}

fn variants<'document>(structure: &'document lopdf::Document, fields: &'document Dictionary, streams: &'document Dictionary) -> Result<Option<NEVec<File<'document>>>, lopdf::Error> {
    let mut seen = HashSet::new();
    let preferred = entry(structure, streams, UF)?.is_some();
    let files = [UF, F, DOS, MAC, UNIX].into_iter().filter_map(|key| {
        entry(structure, streams, key).transpose().map(|object| object.and_then(Object::as_stream).map(|stream| (key, stream)))
    }).filter(|result| match result {
        Ok((_, stream)) => seen.insert(ptr::from_ref(*stream)),
        Err(_) => true,
    }).map(|result| {
        let (key, stream) = result?;
        let filenames = match (key, preferred) {
            (F, false) => [UF, F, key],
            _ => [key, UF, F],
        };
        let name = filenames.into_iter().find_map(|name| entry(structure, fields, name).transpose()).transpose()?.map(decode_text_string).transpose()?;
        let parameters = nested(structure, &stream.dict, &[PARAMS])?;
        let parameter = |key| parameters.map(|dictionary| entry(structure, dictionary, key)).transpose().map(Option::flatten);
        Ok::<_, lopdf::Error>(File {
            name,
            media_type: entry(structure, &stream.dict, SUBTYPE)?.map(Object::as_name).transpose()?,
            size: parameter(SIZE)?.map(|size| usize::try_from(size.as_i64()?).map_err(lopdf::Error::from)).transpose()?,
            created: parameter(CREATION_DATE)?.and_then(Object::as_datetime),
            modified: parameter(MOD_DATE)?.and_then(Object::as_datetime),
            structure,
            stream,
        })
    }).collect::<Result<Vec<_>, _>>()?;
    Ok(NEVec::try_from_vec(files))
}

fn embedded(structure: &mut lopdf::Document, file: Embedding<'_>) -> Result<ObjectId, lopdf::Error> {
    let associated = !file.associated_with.is_empty();
    let mut parameters = Dictionary::from_iter(present([(CREATION_DATE, file.created.map(date)), (MOD_DATE, file.modified.map(date))]));
    parameters.set(SIZE, i64::try_from(file.bytes.len())?);
    let mut dictionary = dictionary! { TYPE => Object::Name(EMBEDDED_FILE.to_vec()), PARAMS => parameters };
    file.media_type.or_else(|| associated.then_some(BINARY_MEDIA_TYPE)).into_iter().for_each(|mime| dictionary.set(SUBTYPE, Object::Name(mime.to_vec())));
    let mut stream = Stream::new(dictionary, file.bytes);
    stream.compress()?;
    let embedded = structure.try_add_object(stream)?;
    let filename = text_string(file.filename);
    let mut specification = Dictionary::from_iter(present([
        (DESC, file.description.map(text_string)),
        (AF_RELATIONSHIP, file.relationship.or_else(|| associated.then_some(b"Unspecified".as_slice())).map(|name| Object::Name(name.to_vec()))),
    ]));
    specification.set(TYPE, Object::Name(FILESPEC.to_vec()));
    specification.set(F, filename.clone());
    specification.set(UF, filename);
    specification.set(EF, dictionary! { F => embedded, UF => embedded });
    structure.try_add_object(specification)
}

fn date(timestamp: Timestamp) -> Object { Object::string_literal(timestamp.strftime("D:%Y%m%d%H%M%SZ").to_string()) }

fn annotation_specification<'document>(structure: &'document lopdf::Document, annotation: &'document Object) -> Result<Option<&'document Object>, lopdf::Error> {
    match resolved(structure, annotation).and_then(Object::as_dict) {
        Ok(dictionary) if entry(structure, dictionary, SUBTYPE)?.and_then(|subtype| subtype.as_name().ok()) == Some(FILE_ATTACHMENT) => Ok(dictionary.as_hashmap().get(FS)),
        _ => Ok(None),
    }
}

// --- [ANNOTATIONS]

fn annotated(document: &Document, structure: &mut lopdf::Document, marker: Marker<'_>, specification: &Object) -> Result<(ObjectId, ObjectId), PdfError> {
    let page = document.page(marker.page)?;
    let sheet = page_id(page)?;
    let area = marker.area.abs();
    (area.is_finite() && area.width() > 0.0 && area.height() > 0.0).ok_or(PdfError::Area(marker.area))?;
    let Rect { x0, y0, x1, y1 } = frame(page).0.inverse().transform_rect_bbox(area);
    let mut annotation = dictionary! {
        TYPE => Object::Name(ANNOT.to_vec()),
        SUBTYPE => Object::Name(FILE_ATTACHMENT.to_vec()),
        RECT => Object::Array([x0, y0, x1, y1].into_iter().map(Object::Real).collect()),
        P => sheet,
        FS => specification.clone(),
    };
    present([(NAME, marker.icon.map(|name| Object::Name(name.to_vec()))), (CONTENTS, marker.description.map(text_string))]).for_each(|(key, value)| annotation.set(key, value));
    structure.try_add_object(annotation).map(|annotation| (sheet, annotation)).map_err(PdfError::from)
}

fn untag(structure: &mut lopdf::Document, annotations: &HashSet<ObjectId>) -> Result<(), lopdf::Error> {
    let removed = |node| -> Result<bool, lopdf::Error> {
        match resolved(structure, node)? {
            Object::Dictionary(object) if object.has_type(OBJR) => {
                let target = object.as_hashmap().get(OBJ).map(|target| structure.dereference(target)).transpose()?;
                Ok(target.and_then(|(id, _)| id).is_some_and(|id| annotations.contains(&id)))
            }
            _ => Ok(false),
        }
    };
    let retained = |node| removed(node).map(|removed| (!removed).then_some(node));
    let changes = reachable(structure)?.filter_map(|(id, object)| {
        object.as_dict().ok().filter(|dictionary| dictionary.has_type(STRUCT_ELEM) || dictionary.has_type(STRUCT_TREE_ROOT) || (dictionary.has(S) && dictionary.has(P))).and_then(|dictionary| {
            dictionary.as_hashmap().get(K).map(|kid| (id, kid))
        })
    }).map(|(id, kid)| match resolved(structure, kid)? {
        Object::Array(items) => {
            let kept = items.iter().map(retained).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
            let changed = kept.len() != items.len();
            let kids = (!kept.is_empty()).then(|| Object::Array(kept.into_iter().cloned().collect()));
            Ok(changed.then_some((id, kids)))
        }
        _ => removed(kid).map(|removed| removed.then_some((id, None))),
    }).filter_map(Result::transpose).collect::<Result<Vec<_>, lopdf::Error>>()?;
    changes.into_iter().try_for_each(|(id, kids)| {
        place(structure.get_dictionary_mut(id)?, K, kids);
        Ok(())
    })
}

fn drop_parent_keys(structure: &mut lopdf::Document, parent_keys: &HashSet<i64>) -> Result<(), lopdf::Error> {
    let root = nested(structure, structure.catalog()?, &[STRUCT_TREE_ROOT])?;
    let tree = root.and_then(|root| root.as_hashmap().get(PARENT_TREE));
    match tree.zip(root) {
        None => Ok(()),
        Some((tree, root)) => {
            match resolved(structure, tree)? {
                Object::Null => Ok(()),
                structure_root => {
                    let numbers = trees::leaves(structure, Some(tree), Kind::Numbers).map(|item| {
                        let item = item?;
                        item.key.as_i64().map(|number| (!parent_keys.contains(&number)).then_some((number, item.value)))
                    }).filter_map(Result::transpose).collect::<Result<BTreeMap<_, _>, _>>()?;
                    let mut root = root.clone();
                    root.set(PARENT_TREE, trees::numbers(structure_root.as_dict()?.clone(), numbers.into_iter().map(|(number, value)| (number, value.clone()))));
                    match structure.catalog()?.get(STRUCT_TREE_ROOT)? {
                        Object::Reference(owner) => *structure.get_object_mut(*owner)? = Object::Dictionary(root),
                        _ => structure.catalog_mut()?.set(STRUCT_TREE_ROOT, root),
                    }
                    Ok(())
                }
            }
        }
    }
}

// --- [OBJECTS]

fn directory(structure: &lopdf::Document) -> Result<impl Iterator<Item = Result<Leaf<'_>, lopdf::Error>>, lopdf::Error> {
    let names = nested(structure, structure.catalog()?, &[NAMES])?;
    let root = names.and_then(|names| names.as_hashmap().get(EMBEDDED_FILES));
    Ok(trees::leaves(structure, root, Kind::Names))
}

fn directory_root(structure: &lopdf::Document) -> Result<&Dictionary, lopdf::Error> {
    nested(structure, structure.catalog()?, &[NAMES, EMBEDDED_FILES])?.ok_or_else(|| lopdf::Error::DictKey("EmbeddedFiles".to_owned()))
}

fn directory_root_mut(structure: &mut lopdf::Document) -> Result<&mut Dictionary, lopdf::Error> {
    let names = structure.catalog()?.get(NAMES)?.as_reference().ok();
    match names {
        Some(id) => structure.get_dictionary_mut(id)?,
        None => structure.catalog_mut()?.get_mut(NAMES)?.as_dict_mut()?,
    }.get_mut(EMBEDDED_FILES)?.as_dict_mut()
}

fn write_directory(structure: &mut lopdf::Document, files: BTreeMap<Vec<u8>, Object>) -> Result<(), lopdf::Error> {
    let catalog = structure.catalog()?;
    let mut names = nested(structure, catalog, &[NAMES])?.cloned().unwrap_or_default();
    let tree = nested(structure, &names, &[EMBEDDED_FILES])?.cloned().unwrap_or_default();
    place(&mut names, EMBEDDED_FILES, trees::names(tree, files));
    place(structure.catalog_mut()?, NAMES, (!names.is_empty()).then_some(names.into()));
    Ok(())
}

fn reachable(structure: &lopdf::Document) -> Result<impl Iterator<Item = (ObjectId, &Object)>, lopdf::Error> {
    let ids = graph::reachable(structure, structure.trailer.iter().map(|(_, value)| value), |_, object| Ok(object.is_some()))?;
    Ok(ids.into_iter().map(move |id| (id, &structure.objects[&id])))
}

fn remove_orphans(structure: &mut lopdf::Document, previous: Vec<ObjectId>) {
    let reachable = structure.traverse_objects(|_| {}).into_iter().collect::<HashSet<_>>();
    previous.into_iter().filter(|id| !reachable.contains(id)).for_each(|id| { structure.objects.remove(&id); });
}

fn array<'document>(structure: &'document lopdf::Document, dictionary: &'document Dictionary, key: &[u8]) -> Result<&'document [Object], lopdf::Error> {
    Ok(entry(structure, dictionary, key)?.map(Object::as_array).transpose()?.map(Vec::as_slice).unwrap_or_default())
}

fn set_array(structure: &mut lopdf::Document, owner: ObjectId, key: &[u8], entries: Vec<Object>) -> Result<(), lopdf::Error> {
    place(dictionary_mut(structure.get_object_mut(owner)?)?, key, (!entries.is_empty()).then_some(entries.into()));
    Ok(())
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use association::{Association, associate};
pub use revision::{Binding, Replacement, Revision, revise};
