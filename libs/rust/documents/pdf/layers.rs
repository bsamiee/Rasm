use core::convert;
use core::hash::Hash;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{AS, BASE_STATE, D, EXPORT, EXPORT_STATE, INTENT, NAME, OCGS, OCPROPERTIES, OFF, ON, PRINT, PRINT_STATE, UNCHANGED, USAGE, VIEW, VIEW_STATE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::Visibility;
use strum::VariantArray as _;
use validated::Validated;

use crate::objects::{array, decoded, entry, listed, nested, resolved};
use crate::{Document, PdfError, Subject};

// --- [MODULES] -------------------------------------------------------------------------

mod catalog;
mod membership;
pub(crate) mod selection;
mod session;

// --- [VALUES] --------------------------------------------------------------------------

const ALL_INTENTS: &[u8] = b"All";
const CATEGORY: &[u8] = b"Category";
const CONFIGS: &[u8] = b"Configs";
const EVENT: &[u8] = b"Event";
const RADIO_GROUPS: &[u8] = b"RBGroups";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Group {
    pub name: Arc<str>,
    pub print: Visibility,
    pub view: Visibility,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::VariantArray)]
pub enum Event {
    View,
    Print,
    Export,
}

impl Event {
    const fn keys(self) -> [&'static [u8]; 2] {
        match self {
            Self::View => [VIEW, VIEW_STATE],
            Self::Print => [PRINT, PRINT_STATE],
            Self::Export => [EXPORT, EXPORT_STATE],
        }
    }

