use core::{borrow::Borrow, iter};
use std::collections::HashMap;

use hayro_syntax::object::dict::keys::{
    AS, BASE_STATE, D, FORM, NAME, OC, OCG, OCGS, OCPROPERTIES, OFF, ON, ORDER, PRINT, PRINT_STATE, PROPERTIES, ROOT, SUBTYPE, TYPE, USAGE, VERSION, VIEW, VIEW_STATE, XOBJECT,
};
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use krilla::configure::{Archival, PdfVersion};
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use pdf_oxide::compliance::PdfUaLevel;
use rasm_drawing::Visibility;

use super::{CATEGORY, CONFIGS, EVENT, Group, applications, configuration, entries, identifiers, listed, properties};
use crate::conformance::{self, Standard};
use crate::objects::streams;
use crate::objects::{entry, nested, resolved, resources, version};
use crate::{Document, PdfError, Refusal};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn add(document: &Document, groups: impl IntoIterator<Item = Group>) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let mut requested = groups.into_iter().peekable();
    match requested.peek() {
        None => Ok((document.clone(), Vec::new())),
        Some(_) => document.revise(|prior, delta| {
            conformance::declared(prior)?.try_for_each(|standard| match standard? {
                Standard::Archival(Archival::A1_A | Archival::A1_B) => Err(pdf_oxide::Error::InvalidOperation("PDF/A-1 forbids optional content".into()).into()),
                Standard::Press(level) if !level.allows_layers() => Err(PdfError::Press(level)),
                _ => Ok::<_, PdfError>(()),
            })?;
            let root = prior.trailer.get(ROOT)?.as_reference()?;
            let mut catalog = prior.get_dictionary(root)?.clone();
            (version(prior)? < "1.5").then(|| catalog.set(VERSION, "1.5"));
            let groups = requested.map(|group| {
                let original = dictionary! { TYPE => Object::Name(OCG.to_vec()) };
                let id = delta.try_add_object(definition(prior, original, &group)?)?;
                Ok::<_, lopdf::Error>((id, group))
            }).collect::<Result<Vec<_>, _>>()?;
            configure(prior, &mut catalog, &groups, None)?;
            delta.set_object(root, catalog);
            Ok(groups.into_iter().map(|(id, _)| id).collect())
        }),
    }
}

pub fn set<I>(document: &Document, application: &str, groups: I) -> Result<Document, PdfError>
where I: IntoIterator<Item: Borrow<(ObjectId, Group)>> {
    let mut requested = groups.into_iter().peekable();
    match requested.peek() {
        None => Ok(document.clone()),
        Some(_) => {
            let prior = document.structure()?;
            let held = entries(prior)?.into_iter().collect::<IndexMap<_, _>>();
            let choices = requested.map(|requested| {
                let (id, group) = requested.borrow();
                held.contains_key(id).then(|| (*id, group.clone())).ok_or(PdfError::Group(*id))
            }).collect::<Result<IndexMap<_, _>, _>>()?;
            let changed = choices.into_iter().filter(|(id, group)| held.get(id) != Some(group)).collect::<Vec<_>>();
            match changed.as_slice() {
                [] => Ok(document.clone()),
                changed => document.revised(edits(prior, changed, Some(application))?),
            }
        }
    }
}

pub(super) fn save(document: &Document, selected: usize, name: &str, hidden: impl Fn(ObjectId) -> bool) -> Result<Document, PdfError> {
    (!name.trim().is_empty()).ok_or_else(|| pdf_oxide::Error::InvalidOperation("an optional content configuration needs a name".to_owned()))?;
    let prior = document.structure()?;
    let root = prior.trailer.get(ROOT)?.as_reference()?;
    let mut catalog = prior.get_dictionary(root)?.clone();
    let mut properties = properties(prior)?.ok_or(lopdf::Error::ObjectIdMismatch)?.clone();
    let default = configuration(prior, &properties, 0)?;
    let name_of = |config| entry(prior, config, NAME)?.map(decode_text_string).transpose();
    (default.map(name_of).transpose()?.flatten().as_deref() != Some(name))
        .ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("the default optional content configuration already uses {name:?}")))?;
    let mut active = configuration(prior, &properties, selected)?.cloned().unwrap_or_default();
    active.set(NAME, text_string(name));
    states(prior, &mut active, hidden)?;
    let preserved = applications(prior, &active)?.map(|rule| {
        let rule = rule?;
        Ok::<_, lopdf::Error>((rule.get_deref(EVENT, prior)?.as_name()? != VIEW).then(|| Object::Dictionary(rule.clone())))
    }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
    match preserved.as_slice() {
        [] => drop(active.remove(AS)),
        _ => active.set(AS, preserved),
    }
    let (mut alternatives, matching) = configured_alternatives(prior, &properties, name_of, name)?;
    match matching {
        None => alternatives.push(Object::Dictionary(active)),
        Some(index) => alternatives[index] = Object::Dictionary(active),
    }
    properties.set(CONFIGS, alternatives);
    catalog.set(OCPROPERTIES, properties);
    document.revised([(root, Object::Dictionary(catalog))])
}

