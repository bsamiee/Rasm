use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys::{
    A, CI, COLLECTION, COLLECTION_FIELD, COLLECTION_ITEM, COLLECTION_SCHEMA, COLLECTION_SORT, COLLECTION_SUBITEM, CREATION_DATE, D, DESC, E, EMBEDDED_FILES, F, MOD_DATE, N, NAMES, O, P, S,
    SCHEMA, SIZE, SORT, SUBTYPE, TYPE, V, VERSION, VIEW,
};
use indexmap::IndexMap;
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, text_string};
use pdf_oxide::viewer::{Collection, CollectionValue};

use super::{directory_root, directory_root_mut, names};
use crate::objects::trees::{self, Kind, Leaf, Slot};
use crate::objects::{entry, nested, place, resolved};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Field {
    Text,
    Date,
    Number,
    Filename,
    Description,
    Modified,
    Created,
    Size,
}

impl Field {
    const fn key(self) -> &'static [u8] {
        match self {
            Self::Text => S,
            Self::Date => D,
            Self::Number => N,
            Self::Filename => F,
            Self::Description => DESC,
            Self::Modified => MOD_DATE,
            Self::Created => CREATION_DATE,
            Self::Size => SIZE,
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Column<'data> {
    pub key: &'data str,
    pub label: &'data str,
    pub field: Field,
    pub visible: bool = true,
    pub editable: bool = false,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn write<'data, Cells>(
    document: &Document,
    settings: &Collection,
    columns: impl IntoIterator<Item = Column<'data>>,
    items: impl IntoIterator<Item = (&'data str, Cells)>,
) -> Result<Document, PdfError>
where Cells: IntoIterator<Item = (&'data str, CollectionValue, Option<&'data str>)> {
    let aliases = names::index(document.structure()?)?;
    let initial = settings.initial_document.as_deref().map(|alias| aliases.member(alias, None).map(|leaf| leaf.key.clone())).transpose()?;
    document.rewrite(|structure| {
        let catalog = structure.catalog()?;
        let mut collection = nested(structure, catalog, &[COLLECTION])?.cloned().unwrap_or_default();
        let declared = nested(structure, &collection, &[SCHEMA])?;
        let schema = columns_at(structure, declared, settings, columns)?;
        let sorting = nested(structure, &collection, &[SORT])?;
        let sort = sort_by(structure, &schema, sorting, &settings.sort)?;
        collection.set(TYPE, Object::Name(COLLECTION.to_vec()));
        place(&mut collection, D, initial);
        place(&mut collection, VIEW, (!settings.view.is_empty()).then(|| Object::Name(settings.view.as_bytes().to_vec())));
        place(&mut collection, SORT, sort.map(Object::Dictionary));
        items.into_iter().try_for_each(|(alias, values)| assign(structure, &schema, aliases.member(alias, None)?.slot, values))?;
        place(&mut collection, SCHEMA, (!schema.is_empty()).then_some(schema.into()));
        let catalog = structure.catalog_mut()?;
        catalog.set(COLLECTION, collection);
        (document.as_ref().version() < PdfVersion::Pdf17).then(|| catalog.set(VERSION, "1.7"));
        Ok(())
    }).map(|(document, ())| document)
}

// --- [SCHEMA]

fn columns_at<'data>(
    structure: &lopdf::Document, old: Option<&Dictionary>, settings: &Collection, columns: impl IntoIterator<Item = Column<'data>>,
) -> Result<Dictionary, lopdf::Error> {
    let mut schema = old.cloned().unwrap_or_default();
    settings.schema.iter().try_for_each(|field| {
        field_at(structure, &mut schema, &field.key, &field.name, field.subtype.as_bytes(), field.order, [field.visible, field.editable])
    })?;
    let mut orders = schema.iter().filter(|(key, _)| key.as_slice() != TYPE).map(|(key, field)| {
        let field = resolved(structure, field)?.as_dict()?;
        let order = entry(structure, field, O)?.map(Object::as_i64).transpose()?;
        Ok::<_, lopdf::Error>((key.clone(), order))
    }).collect::<Result<HashMap<_, _>, _>>()?;
    let mut remaining = (orders.values().copied().flatten().max().unwrap_or(-1)..=i64::MAX).skip(1);
    columns.into_iter().try_for_each(|column| {
        let order = match orders.get(column.key.as_bytes()) {
            Some(&order) => order,
            None => {
                let order = remaining.next().ok_or_else(|| lopdf::Error::NumericCast("collection field order".to_owned()))?;
                orders.insert(column.key.as_bytes().to_vec(), Some(order));
                Some(order)
            }
        };
        field_at(structure, &mut schema, column.key, column.label, column.field.key(), order, [column.visible, column.editable])
    })?;
    (!schema.is_empty()).then(|| schema.set(TYPE, Object::Name(COLLECTION_SCHEMA.to_vec())));
    Ok(schema)
}

fn field_at(structure: &lopdf::Document, schema: &mut Dictionary, key: &str, label: &str, subtype: &[u8], order: Option<i64>, [visible, editable]: [bool; 2]) -> Result<(), lopdf::Error> {
    (key.as_bytes() != TYPE).ok_or_else(|| lopdf::Error::DictKey(key.to_owned()))?;
    let mut field = nested(structure, schema, &[key.as_bytes()])?.cloned().unwrap_or_default();
    field.set(TYPE, Object::Name(COLLECTION_FIELD.to_vec()));
    field.set(N, text_string(label));
    field.set(SUBTYPE, Object::Name(subtype.to_vec()));
    place(&mut field, O, order.map(Object::Integer));
    place(&mut field, V, (!visible).then_some(Object::Boolean(false)));
    place(&mut field, E, editable.then_some(Object::Boolean(true)));
    schema.set(key, field);
    Ok(())
}

fn sort_by(structure: &lopdf::Document, schema: &Dictionary, previous: Option<&Dictionary>, fields: &[(String, bool)]) -> Result<Option<Dictionary>, lopdf::Error> {
    match fields {
        [] => Ok(None),
        _ => {
            let (keys, directions): (Vec<_>, Vec<_>) = fields.iter().map(|(key, ordered)| {
                schema.get_deref(key.as_bytes(), structure)?.as_dict()?;
                Ok::<_, lopdf::Error>((Object::Name(key.as_bytes().to_vec()), Object::Boolean(*ordered)))
            }).process_results(|entries| entries.unzip())?;
            let mut sort = previous.cloned().unwrap_or_default();
            sort.set(TYPE, Object::Name(COLLECTION_SORT.to_vec()));
            sort.set(S, keys);
            sort.set(A, directions);
            Ok(Some(sort))
        }
    }
}

// --- [ITEMS]

fn collection_item(
    structure: &mut lopdf::Document, specification: &Object, edit: impl FnOnce(&lopdf::Document, Dictionary) -> Result<Dictionary, lopdf::Error>,
) -> Result<Option<Object>, lopdf::Error> {
    let (id, object) = structure.dereference(specification)?;
    let source = object.as_dict()?;
    let prior = nested(structure, source, &[CI])?;
    let mut item = edit(structure, prior.cloned().unwrap_or_default())?;
    match item.is_empty() || prior == Some(&item) {
        true => Ok(None),
        false => {
            item.set(TYPE, Object::Name(COLLECTION_ITEM.to_vec()));
            match id {
                Some(id) => {
                    structure.get_dictionary_mut(id)?.set(CI, item);
                    Ok(None)
                }
                None => {
                    let mut revised = source.clone();
                    revised.set(CI, item);
                    Ok(Some(revised.into()))
                }
            }
        }
    }
}

fn assign<'data>(
    structure: &mut lopdf::Document, schema: &Dictionary, slot: Slot, values: impl IntoIterator<Item = (&'data str, CollectionValue, Option<&'data str>)>,
) -> Result<(), lopdf::Error> {
    let file = slot.read(structure, Kind::Names, directory_root)?.clone();
    let updated = collection_item(structure, &file, |structure, mut item| {
        values.into_iter().try_for_each(|(key, value, prefix)| {
            let prior = entry(structure, &item, key)?.and_then(|object| object.as_dict().ok());
            let value = cell(structure, schema, key, value, prefix, prior)?;
            Ok::<_, lopdf::Error>(item.set(key, value))
        })?;
        Ok(item)
    })?;
    updated.map(|updated| slot.edit(structure, Kind::Names, directory_root_mut, |entry| Ok(*entry = updated))).transpose().map(|_| ())
}

