use core::borrow::Borrow;
use core::{convert, iter};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{
    AS, BASE_STATE, D, EXPORT, EXPORT_STATE, FORM, NAME, OC, OCG, OCGS, OCPROPERTIES, OFF, ON, ORDER, PRINT, PRINT_STATE, PROPERTIES, ROOT, SUBTYPE, TYPE, USAGE, VIEW, VIEW_STATE, XOBJECT,
};
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use krilla::configure::PdfVersion;
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::compliance::PdfUaLevel;
use rasm_drawing::Visibility;
use validated::Validated;

use crate::conformance::{self, Standard};
use crate::objects::{entry, nested, page_content, place, resolved, resources};
use crate::{Document, PdfError, Refusal, Subject};

// --- [MODULES] -------------------------------------------------------------------------

mod session;

// --- [VALUES] --------------------------------------------------------------------------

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

fn properties(structure: &lopdf::Document) -> Result<Option<&Dictionary>, lopdf::Error> {
    nested(structure, structure.catalog()?, &[OCPROPERTIES])
}

fn configuration<'structure>(structure: &'structure lopdf::Document, properties: &'structure Dictionary, index: usize) -> Result<Option<&'structure Dictionary>, lopdf::Error> {
    match index {
        0 => nested(structure, properties, &[D]),
        index => listed(structure, properties, CONFIGS)?.and_then(|entries| entries.get(index - 1)).map(|object| resolved(structure, object)?.as_dict()).transpose(),
    }
}

fn inherit_controls(structure: &lopdf::Document, default: &Dictionary, configuration: &mut Dictionary) -> Result<(), lopdf::Error> {
    [ORDER, RADIO_GROUPS].into_iter().try_for_each(|key| {
        entry(structure, configuration, key)?.is_none().then(|| default.get(key).ok()).flatten().into_iter().for_each(|value| configuration.set(key, value.clone()));
        Ok(())
    })
}

