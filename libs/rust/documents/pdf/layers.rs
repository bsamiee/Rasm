use core::borrow::Borrow;
use core::{convert, iter};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{AS, BASE_STATE, D, NAME, OC, OCG, OCGS, OCPROPERTIES, OFF, ON, ORDER, PRINT, PRINT_STATE, PROPERTIES, ROOT, TYPE, USAGE, VIEW, VIEW_STATE};
use indexmap::IndexSet;
use itertools::Either;
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::compliance::{PdfAPart, PdfUaLevel};
use rasm_drawing::Visibility;
use validated::Validated;

use crate::{Document, PdfError, Refusal, Standard, Subject, conformance, entry};

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVENT: &[u8] = b"Event";
const CATEGORY: &[u8] = b"Category";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Group {
    pub name: Arc<str>,
    pub print: Visibility,
    pub view: Visibility,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn groups(document: &Document) -> Result<Vec<(ObjectId, Group)>, PdfError> { crate::structure(document).and_then(|structure| entries(&structure)) }

pub fn set<I>(document: &Document, application: &str, groups: I) -> Result<Document, PdfError>
where I: IntoIterator<Item: Borrow<(ObjectId, Group)>> {
    let prior = crate::structure(document)?;
    let held = entries(&prior)?;
    let present = held.iter().map(|&(id, _)| id).collect::<HashSet<_>>();
    let requested = groups
        .into_iter()
        .map(|requested| {
            let (id, group): &(ObjectId, Group) = requested.borrow();
            present.contains(id).then(|| (*id, group.clone())).ok_or(PdfError::Group(*id))
        })
        .collect::<Result<HashMap<_, _>, _>>()?;
    let ocgs = held.into_iter().map(|(id, stated)| (id, requested.get(&id).cloned().unwrap_or(stated))).collect::<Vec<_>>();
    match &ocgs {
        [] => Ok(document.clone()),
        ocgs => {
            let edits = edits(&prior, ocgs, application)?;
            crate::revised(document, prior, edits)
        }
    }
}

pub(crate) fn apply(structure: &mut lopdf::Document, ocgs: &[(ObjectId, Group)], application: &str) -> Result<(), PdfError> {
    let updates = edits(structure, ocgs, application)?;
    structure.objects.extend(updates);
    Ok(())
}

fn edits(structure: &lopdf::Document, ocgs: &[(ObjectId, Group)], application: &str) -> Result<impl Iterator<Item = (ObjectId, Object)> + use<>, PdfError> {
    let forbids = conformance::declared(structure)?.0.iter().any(|standard| match standard {
        Standard::Archival(level) => match level.part() {
            PdfAPart::Part1 | PdfAPart::Part2 | PdfAPart::Part3 => true,
        },
        Standard::Accessibility(PdfUaLevel::Ua1 | PdfUaLevel::Ua2) => true,
        Standard::Press(_) => false,
    });
    let split = ocgs.iter().find(|(_, group)| group.print != group.view);
    split.filter(|_| forbids).map_or(Ok(()), |(_, group)| Err(PdfError::Named { name: group.name.clone(), refusal: Refusal::Usage }))?;
    let subdictionary = |document: &lopdf::Document, parent: &Dictionary, key: &[u8]| crate::nested(document, parent, &[key]).map(|found| found.cloned().unwrap_or_default());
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
    let usage = (!forbids)
        .then(|| applications(structure, &configuration))
        .transpose()?
        .into_iter()
        .flatten()
        .map(|usage| {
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
                .map(|event| Ok(Object::from(dictionary! { EVENT => Object::Name(event.to_vec()), CATEGORY => vec![Object::Name(event.to_vec())], OCGS => all.clone() }))),
        )
        .collect::<Result<Vec<_>, _>>()?;
    configuration.set(ON, shown(Visibility::Visible));
    configuration.set(OFF, shown(Visibility::Hidden));
    configuration.as_hashmap_mut().entry(NAME.to_vec()).or_insert_with(|| text_string(application));
    configuration.as_hashmap_mut().entry(ORDER.to_vec()).or_insert_with(|| Object::Array(all.clone()));
    match usage {
        [] => drop(configuration.remove(AS)),
        usage => configuration.set(AS, usage),
    }
    properties.set(OCGS, all);
    properties.set(D, configuration);
    catalog.set(OCPROPERTIES, properties);
    Ok(updated.into_iter().chain(iter::once((id.unwrap_or(root.as_reference()?), Object::Dictionary(catalog)))))
}

pub(crate) fn bind(structure: &mut lopdf::Document, pages: &[Vec<Group>], application: &str) -> Result<(), PdfError> {
    let registered = pages.iter().flatten().collect::<IndexSet<_>>();
    let ocgs = registered.iter().map(|&group| structure.try_add_object(dictionary! { TYPE => Object::Name(OCG.to_vec()) }).map(|id| (id, group.clone()))).collect::<Result<Vec<_>, _>>()?;
    apply(structure, &ocgs, application)?;
    let sheets = structure.page_iter().collect::<Vec<_>>();
    iter::zip(sheets, pages).filter(|(_, layers)| !layers.is_empty()).try_for_each(|(page, layers)| {
        let bound = layers.iter().filter_map(|group| registered.get_index_of(group)).map(|index| ocgs[index].0).map(|id| (format!("oc{}", id.0), id));
        let mut pending = bound.clone().peekable();
        let operations = structure
            .get_and_decode_page_content(page)?
            .operations
            .into_iter()
            .flat_map(|operation| match pending.next_if(|_| operation.operator == "Do") {
                Some((name, _)) => Either::Left([Operation::new("BDC", vec![Object::Name(OC.to_vec()), Object::from(name)]), operation, Operation::new("EMC", Vec::new())].into_iter()),
                None => Either::Right(iter::once(operation)),
            })
            .collect::<Vec<_>>();
        structure.change_page_content(page, Content { operations }.encode()?)?;
        let properties = structure.get_or_create_resources(page)?.as_dict_mut()?.as_hashmap_mut().entry(PROPERTIES.to_vec()).or_insert_with(|| Object::Dictionary(Dictionary::new())).as_dict_mut()?;
        properties.as_hashmap_mut().extend(bound.map(|(name, id)| (name.into_bytes(), Object::Reference(id))));
        Ok(())
    })
}

pub(crate) fn entries(structure: &lopdf::Document) -> Result<Vec<(ObjectId, Group)>, PdfError> {
    crate::nested(structure, structure.catalog()?, &[OCPROPERTIES])?.map_or(Ok(Vec::new()), |properties| {
        let absent = Dictionary::new();
        let configuration = crate::nested(structure, properties, &[D])?.unwrap_or(&absent);
        let listed =
            |parent: &Dictionary, key: &[u8]| entry(structure, parent, key)?.map(Object::as_array).transpose()?.into_iter().flatten().map(Object::as_reference).collect::<Result<HashSet<_>, _>>();
        let applications = applications(structure, configuration)?;
        let applied = |event: &[u8]| {
            applications
                .iter()
                .map(|application| {
                    let governs = application.get_deref(EVENT, structure)?.as_name()? == event
                        && application.get_deref(CATEGORY, structure)?.as_array()?.iter().any(|category| category.as_name().is_ok_and(|name| name == event));
                    governs.then(|| listed(application, OCGS)).transpose()
                })
                .collect::<Result<Vec<_>, _>>()
                .map(|lists| lists.into_iter().flatten().flatten().collect::<HashSet<_>>())
        };
        let located = |subject: Subject, errors: NEVec<lopdf::Error>| errors.into_nonempty_iter().map(|error| (subject.clone(), PdfError::from(error))).collect::<NEVec<_>>();
        let (on, off, viewed, printed) = Validated::from(listed(configuration, ON))
            .map4(Validated::from(listed(configuration, OFF)), Validated::from(applied(VIEW)), Validated::from(applied(PRINT)), |on, off, viewed, printed| (on, off, viewed, printed))
            .ok()
            .map_err(|errors| PdfError::Refused(located(Subject::Configuration, errors)))?;
        let decoded = |state: &Object| {
            state.as_name().map(|name| match name {
                OFF => Visibility::Hidden,
                _ => Visibility::Visible,
            })
        };
        let (base, overridden) = match entry(structure, configuration, BASE_STATE)?.map(decoded).transpose()? {
            Some(Visibility::Hidden) => (Visibility::Hidden, on.into_iter().map(|id| (id, Visibility::Visible)).collect::<HashMap<_, _>>()),
            Some(Visibility::Visible) | None => (Visibility::Visible, off.into_iter().map(|id| (id, Visibility::Hidden)).collect()),
        };
        entry(structure, properties, OCGS)?
            .map(Object::as_array)
            .transpose()?
            .into_iter()
            .flatten()
            .map(|reference| {
                let id = reference.as_reference().map_err(NEVec::new)?;
                let ocg = structure.get_dictionary(id).map_err(NEVec::new)?;
                let stated = |governed: &HashSet<ObjectId>, category: &[u8], key: &[u8]| {
                    let usage = governed.contains(&id).then(|| crate::nested(structure, ocg, &[USAGE, category])).transpose()?.flatten();
                    usage.and_then(|usage| entry(structure, usage, key).transpose()).map(|state| state.and_then(decoded)).transpose()
                };
                Validated::from(ocg.get_deref(NAME, structure).and_then(decode_text_string))
                    .map3(Validated::from(stated(&viewed, VIEW, VIEW_STATE)), Validated::from(stated(&printed, PRINT, PRINT_STATE)), |name, view, print| {
                        let view = view.or_else(|| overridden.get(&id).copied()).unwrap_or(base);
                        (id, Group { name: Arc::from(name), print: print.unwrap_or(view), view })
                    })
                    .ok()
            })
            .enumerate()
            .map(|(index, read)| read.map_err(|errors| located(Subject::Group(index), errors)))
            .collect::<Validated<Vec<_>, _>>()
            .ok()
            .map_err(|errors| PdfError::Refused(errors.into_nonempty_iter().flat_map(convert::identity).collect()))
    })
}

fn applications<'structure>(structure: &'structure lopdf::Document, configuration: &'structure Dictionary) -> Result<Vec<&'structure Dictionary>, lopdf::Error> {
    entry(structure, configuration, AS)?
        .map(Object::as_array)
        .transpose()?
        .into_iter()
        .flatten()
        .map(|listed| crate::resolved(structure, listed).and_then(Object::as_dict))
        .collect::<Result<Vec<_>, _>>()
}
