use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys::{
    A, CI, COLLECTION, COLLECTION_FIELD, COLLECTION_ITEM, COLLECTION_SCHEMA, COLLECTION_SORT, COLLECTION_SUBITEM, CREATION_DATE, D, DESC, E, EMBEDDED_FILES, F, MOD_DATE, N, NAMES, O, P, S, SCHEMA,
    SIZE, SORT, SUBTYPE, TYPE, V, VERSION, VIEW,
};
use indexmap::IndexMap;
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, text_string};
use pdf_oxide::viewer::{Collection, CollectionValue};

use super::{directory_root_mut, names};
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

#[derive(Default)]
struct Rows {
    owners: HashMap<Vec<u8>, usize>,
    columns: HashMap<usize, HashMap<Vec<u8>, Vec<u8>>>,
}

impl Rows {
    fn apply(&self, structure: &mut lopdf::Document, names: &mut Dictionary) -> Result<(), lopdf::Error> {
        let entries = names.get_mut(EMBEDDED_FILES)?.as_dict_mut()?.get_mut(NAMES)?.as_array_mut()?;
        let pairs = entries.as_chunks_mut::<2>().0.iter_mut().map(|[key, file]| {
            let columns = self.owners.get(key.as_str()?).and_then(|owner| self.columns.get(owner));
            Ok::<_, lopdf::Error>(columns.map(|columns| (file, columns)))
        });
        pairs.filter_map(Result::transpose).try_for_each(|target| {
            let (file, columns) = target?;
            let revised = collection_item(structure, file, |_, item| Ok(item.into_iter().map(|(field, value)| (columns.get(&field).cloned().unwrap_or(field), value)).collect()))?;
            revised.into_iter().for_each(|updated| *file = updated);
            Ok(())
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn write<'data, Cells>(
    document: &Document,
    settings: &Collection,
    columns: impl IntoIterator<Item = Column<'data>>,
    items: impl IntoIterator<Item = (&'data str, Cells)>,
) -> Result<Document, PdfError>
where
    Cells: IntoIterator<Item = (&'data str, CollectionValue, Option<&'data str>)>,
{
    let aliases = names::index(document.structure()?)?;
    let initial = settings.initial_document.as_deref().map(|alias| aliases.member(alias, None).map(|leaf| leaf.key.clone())).transpose()?;
    document
        .rewrite(|structure| {
            let mut collection = nested(structure, structure.catalog()?, &[COLLECTION])?.cloned().unwrap_or_default();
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
        })
        .map(|(document, ())| document)
}

// --- [SCHEMA]

fn columns_at<'data>(structure: &lopdf::Document, old: Option<&Dictionary>, settings: &Collection, columns: impl IntoIterator<Item = Column<'data>>) -> Result<Dictionary, lopdf::Error> {
    let mut schema = old.cloned().unwrap_or_default();
    settings.schema.iter().try_for_each(|field| field_at(structure, &mut schema, &field.key, &field.name, field.subtype.as_bytes(), field.order, [field.visible, field.editable]))?;
    let highest = schema
        .iter()
        .filter(|(key, _)| key.as_slice() != TYPE)
        .map(|(_, field)| {
            let field = resolved(structure, field)?.as_dict()?;
            entry(structure, field, O)?.map(Object::as_i64).transpose()
        })
        .filter_map(Result::transpose)
        .process_results(|orders| orders.max())?
        .unwrap_or(-1);
    let mut remaining = (highest..=i64::MAX).skip(1);
    columns.into_iter().try_for_each(|column| {
        let order = match nested(structure, &schema, &[column.key.as_bytes()])? {
            Some(field) => entry(structure, field, O)?.map(Object::as_i64).transpose()?,
            None => Some(remaining.next().ok_or_else(|| lopdf::Error::NumericCast("collection field order".to_owned()))?),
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
            let (keys, directions): (Vec<_>, Vec<_>) = fields
                .iter()
                .map(|(key, ordered)| {
                    schema.get_deref(key.as_bytes(), structure)?.as_dict()?;
                    Ok::<_, lopdf::Error>((Object::Name(key.as_bytes().to_vec()), Object::Boolean(*ordered)))
                })
                .process_results(|entries| entries.unzip())?;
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
    structure: &mut lopdf::Document,
    specification: &Object,
    edit: impl FnOnce(&lopdf::Document, Dictionary) -> Result<Dictionary, lopdf::Error>,
) -> Result<Option<Object>, lopdf::Error> {
    let (id, object) = structure.dereference(specification)?;
    let source = object.as_dict()?;
    let prior = nested(structure, source, &[CI])?;
    let mut fields = edit(structure, prior.cloned().unwrap_or_default())?;
    let updated = (!fields.is_empty() && prior != Some(&fields)).then(|| {
        fields.set(TYPE, Object::Name(COLLECTION_ITEM.to_vec()));
        fields
    });
    match (id, updated) {
        (_, None) => Ok(None),
        (Some(owner), Some(item)) => {
            structure.get_dictionary_mut(owner)?.set(CI, item);
            Ok(None)
        }
        (None, Some(item)) => {
            let mut revised = source.clone();
            revised.set(CI, item);
            Ok(Some(revised.into()))
        }
    }
}

fn assign<'data>(structure: &mut lopdf::Document, schema: &Dictionary, slot: Slot, values: impl IntoIterator<Item = (&'data str, CollectionValue, Option<&'data str>)>) -> Result<(), lopdf::Error> {
    let file = slot.read(structure, Kind::Names, |source| nested(source, source.catalog()?, &[NAMES, EMBEDDED_FILES])?.ok_or_else(|| lopdf::Error::DictKey("EmbeddedFiles".to_owned())))?.clone();
    let updated = collection_item(structure, &file, |structure, mut item| {
        values.into_iter().try_for_each(|(key, value, prefix)| {
            let prior = match entry(structure, &item, key)? {
                Some(Object::Dictionary(fields)) => Some(fields),
                _ => None,
            };
            let value = cell(structure, schema, key, value, prefix, prior)?;
            item.set(key, value);
            Ok::<_, lopdf::Error>(())
        })?;
        Ok(item)
    })?;
    updated
        .map(|updated| {
            slot.edit(structure, Kind::Names, directory_root_mut, |entry| {
                *entry = updated;
                Ok(())
            })
        })
        .transpose()
        .map(|_| ())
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
    structure: &mut lopdf::Document,
    names: &mut Dictionary,
    sources: impl Iterator<Item = (&'source Dictionary, &'source BTreeMap<Vec<u8>, Vec<u8>>)>,
) -> Result<Option<Object>, lopdf::Error> {
    let collections = sources
        .map(|(catalog, aliases)| nested(structure, catalog, &[COLLECTION]).map(|collection| collection.map(|settings| (catalog, settings, aliases))))
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    match &collections {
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
            let rows = combine(structure, &mut collection, &collections)?;
            (!rows.columns.is_empty() && !rows.owners.is_empty()).then(|| rows.apply(structure, names)).transpose()?;
            Ok(Some(collection.into()))
        }
    }
}

fn combine(structure: &lopdf::Document, collection: &mut Dictionary, sources: &[(&Dictionary, &Dictionary, &BTreeMap<Vec<u8>, Vec<u8>>)]) -> Result<Rows, lopdf::Error> {
    let mut rows = Rows::default();
    let mut occupied = HashSet::new();
    let mut fields = IndexMap::<_, Vec<(&Object, &Object, Vec<usize>)>>::new();
    let mut specifications = HashSet::new();
    let mut initial = None;
    sources.iter().enumerate().try_for_each(|(index, &(catalog, settings, aliases))| {
        let opening = entry(structure, settings, D)?.map(Object::as_str).transpose()?;
        let root = nested(structure, catalog, &[NAMES])?.and_then(|tree| tree.as_hashmap().get(EMBEDDED_FILES));
        trees::leaves(structure, root, Kind::Names).try_for_each(|leaf| {
            let Leaf { key, value, .. } = leaf?;
            let key = key.as_str()?;
            let assigned = aliases.get(key).map_or(key, Vec::as_slice);
            (opening == Some(key)).then(|| {
                initial.get_or_insert(assigned);
            });
            let (id, file) = structure.dereference(value)?;
            let unique = id.is_none_or(|id| specifications.insert(id));
            let item = nested(structure, file.as_dict()?, &[CI])?;
            item.filter(|_| unique).into_iter().for_each(|item| {
                occupied.extend(item.as_hashmap().keys().cloned());
                rows.owners.insert(assigned.to_vec(), index);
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
    place(collection, D, initial.map(Object::string_literal));
    occupied.retain(|key| !fields.contains_key(key));
    let offered = fields.into_iter().flat_map(|(key, variants)| variants.into_iter().map(move |(_, field, owners)| (key.clone(), (key, field, owners))));
    let mut schema = Dictionary::new();
    trees::aliases(occupied, offered, |key, ordinal| [key.as_slice(), format!(" {ordinal}").as_bytes()].concat()).try_for_each(|entry| {
        let (assigned, (key, field, owners)) = entry?;
        (key != &assigned).then(|| {
            owners.into_iter().for_each(|index| {
                rows.columns.entry(index).or_default().insert(key.clone(), assigned.clone());
            })
        });
        schema.set(assigned, field.clone());
        Ok::<_, lopdf::Error>(())
    })?;
    (!schema.is_empty()).then(|| {
        schema.set(TYPE, Object::Name(COLLECTION_SCHEMA.to_vec()));
        collection.set(SCHEMA, schema);
    });
    Ok(rows)
}