fn cell(structure: &lopdf::Document, schema: &Dictionary, key: &str, value: CollectionValue, prefix: Option<&str>, prior: Option<&Dictionary>) -> Result<Object, lopdf::Error> {
    let definition = nested(structure, schema, &[key.as_bytes()])?.ok_or_else(|| lopdf::Error::DictKey(key.to_owned()))?;
    let kind = entry(structure, definition, SUBTYPE)?.map(Object::as_name).transpose()?.unwrap_or_default();
    let value = match (kind, value) {
        (S, CollectionValue::Text(value)) => Ok(text_string(&value)),
        (D, CollectionValue::Date(value)) => Ok(Object::string_literal(value)),
        (N, CollectionValue::Number(value)) if value.is_finite() => Ok(Object::Real(value)),
        _ => Err(lopdf::Error::Syntax(format!("invalid collection value for {key}"))),
    }?;
    Ok(match (prefix, prior) {
        (None, None) => value,
        (prefix, prior) => {
            let mut subitem = prior.cloned().unwrap_or_default();
            subitem.set(TYPE, Object::Name(COLLECTION_SUBITEM.to_vec()));
            subitem.set(D, value);
            place(&mut subitem, P, prefix.map(text_string));
            subitem.into()
        }
    })
}

// --- [ASSEMBLY]