    fn visibility(self, structure: &lopdf::Document, id: ObjectId, group: &Dictionary, targets: Option<&HashSet<ObjectId>>) -> Result<Option<Visibility>, lopdf::Error> {
        let [category, state] = self.keys();
        let usage = targets.is_none_or(|targets| targets.contains(&id)).then(|| nested(structure, group, &[USAGE, category])).transpose()?.flatten();
        Ok(match usage.map_or(Ok(None), |usage| decoded(structure, usage, state, Object::as_name))? {
            Some(OFF) => Some(Visibility::Hidden),
            Some(ON) => Some(Visibility::Visible),
            _ => None,
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROUPS]

pub fn groups(document: &Document) -> Result<Vec<(ObjectId, Group)>, PdfError> { document.structure().and_then(entries) }

pub(crate) fn identifiers(structure: &lopdf::Document) -> Result<impl Iterator<Item = Result<ObjectId, lopdf::Error>>, lopdf::Error> {
    let groups = properties(structure)?.map_or(Ok(&[][..]), |properties| array(structure, properties, OCGS))?;
    Ok(groups.iter().map(Object::as_reference))
}

pub(crate) fn entries(structure: &lopdf::Document) -> Result<Vec<(ObjectId, Group)>, PdfError> {
    let absent = Dictionary::new();
    let configuration = properties(structure)?.map(|properties| configuration(structure, properties, 0)).transpose()?.flatten().unwrap_or(&absent);
    let indexed = |key| array(structure, configuration, key)?.iter().map(Object::as_reference).collect::<Result<HashSet<_>, _>>();
    let (on, off, governed) = Validated::from(indexed(ON).map_err(PdfError::from))
        .map3(Validated::from(indexed(OFF).map_err(PdfError::from)), Validated::from(usage_groups(structure, configuration)), |on, off, governed| (on, off, governed))
        .map_err(Subject::Configuration.located())
        .ok()?;
    let base = decoded(structure, configuration, BASE_STATE, Object::as_name)?.unwrap_or(ON);
    let selected = intents(structure, configuration)?;
    identifiers(structure)?
        .map(|id| {
            let id = id.map_err(NEVec::new)?;
            let ocg = structure.get_dictionary(id).map_err(NEVec::new)?;
            let name = ocg.get_deref(NAME, structure).and_then(decode_text_string).map(Arc::from).map_err(NEVec::new)?;
            let group = intents(structure, ocg).map_err(NEVec::new)?;
            let usage = |event: Event| Validated::from(governed.get(&event).map_or(Ok(None), |targets| event.visibility(structure, id, ocg, targets.as_ref())));
            let (view, print) = shares_intent(&selected, &group)
                .then(|| {
                    usage(Event::View)
                        .map2(usage(Event::Print), |view, print| {
                            let view = view.or(initial(&id, base, &on, &off)).unwrap_or(Visibility::Visible);
                            (view, print.unwrap_or(view))
                        })
                        .ok()
                })
                .transpose()?
                .unwrap_or((Visibility::Visible, Visibility::Visible));
            Ok((id, Group { name, print, view }))
        })
        .enumerate()
        .map(|(index, read)| read.map_err(Subject::Group(index).located()))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|errors| PdfError::Refused(errors.into_nonempty_iter().flat_map(convert::identity).collect()))
}

// --- [CONFIGURATION]

fn properties(structure: &lopdf::Document) -> Result<Option<&Dictionary>, lopdf::Error> { nested(structure, structure.catalog()?, &[OCPROPERTIES]) }

fn configuration<'structure>(structure: &'structure lopdf::Document, properties: &'structure Dictionary, index: usize) -> Result<Option<&'structure Dictionary>, lopdf::Error> {
    match index {
        0 => nested(structure, properties, &[D]),
        index => array(structure, properties, CONFIGS)?.get(index - 1).map(|object| resolved(structure, object)?.as_dict()).transpose(),
    }
}

fn initial<T>(id: &T, base: &[u8], on: &HashSet<T>, off: &HashSet<T>) -> Option<Visibility>
where T: Eq + Hash {
    match base {
        _ if off.contains(id) => Some(Visibility::Hidden),
        _ if on.contains(id) => Some(Visibility::Visible),
        OFF => Some(Visibility::Hidden),
        UNCHANGED => None,
        _ => Some(Visibility::Visible),
    }
}

fn shares_intent(selected: &[impl AsRef<[u8]>], group: &[impl AsRef<[u8]>]) -> bool {
    selected.iter().any(|intent| intent.as_ref() == ALL_INTENTS || group.iter().any(|candidate| candidate.as_ref() == ALL_INTENTS || candidate.as_ref() == intent.as_ref()))
}

fn intents<'structure>(structure: &'structure lopdf::Document, owner: &'structure Dictionary) -> Result<Vec<&'structure [u8]>, lopdf::Error> {
    match entry(structure, owner, INTENT)? {
        None => Ok(vec![VIEW]),
        Some(Object::Name(name)) => Ok(vec![name]),
        Some(held) => held.as_array()?.iter().map(|item| resolved(structure, item)?.as_name()).collect(),
    }
}

// --- [USAGE]

fn usage_groups(structure: &lopdf::Document, configuration: &Dictionary) -> Result<HashMap<Event, Option<HashSet<ObjectId>>>, PdfError> {
    let scope = |application: &Dictionary| {
        let event = application.get_deref(EVENT, structure)?.as_name()?;
        let categories = application.get_deref(CATEGORY, structure)?.as_array()?;
        let declared = categories.iter().map(|category| resolved(structure, category)?.as_name()).process_results(|mut categories| categories.any(|category| category == event))?;
        Event::VARIANTS
            .iter()
            .copied()
            .find(|category| category.keys()[0] == event && declared)
            .map(|category| {
                let targets = listed(structure, application, OCGS)?.map(|groups| groups.iter().map(Object::as_reference).collect::<Result<HashSet<_>, _>>()).transpose()?;
                Ok((category, targets))
            })
            .transpose()
    };
    let automatic = entry(structure, configuration, AS)?.is_some() && catalog::configuration_policy(structure, None)?.0;
    let rules = automatic.then(|| applications(structure, configuration)).transpose()?.into_iter().flatten().map(|application| application.and_then(scope));
    rules.filter_map(Result::transpose).process_results(|rules| rules.into_grouping_map().reduce(|prior, _, added| Some(itertools::concat([prior?, added?])))).map_err(PdfError::from)
}

fn applications<'structure>(structure: &'structure lopdf::Document, configuration: &'structure Dictionary) -> Result<impl Iterator<Item = Result<&'structure Dictionary, lopdf::Error>>, lopdf::Error> {
    Ok(array(structure, configuration, AS)?.iter().map(|item| resolved(structure, item).and_then(Object::as_dict)))
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use catalog::{add, set};
pub(crate) use catalog::{bind, register};
pub use session::Session;
