use core::borrow::Borrow;
use core::{convert, iter};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{AS, BASE_STATE, D, NAME, OC, OCG, OCGS, OCPROPERTIES, OFF, ON, ORDER, PRINT, PRINT_STATE, PROPERTIES, ROOT, TYPE, USAGE, VIEW, VIEW_STATE};
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::compliance::{PdfAPart, PdfUaLevel};
use rasm_drawing::Visibility;
use validated::Validated;

use crate::conformance::{self, Standard};
use crate::objects::{entry, page_content, resolved};
use crate::{Document, PdfError, Refusal, Subject};

// --- [VALUES] --------------------------------------------------------------------------

const CATEGORY: &[u8] = b"Category";
const EVENT: &[u8] = b"Event";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Group {
    pub name: Arc<str>,
    pub print: Visibility,
    pub view: Visibility,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn groups(document: &Document) -> Result<Vec<(ObjectId, Group)>, PdfError> { document.structure().and_then(entries) }

pub(crate) fn entries(structure: &lopdf::Document) -> Result<Vec<(ObjectId, Group)>, PdfError> {
    let absent = Dictionary::new();
    let properties = crate::objects::nested(structure, structure.catalog()?, &[OCPROPERTIES])?.unwrap_or(&absent);
    let configuration = crate::objects::nested(structure, properties, &[D])?.unwrap_or(&absent);
    let listed = |parent: &Dictionary, key: &[u8]| entry(structure, parent, key)?.map(|object| object.as_array()?.iter().map(Object::as_reference).collect::<Result<HashSet<_>, _>>()).transpose();

    let scope = |application: &Dictionary| -> Result<_, lopdf::Error> {
        let event = application.get_deref(EVENT, structure)?.as_name()?;
        let categories = application.get_deref(CATEGORY, structure)?.as_array()?;
        let declared = categories.iter().map(|category| resolved(structure, category)?.as_name()).process_results(|mut categories| categories.any(|category| category == event))?;
        match [VIEW, PRINT].into_iter().find(|&category| category == event && declared) {
            Some(category) => Ok(Some((category, listed(application, OCGS)?))),
            None => Ok(None),
        }
    };
    let applied = || {
        let mut governed = HashMap::<_, Option<HashSet<_>>>::new();
        applications(structure, configuration)?.map(|application| application.and_then(scope)).filter_map(Result::transpose).try_for_each(|selection| {
            let (event, groups) = selection?;
            let current = governed.entry(event).or_insert_with(|| Some(HashSet::new()));
            *current = current.take().zip(groups).map(|(mut existing, added)| {
                existing.extend(added);
                existing
            });
            Ok::<_, lopdf::Error>(())
        })?;
        Ok::<_, lopdf::Error>(governed)
    };

    let (on, off, governed) = Validated::from(listed(configuration, ON))
        .map3(Validated::from(listed(configuration, OFF)), Validated::from(applied()), |on, off, governed| (on.unwrap_or_default(), off.unwrap_or_default(), governed))
        .map_err(Subject::Configuration.located())
        .ok()?;
    let decoded = |state: &Object| {
        state.as_name().map(|name| match name {
            OFF => Visibility::Hidden,
            _ => Visibility::Visible,
        })
    };
    let (base, flipped, overridden) = match entry(structure, configuration, BASE_STATE)?.map(decoded).transpose()? {
        Some(Visibility::Hidden) => (Visibility::Hidden, Visibility::Visible, on),
        Some(Visibility::Visible) | None => (Visibility::Visible, Visibility::Hidden, off),
    };
    let stated = |id, ocg: &Dictionary, category: &[u8], key: &[u8]| {
        let selected = governed.get(category).is_some_and(|targets| targets.as_ref().is_none_or(|targets| targets.contains(&id)));
        let usage = selected.then(|| crate::objects::nested(structure, ocg, &[USAGE, category])).transpose()?.flatten();
        usage.and_then(|usage| entry(structure, usage, key).transpose()).map(|state| state.and_then(decoded)).transpose()
    };

    entry(structure, properties, OCGS)?
        .map(Object::as_array)
        .transpose()?
        .into_iter()
        .flatten()
        .map(|reference| {
            let id = reference.as_reference().map_err(NEVec::new)?;
            let ocg = structure.get_dictionary(id).map_err(NEVec::new)?;
            Validated::from(ocg.get_deref(NAME, structure).and_then(decode_text_string))
                .map3(Validated::from(stated(id, ocg, VIEW, VIEW_STATE)), Validated::from(stated(id, ocg, PRINT, PRINT_STATE)), |name, view, print| {
                    let view = view.or(overridden.contains(&id).then_some(flipped)).unwrap_or(base);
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

// --- [WRITING]

pub fn set<I>(document: &Document, application: &str, groups: I) -> Result<Document, PdfError>
where I: IntoIterator<Item: Borrow<(ObjectId, Group)>> {
    let prior = document.structure()?;
    let mut held = entries(prior)?.into_iter().collect::<IndexMap<_, _>>();
    groups.into_iter().try_for_each(|requested| {
        let (id, group) = requested.borrow();
        held.get_mut(id).ok_or(PdfError::Group(*id)).map(|current| current.clone_from(group))
    })?;
    let ocgs = held.into_iter().collect::<Vec<_>>();
    match &ocgs {
        [] => Ok(document.clone()),
        ocgs => {
            let edits = edits(prior, ocgs, application)?;
            document.revised(prior, edits)
        }
    }
}

pub(crate) fn bind(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: &[Vec<Group>], application: &str) -> Result<(), PdfError> {
    let registered = pages.iter().flatten().collect::<IndexSet<_>>();
    let ocgs = registered.iter().map(|&group| structure.try_add_object(dictionary! { TYPE => Object::Name(OCG.to_vec()) }).map(|id| (id, group.clone()))).collect::<Result<Vec<_>, _>>()?;
    apply(structure, &ocgs, application)?;

    iter::zip(sheets, pages).filter(|(_, layers)| !layers.is_empty()).try_for_each(|(&page, layers)| {
        let bound = layers.iter().filter_map(|group| registered.get_index_of(group)).map(|index| ocgs[index].0).map(|id| (format!("oc{}", id.0), id));
        let mut pending = bound.clone().peekable();
        let content = page_content(structure, page)?.unwrap_or_default();
        let tag = |operation: Operation| match pending.next_if(|_| operation.operator == "Do") {
            Some((name, _)) => Either::Left([Operation::new("BDC", vec![Object::Name(OC.to_vec()), Object::from(name)]), operation, Operation::new("EMC", Vec::new())].into_iter()),
            None => Either::Right(iter::once(operation)),
        };
        let operations = Content::decode_iter(&content).process_results(|operations| operations.flat_map(tag).collect::<Vec<_>>())?;
        structure.change_page_content(page, Content { operations }.encode()?)?;
        let properties = structure.get_or_create_resources(page)?.as_dict_mut()?.as_hashmap_mut().entry(PROPERTIES.to_vec()).or_insert_with(|| Object::Dictionary(Dictionary::new())).as_dict_mut()?;
        properties.as_hashmap_mut().extend(bound.map(|(name, id)| (name.into_bytes(), Object::Reference(id))));
        Ok(())
    })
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

    let subdictionary = |document: &lopdf::Document, parent: &Dictionary, key: &[u8]| crate::objects::nested(document, parent, &[key]).map(|found| found.cloned().unwrap_or_default());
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

fn applications<'structure>(structure: &'structure lopdf::Document, configuration: &'structure Dictionary) -> Result<impl Iterator<Item = Result<&'structure Dictionary, lopdf::Error>>, lopdf::Error> {
    Ok(entry(structure, configuration, AS)?.map(Object::as_array).transpose()?.into_iter().flatten().map(|listed| resolved(structure, listed).and_then(Object::as_dict)))
}
