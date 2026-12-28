use core::convert;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{
    AS, BASE_STATE, D, EXPORT, EXPORT_STATE, INTENT, NAME, OCGS, OCPROPERTIES, OFF, ON, PRINT, PRINT_STATE, ROOT, USAGE, VIEW, VIEW_STATE,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::Visibility;
use validated::Validated;

use crate::objects::{entry, graph, nested, place, resolved};
use crate::{Document, PdfError, Subject};

// --- [MODULES] -------------------------------------------------------------------------

mod catalog;
mod membership;
pub(crate) mod selection;
mod session;

// --- [VALUES] --------------------------------------------------------------------------

const CATEGORY: &[u8] = b"Category";
const CONFIGS: &[u8] = b"Configs";
const EVENT: &[u8] = b"Event";
const RADIO_GROUPS: &[u8] = b"RBGroups";
const ALL_INTENTS: &[u8] = b"All";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Group {
    pub name: Arc<str>,
    pub print: Visibility,
    pub view: Visibility,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONFIGURATION]

fn visibility(hidden: bool) -> Visibility {
    match hidden {
        true => Visibility::Hidden,
        false => Visibility::Visible,
    }
}

fn shares_intent(mut selected: impl Iterator<Item = impl AsRef<[u8]>>, group: impl Iterator<Item = impl AsRef<[u8]>> + Clone) -> bool {
    selected.any(|intent| intent.as_ref() == ALL_INTENTS || group.clone().any(|candidate| candidate.as_ref() == ALL_INTENTS || candidate.as_ref() == intent.as_ref()))
}

fn intents<'structure>(structure: &'structure lopdf::Document, owner: &'structure Dictionary) -> Result<Vec<&'structure [u8]>, lopdf::Error> {
    match entry(structure, owner, INTENT)? {
        None => Ok(vec![VIEW]),
        Some(Object::Name(name)) => Ok(vec![name]),
        Some(held) => held.as_array()?.iter().map(|item| resolved(structure, item)?.as_name()).collect(),
    }
}

fn properties(structure: &lopdf::Document) -> Result<Option<&Dictionary>, lopdf::Error> {
    nested(structure, structure.catalog()?, &[OCPROPERTIES])
}

fn configuration<'structure>(structure: &'structure lopdf::Document, properties: &'structure Dictionary, index: usize) -> Result<Option<&'structure Dictionary>, lopdf::Error> {
    match index {
        0 => nested(structure, properties, &[D]),
        index => listed(structure, properties, CONFIGS)?.and_then(|entries| entries.get(index - 1)).map(|object| resolved(structure, object)?.as_dict()).transpose(),
    }
}

fn projected(document: &Document, index: usize, visibility: impl Fn(ObjectId) -> Option<Visibility>) -> Result<Document, PdfError> {
    let prior = document.structure()?;
    match properties(prior)? {
        None => Ok(document.clone()),
        Some(properties) => {
            let root = prior.trailer.get(ROOT)?.as_reference()?;
            let mut catalog = prior.get_dictionary(root)?.clone();
            let mut properties = properties.clone();
            let selected = configuration(prior, &properties, index)?;
            let mut active = configuration(prior, &properties, 0)?.cloned().unwrap_or_default();
            place(&mut active, INTENT, selected.and_then(|configuration| configuration.get(INTENT).ok()).cloned());
            catalog::states(prior, &mut active, |id| visibility(id) == Some(Visibility::Hidden))?;
            active.remove(AS);
            document.revise(|_, delta| {
                let groups = identifiers(prior)?.collect::<Result<Vec<_>, _>>()?;
                let anchor = groups.iter().copied().find(|&id| visibility(id).is_some());
                let mut membership = membership::Membership::new(prior, visibility, anchor.or_else(|| groups.first().copied()));
                prior.objects.iter().filter(|(id, _)| **id != root).try_for_each(|(&id, object)| {
                    graph::changed(object, &mut |fields| membership.resolve(fields))?.into_iter().for_each(|object| delta.set_object(id, object));
                    Ok::<_, PdfError>(())
                })?;
                (anchor.is_none() && !delta.objects.is_empty()).then(|| active.set(INTENT, Object::Name(ALL_INTENTS.to_vec())));
                properties.set(D, active);
                catalog.set(OCPROPERTIES, properties);
                delta.set_object(root, catalog);
                Ok(())
            }).map(|(document, ())| document)
        }
    }
}

// --- [READING]

pub fn groups(document: &Document) -> Result<Vec<(ObjectId, Group)>, PdfError> { document.structure().and_then(entries) }

pub(crate) fn identifiers(structure: &lopdf::Document) -> Result<impl Iterator<Item = Result<ObjectId, lopdf::Error>>, lopdf::Error> {
    let groups = properties(structure)?.map(|properties| listed(structure, properties, OCGS)).transpose()?.flatten();
    Ok(groups.into_iter().flatten().map(Object::as_reference))
}

pub(crate) fn entries(structure: &lopdf::Document) -> Result<Vec<(ObjectId, Group)>, PdfError> {
    let absent = Dictionary::new();
    let configuration = properties(structure)?.map(|properties| configuration(structure, properties, 0)).transpose()?.flatten().unwrap_or(&absent);
    let indexed = |key| listed(structure, configuration, key)?.into_iter().flatten().map(Object::as_reference).collect::<Result<HashSet<_>, _>>();
    let (on, off, governed) = Validated::from(indexed(ON).map_err(PdfError::from))
        .map3(Validated::from(indexed(OFF).map_err(PdfError::from)), Validated::from(usage_groups(structure, configuration)), |on, off, governed| (on, off, governed))
        .map_err(Subject::Configuration.located())
        .ok()?;
    let default_off = entry(structure, configuration, BASE_STATE)?.map(Object::as_name).transpose()? == Some(OFF);
    let selected = intents(structure, configuration)?;
    identifiers(structure)?
        .map(|id| {
            let id = id.map_err(NEVec::new)?;
            let ocg = structure.get_dictionary(id).map_err(NEVec::new)?;
            let name = ocg.get_deref(NAME, structure).and_then(decode_text_string).map(Arc::from).map_err(NEVec::new)?;
            let group = intents(structure, ocg).map_err(NEVec::new)?;
            let states = match shares_intent(selected.iter().copied(), group.iter().copied()) {
                false => Ok((Visibility::Visible, Visibility::Visible)),
                true => Validated::from(usage_visibility(structure, id, ocg, &governed, Event::View))
                    .map2(Validated::from(usage_visibility(structure, id, ocg, &governed, Event::Print)), |view, print| {
                        let view = view.unwrap_or_else(|| visibility(off.contains(&id) || (default_off && !on.contains(&id))));
                        (view, print.unwrap_or(view))
                    }).ok(),
            }?;
            Ok((id, Group { name, view: states.0, print: states.1 }))
        })
        .enumerate()
        .map(|(index, read)| read.map_err(Subject::Group(index).located()))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|errors| PdfError::Refused(errors.into_nonempty_iter().flat_map(convert::identity).collect()))
}

