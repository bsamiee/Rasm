use std::collections::HashMap;

use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys::{
    A, CI, COLLECTION, COLLECTION_FIELD, COLLECTION_ITEM, COLLECTION_SCHEMA, COLLECTION_SORT, COLLECTION_SUBITEM, CREATION_DATE, D, DESC, E, F, MOD_DATE, N, O, P, S,
    SCHEMA, SIZE, SORT, SUBTYPE, TYPE, V, VERSION, VIEW,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, StringFormat, decode_text_string, text_string};
use pdf_oxide::viewer::{Collection, CollectionValue};

use super::{directory, directory_root_mut};
use crate::objects::trees::{Kind, Leaf};
use crate::objects::{entry, nested, place};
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
    document.rewrite(|structure| {
        let aliases = directory(structure)?.map(|leaf| {
            let Leaf { key, slot, .. } = leaf?;
            Ok::<_, lopdf::Error>((decode_text_string(key)?, (key.as_str()?.to_vec(), slot)))
        }).process_results(|entries| entries.into_group_map())?;
        let initial = settings.initial_document.as_ref().map(|alias| member(&aliases, alias).map(|(key, _)| Object::String(key.clone(), StringFormat::Hexadecimal))).transpose()?;
        let catalog = structure.catalog()?;
        let mut collection = nested(structure, catalog, &[COLLECTION])?.cloned().unwrap_or_default();
        let declared = nested(structure, &collection, &[SCHEMA])?;
        let schema = columns_at(structure, declared, settings, columns)?;
        let sorting = nested(structure, &collection, &[SORT])?;
        let sort = sort_by(structure, &schema, sorting, &settings.sort)?;
        collection.set(TYPE, Object::Name(COLLECTION.to_vec()));
        place(&mut collection, D, initial);
        place(&mut collection, VIEW, (!settings.view.is_empty()).then(|| Object::Name(settings.view.as_bytes().to_vec())));
        place(&mut collection, SCHEMA, (!schema.is_empty()).then(|| schema.clone().into()));
        place(&mut collection, SORT, sort.map(Object::Dictionary));
        let catalog = structure.catalog_mut()?;
        catalog.set(COLLECTION, collection);
        (document.as_ref().version() < PdfVersion::Pdf17).then(|| catalog.set(VERSION, "1.7"));
        items.into_iter().try_for_each(|(alias, values)| {
            let (_, slot) = member(&aliases, alias)?;
            let entry = slot.read(structure, Kind::Names, super::directory_root)?.clone();
            collection_item(structure, &schema, &entry, values)?.map(|updated| slot.edit(structure, Kind::Names, directory_root_mut, |entry| Ok(*entry = updated))).transpose()?;
            Ok::<_, lopdf::Error>(())
        })?;
        Ok(())
    }).map(|(document, ())| document)
}

fn member<'aliases, T>(aliases: &'aliases HashMap<String, Vec<T>>, alias: &str) -> Result<&'aliases T, lopdf::Error> {
    match aliases.get(alias).map(Vec::as_slice) {
        Some([entry]) => Ok(entry),
        _ => Err(lopdf::Error::DictKey(format!("unique collection entry {alias}"))),
    }
}

// --- [SCHEMA]

fn columns_at<'data>(
    structure: &lopdf::Document, old: Option<&Dictionary>, settings: &Collection, columns: impl IntoIterator<Item = Column<'data>>,
) -> Result<Dictionary, lopdf::Error> {
    let mut schema = old.cloned().unwrap_or_default();
    settings.schema.iter().try_for_each(|field| {
        field_at(structure, &mut schema, &field.key, &field.name, field.subtype.as_bytes(), field.order, [field.visible, field.editable])
    })?;
    let orders = schema.iter().filter(|(key, _)| key.as_slice() != TYPE).map(|(key, field)| {
        let field = crate::objects::resolved(structure, field)?.as_dict()?;
        let order = entry(structure, field, O)?.map(Object::as_i64).transpose()?;
        Ok::<_, lopdf::Error>((key.clone(), order))
    }).collect::<Result<HashMap<_, _>, _>>()?;
    let mut top = orders.values().copied().flatten().max().unwrap_or(-1);
    let mut orders = orders;
    columns.into_iter().try_for_each(|column| {
        let order = match orders.get(column.key.as_bytes()) {
            Some(&order) => order,
            None => {
                top = top.checked_add(1).ok_or_else(|| lopdf::Error::NumericCast("collection field order".to_owned()))?;
                orders.insert(column.key.as_bytes().to_vec(), Some(top));
                Some(top)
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

fn collection_item<'data>(
    structure: &mut lopdf::Document, schema: &Dictionary, specification: &Object, values: impl IntoIterator<Item = (&'data str, CollectionValue, Option<&'data str>)>,
) -> Result<Option<Object>, lopdf::Error> {
    let (id, object) = structure.dereference(specification)?;
    let source = object.as_dict()?;
    let mut item = nested(structure, source, &[CI])?.cloned().unwrap_or_default();
    let updated = values.into_iter().map(|(key, value, prefix)| {
        let prior = entry(structure, &item, key)?;
        cell(structure, schema, key, value, prefix, prior.and_then(|object| object.as_dict().ok())).map(|cell| (key, cell))
    }).collect::<Result<Vec<_>, _>>()?;
    match updated.as_slice() {
        [] => Ok(None),
        _ => {
            item.set(TYPE, Object::Name(COLLECTION_ITEM.to_vec()));
            updated.into_iter().for_each(|(key, value)| item.set(key, value));
            let mut revised = source.clone();
            revised.set(CI, item);
            match id {
                Some(id) => {
                    structure.set_object(id, revised);
                    Ok(None)
                }
                None => Ok(Some(revised.into())),
            }
        }
    }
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