pub(crate) fn project(document: &Document, index: usize, hidden: impl Fn(ObjectId) -> bool) -> Result<Document, PdfError> {
    let prior = document.structure()?;
    match properties(prior)? {
        None => Ok(document.clone()),
        Some(properties) => {
            let root = prior.trailer.get(ROOT)?.as_reference()?;
            let mut catalog = prior.get_dictionary(root)?.clone();
            let mut properties = properties.clone();
            let default = configuration(prior, &properties, 0)?;
            let mut selected = configuration(prior, &properties, index)?.cloned().unwrap_or_default();
            default.into_iter().try_for_each(|default| inherit_controls(prior, default, &mut selected))?;
            (index != 0).then(|| place(&mut selected, NAME, default.and_then(|configuration| configuration.get(NAME).ok()).cloned()));
            let groups = identifiers(prior)?.collect::<Result<Vec<_>, _>>()?;
            let (off, on): (Vec<_>, Vec<_>) = groups.into_iter().partition(|&id| hidden(id));
            let references = |groups: Vec<ObjectId>| groups.into_iter().map(Object::Reference).collect::<Vec<_>>();
            selected.set(BASE_STATE, Object::Name(ON.to_vec()));
            selected.set(ON, references(on));
            selected.set(OFF, references(off));
            selected.remove(AS);
            properties.set(D, selected);
            catalog.set(OCPROPERTIES, properties);
            document.revised([(root, Object::Dictionary(catalog))])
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
    identifiers(structure)?
        .map(|id| {
            let id = id.map_err(NEVec::new)?;
            let ocg = structure.get_dictionary(id).map_err(NEVec::new)?;
            Validated::from(ocg.get_deref(NAME, structure).and_then(decode_text_string))
                .map3(Validated::from(usage_visibility(structure, id, ocg, &governed, Event::View)),
                    Validated::from(usage_visibility(structure, id, ocg, &governed, Event::Print)), |name, view, print| {
                    let view = view.unwrap_or_else(|| visibility(off.contains(&id) || (default_off && !on.contains(&id))));
                    (id, Group { name: Arc::from(name), print: print.unwrap_or(view), view })
                })
                .ok()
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
    let automatic = entry(structure, configuration, AS)?.is_some() && configuration_policy(structure, None)?.0;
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

// --- [WRITING]

pub fn set<I>(document: &Document, application: &str, groups: I) -> Result<Document, PdfError>
where I: IntoIterator<Item: Borrow<(ObjectId, Group)>> {
    let mut requested = groups.into_iter().peekable();
    match requested.peek() {
        None => Ok(document.clone()),
        Some(_) => {
            let prior = document.structure()?;
            let mut held = entries(prior)?.into_iter().collect::<IndexMap<_, _>>();
            requested.try_for_each(|requested| {
                let (id, group) = requested.borrow();
                held.get_mut(id).ok_or(PdfError::Group(*id)).map(|current| current.clone_from(group))
            })?;
            let ocgs = held.into_iter().collect::<Vec<_>>();
            document.revised(edits(prior, &ocgs, Some(application))?)
        }
    }
}

pub(crate) fn bind(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: &[Vec<(Group, usize)>], application: Option<&str>) -> Result<(), PdfError> {
    let registered = pages.iter().flat_map(|groups| occurrences(groups)).map(|(key, _)| key).collect::<IndexSet<_>>();
    let ocgs = registered.iter().map(|&(group, _)| structure.try_add_object(dictionary! { TYPE => Object::Name(OCG.to_vec()) }).map(|id| (id, group.clone()))).collect::<Result<Vec<_>, _>>()?;
    let mut combined = entries(structure)?;
    combined.extend(ocgs.iter().cloned());
    apply(structure, &combined, application)?;

    iter::zip(sheets, pages).filter(|(_, layers)| layers.iter().any(|(_, forms)| *forms > 0)).try_for_each(|(&page, layers)| {
        let bound = occurrences(layers).filter_map(|(key, forms)| registered.get_index_of(&key).map(|index| (ocgs[index].0, forms)))
            .flat_map(|(id, forms)| iter::repeat_n(id, forms)).map(|id| (format!("oc{}", id.0), id));
        let mut pending = bound.clone().peekable();
        let content = page_content(structure, page)?.unwrap_or_default();
        let figures = resources(structure, page)?.map(|resources| nested(structure, resources, &[XOBJECT])).transpose()?.flatten();
        let mut seen = 0;
        let tag = |operation: Operation| {
            let isolated = form_invocation(structure, figures, &operation);
            seen += usize::from(isolated);
            match pending.next_if(|_| isolated) {
                Some((name, _)) => Either::Left([Operation::new("BDC", vec![Object::Name(OC.to_vec()), Object::from(name)]), operation, Operation::new("EMC", Vec::new())].into_iter()),
                None => Either::Right(iter::once(operation)),
            }
        };
        let operations = Content::decode_iter(&content).process_results(|operations| operations.flat_map(tag).collect::<Vec<_>>())?;
        let expected: usize = layers.iter().map(|(_, forms)| forms).sum();
        (seen == expected).ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("page {} {} R has {seen} form placements, expected {expected} from its drawing layers", page.0, page.1)))?;
        structure.change_page_content(page, Content { operations }.encode()?)?;
        let properties = structure.get_or_create_resources(page)?.as_dict_mut()?.as_hashmap_mut().entry(PROPERTIES.to_vec()).or_insert_with(|| Object::Dictionary(Dictionary::new())).as_dict_mut()?;
        properties.as_hashmap_mut().extend(bound.map(|(name, id)| (name.into_bytes(), Object::Reference(id))));
        Ok(())
    })
}

fn form_invocation(structure: &lopdf::Document, figures: Option<&Dictionary>, operation: &Operation) -> bool {
    match (operation.operator.as_str(), operation.operands.as_slice()) {
        ("Do", [Object::Name(resource)]) => figures
            .and_then(|figures| figures.get_deref(resource, structure).ok())
            .and_then(|figure| figure.as_stream().ok())
            .is_some_and(|form| form.dict.get(SUBTYPE).and_then(Object::as_name).ok() == Some(FORM)),
        _ => false,
    }
}

fn occurrences(groups: &[(Group, usize)]) -> impl Iterator<Item = ((&Group, usize), usize)> + Clone {
    let mut counts = HashMap::new();
    groups.iter().map(move |(group, forms)| {
        let seen = counts.entry(group).or_insert(0_usize);
        *seen += 1;
        ((group, *seen), *forms)
    })
}

pub(crate) fn apply(structure: &mut lopdf::Document, ocgs: &[(ObjectId, Group)], application: Option<&str>) -> Result<(), PdfError> {
    let updates = edits(structure, ocgs, application)?;
    structure.objects.extend(updates);
    Ok(())
}

pub(crate) fn extend(structure: &lopdf::Document, catalog: &mut Dictionary, groups: &[(ObjectId, Group)]) -> Result<(), PdfError> {
    match groups {
        [] => Ok(()),
        groups => {
            let mut properties = nested(structure, catalog, &[OCPROPERTIES])?.cloned().unwrap_or_default();
            let mut configuration = nested(structure, &properties, &[D])?.cloned().unwrap_or_default();
            let original = entry(structure, &properties, OCGS)?.map(Object::as_array).transpose()?.cloned().unwrap_or_default();
            let split = groups.iter().filter(|(_, group)| group.print != group.view).collect::<Vec<_>>();
            let (_, named) = configuration_policy(structure, split.first().map(|(_, group)| group))?;
            let refs = || groups.iter().map(|&(id, _)| Object::Reference(id));
            let existing = |key| entry(structure, &configuration, key)?.map(Object::as_array).transpose().map(|array| array.cloned());
            let choices = [ON, OFF].map(|key| {
                let mut choices = existing(key)?.unwrap_or_default();
                let visibility = match key {
                    ON => Visibility::Visible,
                    _ => Visibility::Hidden,
                };
                choices.extend(groups.iter().filter(|(_, group)| group.view == visibility).map(|&(id, _)| Object::Reference(id)));
                Ok::<_, lopdf::Error>((key, choices))
            });
            let order = existing(ORDER)?.unwrap_or_else(|| original.clone()).into_iter().chain(refs()).collect::<Vec<_>>();
            let usage = applications(structure, &configuration)?
                .map(|application| {
                    let mut application = application?.clone();
                    entry(structure, &application, OCGS)?.is_none().then(|| application.set(OCGS, original.clone()));
                    Ok::<_, lopdf::Error>(Object::Dictionary(application))
                })
                .chain((!split.is_empty()).then_some([VIEW, PRINT]).into_iter().flatten().map(|event| {
                    Ok(usage_application(event, split.iter().map(|(id, _)| Object::Reference(*id)).collect()))
                }))
                .collect::<Result<Vec<_>, _>>()?;
            choices.into_iter().try_for_each(|choice| {
                let (key, choices) = choice?;
                configuration.set(key, choices);
                Ok::<_, lopdf::Error>(())
            })?;
            (!usage.is_empty()).then(|| configuration.set(AS, usage));
            name_configuration(&mut configuration, None, named);
            configuration.set(ORDER, order);
            properties.set(OCGS, original.into_iter().chain(refs()).collect::<Vec<_>>());
            properties.set(D, configuration);
            catalog.set(OCPROPERTIES, properties);
            Ok(())
        }
    }
}

fn configuration_policy(structure: &lopdf::Document, split: Option<&Group>) -> Result<(bool, bool), PdfError> {
    let (permitted, named) = conformance::declared(structure)?.filter_map(Result::ok).fold((true, false), |(permitted, named), standard| match standard {
        Standard::Archival(level) => (permitted && level.max() >= PdfVersion::Pdf20, true),
        Standard::Accessibility(PdfUaLevel::Ua1 | PdfUaLevel::Ua2) => (false, named),
        Standard::Press(_) => (false, true),
    });
    split.filter(|_| !permitted).map_or(Ok((permitted, named)), |group| Err(PdfError::Named { name: group.name.clone(), refusal: Refusal::Usage }))
}

fn name_configuration(configuration: &mut Dictionary, application: Option<&str>, required: bool) {
    application.or(required.then_some("Default")).into_iter().for_each(|name| {
        configuration.as_hashmap_mut().entry(NAME.to_vec()).or_insert_with(|| text_string(name));
    });
}

fn usage_application(event: &[u8], groups: Vec<Object>) -> Object {
    Object::from(dictionary! { EVENT => Object::Name(event.to_vec()), CATEGORY => vec![Object::Name(event.to_vec())], OCGS => groups })
}

fn edits(structure: &lopdf::Document, ocgs: &[(ObjectId, Group)], application: Option<&str>) -> Result<impl Iterator<Item = (ObjectId, Object)> + use<>, PdfError> {
    let split = ocgs.iter().find_map(|(_, group)| (group.print != group.view).then_some(group));
    let (permitted, named) = configuration_policy(structure, split)?;

    let subdictionary = |document: &lopdf::Document, parent: &Dictionary, key: &[u8]| nested(document, parent, &[key]).map(|found| found.cloned().unwrap_or_default());
    let updated = ocgs
        .iter()
        .map(|(id, group)| {
            let reference = Object::Reference(*id);
            let (resolved, object) = structure.dereference(&reference)?;
            let mut ocg = object.as_dict()?.clone();
            let mut usage = subdictionary(structure, &ocg, USAGE)?;
            [(PRINT, PRINT_STATE, group.print), (VIEW, VIEW_STATE, group.view)].into_iter().try_for_each(|(category, key, visibility)| {
                let state = match visibility {
                    Visibility::Visible => ON,
                    Visibility::Hidden => OFF,
                };
                let mut stated = subdictionary(structure, &usage, category)?;
                stated.set(key, Object::Name(state.to_vec()));
                usage.set(category, stated);
                Ok::<_, lopdf::Error>(())
            })?;
            ocg.set(NAME, text_string(&group.name));
            ocg.set(USAGE, usage);
            Ok::<_, lopdf::Error>((resolved.unwrap_or(*id), Object::Dictionary(ocg)))
        })
        .collect::<Result<Vec<_>, _>>()?;

    let all = ocgs.iter().map(|&(id, _)| Object::Reference(id)).collect::<Vec<_>>();
    let shown = |visibility: Visibility| ocgs.iter().filter(|(_, group)| group.view == visibility).map(|&(id, _)| Object::Reference(id)).collect::<Vec<_>>();
    let root = structure.trailer.get(ROOT)?;
    let (id, catalog) = structure.dereference(root)?;
    let mut catalog = catalog.as_dict()?.clone();
    let mut properties = subdictionary(structure, &catalog, OCPROPERTIES)?;
    let mut configuration = subdictionary(structure, &properties, D)?;

    let usage = permitted
        .then(|| applications(structure, &configuration))
        .transpose()?
        .into_iter()
        .flatten()
        .map(|usage| {
            let usage = usage?;
            let event = usage.get_deref(EVENT, structure)?.as_name()?;
            let stated = usage.get_deref(CATEGORY, structure)?.as_array()?.iter();
            let categories = stated.filter(|category| !category.as_name().is_ok_and(|name| name == event && [VIEW, PRINT].contains(&name))).cloned().collect::<Vec<_>>();
            Ok::<_, lopdf::Error>((!categories.is_empty()).then(|| {
                let mut kept = usage.clone();
                kept.set(CATEGORY, categories);
                Object::Dictionary(kept)
            }))
        })
        .filter_map(Result::transpose)
        .chain(
            split
                .into_iter()
                .flat_map(|_| [VIEW, PRINT])
                .map(|event| Ok(usage_application(event, all.clone()))),
        )
        .collect::<Result<Vec<_>, _>>()?;

    configuration.set(ON, shown(Visibility::Visible));
    configuration.set(OFF, shown(Visibility::Hidden));
    name_configuration(&mut configuration, application, named);
    let original = listed(structure, &properties, OCGS)?.unwrap_or_default();
    let order = listed(structure, &configuration, ORDER)?.map_or_else(
        || all.clone(),
        |order| order.iter().cloned().chain(all.iter().filter(|group| !original.contains(group)).cloned()).collect(),
    );
    configuration.set(ORDER, order);
    match usage {
        [] => drop(configuration.remove(AS)),
        usage => configuration.set(AS, usage),
    }
    properties.set(OCGS, all);
    properties.set(D, configuration);
    catalog.set(OCPROPERTIES, properties);
    Ok(updated.into_iter().chain(iter::once((id.unwrap_or(root.as_reference()?), Object::Dictionary(catalog)))))
}

fn applications<'structure>(structure: &'structure lopdf::Document, configuration: &'structure Dictionary) -> Result<impl Iterator<Item = Result<&'structure Dictionary, lopdf::Error>>, lopdf::Error> {
    Ok(entry(structure, configuration, AS)?.map(Object::as_array).transpose()?.into_iter().flatten().map(|listed| resolved(structure, listed).and_then(Object::as_dict)))
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use session::Session;
