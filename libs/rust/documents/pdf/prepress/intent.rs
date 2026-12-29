use core::{iter, ptr, slice};
use std::collections::{HashMap, HashSet};

use hayro_syntax::object::dict::keys::{DECODE_PARMS, DEST_OUTPUT_PROFILE, FILTER, INFO, LENGTH, OUTPUT_CONDITION, OUTPUT_CONDITION_IDENTIFIER, OUTPUT_INTENTS, REGISTRY_NAME, TYPE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream, decode_text_string, text_string};
use nonempty_collections::NEVec;

use super::{Intent, Sheet};
use crate::conformance::OutputIntent;
use crate::objects::graph::import;
use crate::objects::{entry, listed, page_id, resolved, streams};
use crate::{Document, PdfError, measurement};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Source {
    Declared(*const [Object]),
    Assigned(*const [u8]),
}

#[derive(Default)]
struct Intents {
    cached: HashMap<Source, ObjectId>,
    unique: Vec<(Vec<Dictionary>, ObjectId)>,
}

impl Intents {
    fn sheet(&mut self, output: &mut lopdf::Document, sheet: &Sheet<'_>, index: usize) -> Result<Option<ObjectId>, PdfError> {
        match sheet.intent {
            Intent::Omit => Ok(None),
            Intent::Assign(intent) => self.assigned(output, intent).map(Some),
            Intent::Preserve => {
                let mut placed = sheet.placements.iter().map(|placement| self.declared(output, placement.source.0, placement.source.1));
                let expected = placed.next().transpose()?.flatten();
                placed.try_for_each(|intent| (intent? == expected).ok_or(PdfError::OutputIntentConflict { sheet: index }))?;
                Ok(expected)
            }
        }
    }

    fn declared(&mut self, output: &mut lopdf::Document, document: &Document, index: usize) -> Result<Option<ObjectId>, PdfError> {
        let structure = document.structure()?;
        let page = structure.get_dictionary(page_id(document.page(index)?)?)?;
        let intents = match listed(structure, page, OUTPUT_INTENTS)? {
            Some(items @ [_, ..]) => items,
            None | Some([]) => listed(structure, structure.catalog()?, OUTPUT_INTENTS)?.unwrap_or_default(),
        };
        let source = Source::Declared(ptr::from_ref(intents));
        match (intents, self.cached.get(&source)) {
            ([], _) => Ok(None),
            (_, Some(&id)) => Ok(Some(id)),
            (_, None) => {
                let key = identity(structure, intents)?;
                self.intern(output, source, key, |target| Ok(import(target, structure, intents.iter().cloned(), |_, object| Ok(object.is_some()))?.0)).map(Some)
            }
        }
    }

    fn assigned(&mut self, output: &mut lopdf::Document, intent: &OutputIntent) -> Result<ObjectId, PdfError> {
        let source = Source::Assigned(ptr::from_ref(intent.data.as_ref()));
        self.cached.get(&source).copied().map_or_else(
            || {
                let assigned = Object::Dictionary(intent.dictionary(output)?);
                let key = identity(output, slice::from_ref(&assigned))?;
                self.intern(output, source, key, |_| Ok(vec![assigned]))
            },
            Ok,
        )
    }