fn configured_alternatives<'a>(
    prior: &'a lopdf::Document,
    properties: &'a Dictionary,
    name_of: impl Fn(&'a Dictionary) -> Result<Option<String>, lopdf::Error>,
    requested: &str,
) -> Result<(Vec<Object>, Option<usize>), PdfError> {
    let alternatives = listed(prior, properties, CONFIGS)?.unwrap_or_default();
    let matching = alternatives.iter().enumerate().map(|(index, entry)| {
        let name = name_of(resolved(prior, entry)?.as_dict()?)?;
        Ok::<_, lopdf::Error>((name.as_deref() == Some(requested)).then_some(index))
    }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
    match matching.as_slice() {
        [] => Ok((alternatives.to_vec(), None)),
        [index] => Ok((alternatives.to_vec(), Some(*index))),
        _ => Err(pdf_oxide::Error::InvalidOperation(format!("more than one optional content configuration uses {requested:?}")).into()),
    }
}

pub(super) fn states(prior: &lopdf::Document, config: &mut Dictionary, hidden: impl Fn(ObjectId) -> bool) -> Result<(), lopdf::Error> {
    let groups = identifiers(prior)?.collect::<Result<Vec<_>, _>>()?;
    let (off, on): (Vec<_>, Vec<_>) = groups.into_iter().map(Object::Reference).partition(|group| group.as_reference().is_ok_and(&hidden));
    config.set(BASE_STATE, Object::Name(ON.to_vec()));
    config.set(ON, on);
    config.set(OFF, off);
    Ok(())
}

pub(crate) fn bind(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: &[Vec<(Group, usize)>], application: Option<&str>) -> Result<(), PdfError> {
    let registered = pages.iter().flat_map(|groups| occurrences(groups)).map(|(key, _)| key).collect::<IndexSet<_>>();
    let ocgs = registered.iter().map(|&(group, _)| structure.try_add_object(dictionary! { TYPE => Object::Name(OCG.to_vec()) }).map(|id| (id, group.clone()))).collect::<Result<Vec<_>, _>>()?;
    apply(structure, &ocgs, application)?;

    iter::zip(sheets, pages).filter(|(_, layers)| layers.iter().any(|(_, forms)| *forms > 0)).try_for_each(|(&page, layers)| {
        let bound = occurrences(layers).filter_map(|(key, forms)| registered.get_index_of(&key).map(|index| (ocgs[index].0, forms)))
            .flat_map(|(id, forms)| iter::repeat_n(id, forms)).map(|id| (format!("oc{}", id.0), id));
        let mut pending = bound.clone().peekable();
        let content = streams::joined(structure, page)?.unwrap_or_default();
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
        groups => configure(structure, catalog, groups, None),
    }
}

pub(super) fn configuration_policy(structure: &lopdf::Document, split: Option<&Group>) -> Result<(bool, bool), PdfError> {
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

fn definition(structure: &lopdf::Document, mut ocg: Dictionary, group: &Group) -> Result<Dictionary, lopdf::Error> {
    let subdictionary = |parent: &Dictionary, key: &[u8]| nested(structure, parent, &[key]).map(|found| found.cloned().unwrap_or_default());
    let mut usage = subdictionary(&ocg, USAGE)?;
    [(PRINT, PRINT_STATE, group.print), (VIEW, VIEW_STATE, group.view)].into_iter().try_for_each(|(category, key, visibility)| {
        let state = match visibility {
            Visibility::Visible => ON,
            Visibility::Hidden => OFF,
        };
        let mut stated = subdictionary(&usage, category)?;
        stated.set(key, Object::Name(state.to_vec()));
        usage.set(category, stated);
        Ok::<_, lopdf::Error>(())
    })?;
    ocg.set(NAME, text_string(&group.name));
    ocg.set(USAGE, usage);
    Ok(ocg)
}

fn edits(structure: &lopdf::Document, ocgs: &[(ObjectId, Group)], application: Option<&str>) -> Result<impl Iterator<Item = (ObjectId, Object)> + use<>, PdfError> {
    let updated = ocgs
        .iter()
        .map(|(id, group)| {
            let reference = Object::Reference(*id);
            let (resolved, object) = structure.dereference(&reference)?;
            let ocg = definition(structure, object.as_dict()?.clone(), group)?;
            Ok::<_, lopdf::Error>((resolved.unwrap_or(*id), Object::Dictionary(ocg)))
        })
        .collect::<Result<Vec<_>, _>>()?;

    let root = structure.trailer.get(ROOT)?.as_reference()?;
    let mut catalog = structure.get_dictionary(root)?.clone();
    configure(structure, &mut catalog, ocgs, application)?;
    Ok(updated.into_iter().chain(iter::once((root, Object::Dictionary(catalog)))))
}

fn configure(structure: &lopdf::Document, catalog: &mut Dictionary, ocgs: &[(ObjectId, Group)], application: Option<&str>) -> Result<(), PdfError> {
    let split = ocgs.iter().filter(|(_, group)| group.print != group.view).collect::<Vec<_>>();
    let (permitted, named) = configuration_policy(structure, split.first().map(|(_, group)| group))?;
    let changed = ocgs.iter().map(|&(id, _)| id).collect::<IndexSet<_>>();
    let existing = identifiers(structure)?.collect::<Result<IndexSet<_>, _>>()?;
    let all = existing.union(&changed).copied().map(Object::Reference).collect::<Vec<_>>();
    let mut properties = properties(structure)?.cloned().unwrap_or_default();
    let mut configuration = nested(structure, &properties, &[D])?.cloned().unwrap_or_default();
    let additions = changed.difference(&existing).copied().map(Object::Reference);
    let order = listed(structure, &configuration, ORDER)?.map_or_else(|| all.clone(), |order| order.iter().cloned().chain(additions).collect());
    let usage = permitted.then(|| applications(structure, &configuration)).transpose()?.into_iter().flatten()
        .map(|usage| usage.and_then(|usage| unaffected(structure, usage, &existing, &changed)))
        .collect::<Result<Vec<_>, _>>()?.into_iter().flatten()
        .chain((!split.is_empty()).then_some([VIEW, PRINT]).into_iter().flatten().map(|event| usage_application(event, split.iter().map(|(id, _)| Object::Reference(*id)).collect())))
        .collect::<Vec<_>>();

    [(ON, Visibility::Visible), (OFF, Visibility::Hidden)].into_iter().try_for_each(|(key, visibility)| {
        let kept = listed(structure, &configuration, key)?.into_iter().flatten().filter(|item| !item.as_reference().is_ok_and(|id| changed.contains(&id))).cloned();
        let selected = ocgs.iter().filter(|(_, group)| group.view == visibility).map(|&(id, _)| Object::Reference(id));
        let states = kept.chain(selected).collect::<Vec<_>>();
        configuration.set(key, states);
        Ok::<_, lopdf::Error>(())
    })?;
    name_configuration(&mut configuration, application, named);
    configuration.set(ORDER, order);
    match usage {
        [] => drop(configuration.remove(AS)),
        usage => configuration.set(AS, usage),
    }
    properties.set(OCGS, all);
    properties.set(D, configuration);
    catalog.set(OCPROPERTIES, properties);
    Ok(())
}

fn unaffected(structure: &lopdf::Document, usage: &Dictionary, registered: &IndexSet<ObjectId>, changed: &IndexSet<ObjectId>) -> Result<Vec<Object>, lopdf::Error> {
    let mut usage = usage.clone();
    (!usage.has(OCGS) && !changed.is_subset(registered)).then(|| usage.set(OCGS, registered.iter().copied().map(Object::Reference).collect::<Vec<_>>()));
    let event = usage.get_deref(EVENT, structure)?.as_name()?;
    let categories = usage.get_deref(CATEGORY, structure)?.as_array()?;
    let controlled = |category: &Object| resolved(structure, category).and_then(Object::as_name).is_ok_and(|name| name == event && [VIEW, PRINT].contains(&name));
    match categories.iter().any(controlled) {
        false => Ok(vec![Object::Dictionary(usage)]),
        true => {
            let visible = listed(structure, &usage, OCGS)?
                .map_or_else(|| Ok(registered.clone()), |targets| targets.iter().map(Object::as_reference).collect::<Result<IndexSet<_>, _>>())?;
            let retained = visible.difference(changed).copied().map(Object::Reference).collect::<Vec<_>>();
            let categories = categories.iter().filter(|category| !controlled(category)).cloned().collect::<Vec<_>>();
            let others = (!categories.is_empty()).then(|| {
                let mut kept = usage.clone();
                kept.set(CATEGORY, categories);
                Object::Dictionary(kept)
            });
            let scoped = (!retained.is_empty()).then(|| {
                let mut kept = usage.clone();
                kept.set(CATEGORY, vec![Object::Name(event.to_vec())]);
                kept.set(OCGS, retained);
                Object::Dictionary(kept)
            });
            Ok(others.into_iter().chain(scoped).collect())
        }
    }
}