pub(crate) fn merge<'source>(
    structure: &mut lopdf::Document, names: &mut Dictionary,
    sources: impl Iterator<Item = (&'source Dictionary, &'source BTreeMap<Vec<u8>, Vec<u8>>)>,
) -> Result<Option<Object>, lopdf::Error> {
    let collections = sources.map(|(catalog, aliases)| {
        nested(structure, catalog, &[COLLECTION]).map(|collection| collection.map(|settings| (catalog, settings, aliases)))
    }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
    match collections.as_slice() {
        [] => Ok(None),
        [(catalog, settings, aliases)] => {
            let initial = entry(structure, settings, D)?.map(Object::as_str).transpose()?;
            match initial.and_then(|key| aliases.get(key)) {
                None => catalog.get(COLLECTION).cloned().map(Some),
                Some(assigned) => {
                    let mut collection = (*settings).clone();
                    collection.set(D, Object::string_literal(assigned.clone()));
                    Ok(Some(collection.into()))
                }
            }
        }
        [(_, first, _), ..] => {
            let mut collection = (*first).clone();
            let (files, changes) = combine(structure, &mut collection, &collections)?;
            (!changes.is_empty() && !files.is_empty()).then(|| rename(structure, names, &files, &changes)).transpose()?;
            Ok(Some(collection.into()))
        }
    }
}

fn combine(
    structure: &lopdf::Document, collection: &mut Dictionary, sources: &[(&Dictionary, &Dictionary, &BTreeMap<Vec<u8>, Vec<u8>>)],
) -> Result<(HashMap<Vec<u8>, usize>, HashMap<usize, HashMap<Vec<u8>, Vec<u8>>>), lopdf::Error> {
    let mut files = HashMap::new();
    let mut occupied = HashSet::new();
    let mut fields = IndexMap::<_, Vec<(&Object, &Object, Vec<usize>)>>::new();
    let mut specifications = HashSet::new();
    let mut openings = Vec::new();
    sources.iter().enumerate().try_for_each(|(index, &(catalog, settings, aliases))| {
        let opening = entry(structure, settings, D)?.map(Object::as_str).transpose()?;
        let root = nested(structure, catalog, &[NAMES])?.and_then(|tree| tree.as_hashmap().get(EMBEDDED_FILES));
        trees::leaves(structure, root, Kind::Names).try_for_each(|leaf| {
            let Leaf { key, value, .. } = leaf?;
            let key = key.as_str()?;
            let assigned = aliases.get(key).map_or(key, Vec::as_slice);
            openings.extend((opening == Some(key)).then_some(assigned));
            let (id, file) = structure.dereference(value)?;
            let unique = id.is_none_or(|id| specifications.insert(id));
            let item = nested(structure, file.as_dict()?, &[CI])?;
            item.filter(|_| unique).into_iter().for_each(|item| {
                occupied.extend(item.as_hashmap().keys().cloned());
                files.insert(assigned.to_vec(), index);
            });
            Ok::<_, lopdf::Error>(())
        })?;
        nested(structure, settings, &[SCHEMA])?.into_iter().flat_map(Dictionary::iter).filter(|(key, _)| key.as_slice() != TYPE).try_for_each(|(key, field)| {
            let definition = resolved(structure, field)?;
            let variants = fields.entry(key).or_default();
            match variants.iter_mut().find(|(prior, ..)| *prior == definition) {
                Some((_, _, owners)) => owners.push(index),
                None => variants.push((definition, field, vec![index])),
            }
            Ok::<_, lopdf::Error>(())
        })
    })?;
    place(collection, D, openings.into_iter().next().map(Object::string_literal));
    occupied.retain(|key| !fields.contains_key(key));
    let offered = fields.into_iter().flat_map(|(key, variants)| variants.into_iter().map(move |(_, field, owners)| (key.clone(), (key, field, owners))));
    let mut schema = Dictionary::new();
    let mut changes = HashMap::<_, HashMap<_, _>>::new();
    trees::aliases(occupied, offered, |key, ordinal| [key.as_slice(), format!(" {ordinal}").as_bytes()].concat()).try_for_each(|entry| {
        let (assigned, (key, field, owners)) = entry?;
        (key != &assigned).then(|| owners.into_iter().for_each(|index| {
            changes.entry(index).or_default().insert(key.clone(), assigned.clone());
        }));
        schema.set(assigned, field.clone());
        Ok::<_, lopdf::Error>(())
    })?;
    (!schema.is_empty()).then(|| {
        schema.set(TYPE, Object::Name(COLLECTION_SCHEMA.to_vec()));
        collection.set(SCHEMA, schema);
    });
    Ok((files, changes))
}

fn rename(
    structure: &mut lopdf::Document, names: &mut Dictionary, files: &HashMap<Vec<u8>, usize>, changes: &HashMap<usize, HashMap<Vec<u8>, Vec<u8>>>,
) -> Result<(), lopdf::Error> {
    let entries = names.get_mut(EMBEDDED_FILES)?.as_dict_mut()?.get_mut(NAMES)?.as_array_mut()?;
    let mut update = |file: &Object, columns: &HashMap<Vec<u8>, Vec<u8>>| collection_item(structure, file, |_, item| {
        Ok(item.into_iter().map(|(key, value)| (columns.get(&key).cloned().unwrap_or(key), value)).collect())
    });
    entries.as_chunks_mut::<2>().0.iter_mut().try_for_each(|[key, file]| {
        let renamed = files.get(key.as_str()?).and_then(|index| changes.get(index));
        let revised = renamed.map(|columns| update(file, columns)).transpose()?.flatten();
        revised.into_iter().for_each(|updated| *file = updated);
        Ok(())
    })
}