    fn intern(
        &mut self,
        output: &mut lopdf::Document,
        source: Source,
        identity: Vec<Dictionary>,
        materialize: impl FnOnce(&mut lopdf::Document) -> Result<Vec<Object>, PdfError>,
    ) -> Result<ObjectId, PdfError> {
        let reference = match self.unique.iter().find(|(other, _)| *other == identity) {
            Some((_, id)) => *id,
            None => {
                let stored = materialize(output)?;
                let reference = output.try_add_object(Object::Array(stored))?;
                self.unique.push((identity, reference));
                reference
            }
        };
        self.cached.insert(source, reference);
        Ok(reference)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRITING]

pub(super) fn write(output: &mut lopdf::Document, sheets: &NEVec<Sheet<'_>>, pages: &[ObjectId]) -> Result<(), PdfError> {
    let mut intents = Intents::default();
    let selected = sheets.iter().enumerate().map(|(index, sheet)| intents.sheet(output, sheet, index)).collect::<Result<Vec<_>, _>>()?;
    match selected.as_slice() {
        [first, rest @ ..] if rest.iter().all(|intent| intent == first) => {
            first.map(|intent| output.catalog_mut().map(|catalog| catalog.set(OUTPUT_INTENTS, intent))).transpose()?;
        }
        selected => {
            (output.version.as_str() < crate::objects::PDF_2_0).then(|| measurement::promote(output, ..)).transpose()?;
            output.version = output.version.as_str().max(crate::objects::PDF_2_0).to_owned();
            iter::zip(pages, selected)
                .filter_map(|(&page, &intent)| Some((page, intent?)))
                .try_for_each(|(page, intent)| output.get_dictionary_mut(page).map(|sheet| sheet.set(OUTPUT_INTENTS, intent)))?;
        }
    }
    Ok(())
}

// --- [EQUIVALENCE]

fn identity(structure: &lopdf::Document, intents: &[Object]) -> Result<Vec<Dictionary>, lopdf::Error> {
    intents.iter().map(|value| condition(structure, resolved(structure, value)?.as_dict()?)).collect()
}

fn condition(structure: &lopdf::Document, dictionary: &Dictionary) -> Result<Dictionary, lopdf::Error> {
    let embedded = entry(structure, dictionary, DEST_OUTPUT_PROFILE)?;
    let describes = |key: &[u8]| ![TYPE, INFO, OUTPUT_CONDITION, DEST_OUTPUT_PROFILE].contains(&key) && (embedded.is_none() || ![OUTPUT_CONDITION_IDENTIFIER, REGISTRY_NAME].contains(&key));
    let mut identity = dictionary
        .iter()
        .filter(|(key, _)| describes(key))
        .map(|(key, value)| {
            let canonical = match key.as_slice() {
                OUTPUT_CONDITION_IDENTIFIER | REGISTRY_NAME => resolved(structure, value).and_then(decode_text_string).map(|text| text_string(&text)),
                _ => normalized(structure, value, &mut HashSet::new()),
            };
            canonical.map(|field| (key.clone(), field))
        })
        .filter_ok(|(_, value)| !value.is_null())
        .collect::<Result<Dictionary, _>>()?;
    embedded
        .map(|profile| {
            let bytes = streams::content(structure, profile.as_stream()?)?;
            identity.set(DEST_OUTPUT_PROFILE, Object::string_literal(bytes.into_owned()));
            Ok::<_, lopdf::Error>(())
        })
        .transpose()?;
    Ok(identity)
}

#[stacksafe::stacksafe]
fn normalized(structure: &lopdf::Document, value: &Object, ancestors: &mut HashSet<ObjectId>) -> Result<Object, lopdf::Error> {
    let (id, target) = structure.dereference(value)?;
    id.map(|id| ancestors.insert(id).ok_or(lopdf::Error::ReferenceCycle(id))).transpose()?;
    let mut fields = |dictionary: &Dictionary, stream: bool| {
        dictionary
            .iter()
            .filter(|(key, _)| !(stream && [LENGTH, FILTER, DECODE_PARMS].contains(&key.as_slice())))
            .map(|(key, field)| normalized(structure, field, ancestors).map(|canonical| (key.clone(), canonical)))
            .collect::<Result<Dictionary, _>>()
    };
    let result = match target {
        Object::Array(items) => items.iter().map(|item| normalized(structure, item, ancestors)).collect::<Result<Vec<_>, _>>().map(Object::Array),
        Object::Dictionary(dictionary) => fields(dictionary, false).map(Object::Dictionary),
        Object::Stream(stream) => fields(&stream.dict, true).and_then(|dict| streams::content(structure, stream).map(|bytes| Object::Stream(Stream::new(dict, bytes.into_owned())))),
        object => Ok(object.clone()),
    };
    id.into_iter().for_each(|id| {
        ancestors.remove(&id);
    });
    result
}