fn listed<'structure>(structure: &'structure lopdf::Document, parent: &'structure Dictionary, key: &[u8]) -> Result<Option<&'structure [Object]>, lopdf::Error> {
    entry(structure, parent, key)?.map(|object| object.as_array().map(Vec::as_slice)).transpose()
}

fn usage_groups(structure: &lopdf::Document, configuration: &Dictionary) -> Result<HashMap<Event, Option<HashSet<ObjectId>>>, PdfError> {
    let scope = |application: &Dictionary| {
        let event = application.get_deref(EVENT, structure)?.as_name()?;
        let categories = application.get_deref(CATEGORY, structure)?.as_array()?;
        let declared = categories.iter().map(|category| resolved(structure, category)?.as_name()).process_results(|mut categories| categories.any(|category| category == event))?;
        [Event::View, Event::Print, Event::Export].into_iter().find(|category| category.keys()[0] == event && declared).map(|category| {
            let targets = listed(structure, application, OCGS)?.map(|groups| groups.iter().map(Object::as_reference).collect::<Result<HashSet<_>, _>>()).transpose()?;
            Ok((category, targets))
        }).transpose()
    };
    let mut governed = HashMap::<_, Option<HashSet<_>>>::new();
    let automatic = entry(structure, configuration, AS)?.is_some() && catalog::configuration_policy(structure, None)?.0;
    automatic.then(|| applications(structure, configuration)).transpose()?.into_iter().flatten().map(|application| application.and_then(scope)).filter_map(Result::transpose).try_for_each(|selection| {
        let (event, groups) = selection?;
        let current = governed.entry(event).or_insert_with(|| Some(HashSet::new()));
        *current = current.take().zip(groups).map(|(mut existing, added)| {
            existing.extend(added);
            existing
        });
        Ok::<_, lopdf::Error>(())
    })?;
    Ok(governed)
}

fn usage_visibility(
    structure: &lopdf::Document,
    id: ObjectId,
    group: &Dictionary,
    governed: &HashMap<Event, Option<HashSet<ObjectId>>>,
    event: Event,
) -> Result<Option<Visibility>, lopdf::Error> {
    let [category, state] = event.keys();
    let applies = governed.get(&event).is_some_and(|targets| targets.as_ref().is_none_or(|targets| targets.contains(&id)));
    let usage = applies.then(|| nested(structure, group, &[USAGE, category])).transpose()?.flatten();
    let stated = usage.and_then(|usage| entry(structure, usage, state).transpose()).map(|state| state.and_then(Object::as_name)).transpose()?;
    Ok(match stated {
        Some(OFF) => Some(Visibility::Hidden),
        Some(ON) => Some(Visibility::Visible),
        _ => None,
    })
}

fn applications<'structure>(structure: &'structure lopdf::Document, configuration: &'structure Dictionary) -> Result<impl Iterator<Item = Result<&'structure Dictionary, lopdf::Error>>, lopdf::Error> {
    Ok(entry(structure, configuration, AS)?.map(Object::as_array).transpose()?.into_iter().flatten().map(|listed| resolved(structure, listed).and_then(Object::as_dict)))
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use catalog::bind;
pub use catalog::{add, set};
pub use session::Session;
