use core::borrow::Borrow;
use core::iter;
use std::collections::HashMap;

use hayro_syntax::object::dict::keys::{AS, BASE_STATE, D, FORM, NAME, OC, OCG, OCGS, OCPROPERTIES, OFF, ON, ORDER, PRINT, PROPERTIES, ROOT, SUBTYPE, TYPE, UNCHANGED, USAGE, VERSION, VIEW, XOBJECT};
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use krilla::configure::{Archival, PdfVersion};
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use nonempty_collections::{IntoIteratorExt as _, IntoNonEmptyIterator, NEVec, NonEmptyIterator as _};
use pdf_oxide::compliance::PdfUaLevel;
use rasm_drawing::Visibility;

use super::{CATEGORY, CONFIGS, EVENT, Event, Group, applications, configuration, entries, identifiers, properties};
use crate::conformance::{self, Standard};
use crate::objects::{array, decoded, entry, listed, nested, place, resolved, resources, streams};
use crate::{Document, PdfError, Refusal};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROUPS]

pub fn add(document: &Document, groups: impl IntoIterator<Item = Group>) -> Result<(Document, Vec<ObjectId>), PdfError> {
    match groups.try_into_nonempty_iter() {
        None => Ok((document.clone(), Vec::new())),
        Some(requested) => document.revise(|prior, delta| register(prior, delta, requested).map(Vec::from)),
    }
}

pub(crate) fn register(prior: &lopdf::Document, delta: &mut lopdf::Document, groups: impl IntoNonEmptyIterator<Item = Group>) -> Result<NEVec<ObjectId>, PdfError> {
    conformance::declared(prior)?.try_for_each(|standard| match standard? {
        Standard::Archival(Archival::A1_A | Archival::A1_B) => Err(pdf_oxide::Error::InvalidOperation("PDF/A-1 forbids optional content".into()).into()),
        Standard::Press(level) if !level.allows_layers() => Err(PdfError::Press(level)),
        Standard::Archival(_) | Standard::Press(_) | Standard::Accessibility(_) => Ok::<_, PdfError>(()),
    })?;
    let added = groups.into_nonempty_iter().map(|group| insert(delta, group)).collect::<Result<NEVec<_>, _>>()?;
    let (root, mut catalog) = configure(prior, added.as_ref(), None)?;
    (delta.version.as_str() < "1.5").then(|| catalog.set(VERSION, "1.5"));
    delta.set_object(root, catalog);
    Ok(added.into_nonempty_iter().map(|(id, _)| id).collect())
}

fn insert(target: &mut lopdf::Document, group: Group) -> Result<(ObjectId, Group), lopdf::Error> {
    let fields = definition(target, dictionary! { TYPE => Object::Name(OCG.to_vec()) }, &group)?;
    target.try_add_object(fields).map(|id| (id, group))
}

pub fn set<I>(document: &Document, application: &str, groups: I) -> Result<Document, PdfError>
where I: IntoIterator<Item: Borrow<(ObjectId, Group)>> {
    let changed = match groups.try_into_nonempty_iter() {
        None => Vec::new(),
        Some(requested) => {
            let held = entries(document.structure()?)?.into_iter().collect::<IndexMap<_, _>>();
            let choices = requested
                .into_iter()
                .map(|requested| {
                    let (id, group) = requested.borrow();
                    held.contains_key(id).then(|| (*id, group.clone())).ok_or(PdfError::Group(*id))
                })
                .collect::<Result<IndexMap<_, _>, _>>()?;
            choices.into_iter().filter(|(id, group)| held.get(id) != Some(group)).collect()
        }
    };
    match &changed {
        deref!([]) => Ok(document.clone()),
        edits => document.update(|prior, delta| {
            edits.iter().try_for_each(|(id, group)| {
                let reference = Object::Reference(*id);
                let (resolved, object) = prior.dereference(&reference)?;
                delta.set_object(resolved.unwrap_or(*id), definition(prior, object.as_dict()?.clone(), group)?);
                Ok::<_, lopdf::Error>(())
            })?;
            let (root, catalog) = configure(prior, edits, Some(application))?;
            delta.set_object(root, catalog);
            Ok(())
        }),
    }
}

fn definition(structure: &lopdf::Document, mut ocg: Dictionary, group: &Group) -> Result<Dictionary, lopdf::Error> {
    let subdictionary = |parent: &Dictionary, key: &[u8]| nested(structure, parent, &[key]).map(|found| found.cloned().unwrap_or_default());
    let mut usage = subdictionary(&ocg, USAGE)?;
    [(Event::Print, group.print), (Event::View, group.view)].into_iter().try_for_each(|(event, visibility)| {
        let [category, key] = event.keys();
        let mut stated = subdictionary(&usage, category)?;
        stated.set(key, Object::Name(state_name(visibility).to_vec()));
        usage.set(category, stated);
        Ok::<_, lopdf::Error>(())
    })?;
    ocg.set(NAME, text_string(&group.name));
    ocg.set(USAGE, usage);
    Ok(ocg)
}

// --- [CONFIGURATION]

pub(super) fn save(document: &Document, selected: usize, name: &str, visibility: impl Fn(ObjectId) -> Option<Visibility>) -> Result<Document, PdfError> {
    (!name.trim().is_empty()).ok_or_else(|| pdf_oxide::Error::InvalidOperation("an optional content configuration needs a name".to_owned()))?;
    let prior = document.structure()?;
    let root = prior.trailer.get(ROOT)?.as_reference()?;
    let mut catalog = prior.get_dictionary(root)?.clone();
    let mut properties = properties(prior)?.ok_or(lopdf::Error::ObjectIdMismatch)?.clone();
    let default = configuration(prior, &properties, 0)?;
    let name_of = |config| decoded(prior, config, NAME, decode_text_string);
    (default.map(name_of).transpose()?.flatten().as_deref() != Some(name))
        .ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("the default optional content configuration already uses {name:?}")))?;
    let mut active = configuration(prior, &properties, selected)?.cloned().unwrap_or_default();
    active.set(NAME, text_string(name));
    identifiers(prior)?.process_results(|groups| states(&mut active, groups, Some(Visibility::Visible), visibility))?;
    let preserved = applications(prior, &active)?
        .map(|rule| {
            let rule = rule?;
            Ok::<_, lopdf::Error>((rule.get_deref(EVENT, prior)?.as_name()? != VIEW).then(|| Object::Dictionary(rule.clone())))
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    place(&mut active, AS, (!preserved.is_empty()).then_some(Object::Array(preserved)));
    let mut alternatives = array(prior, &properties, CONFIGS)?.to_vec();
    let matching = alternatives
        .iter()
        .enumerate()
        .map(|(index, item)| {
            let existing = name_of(resolved(prior, item)?.as_dict()?)?;
            Ok::<_, lopdf::Error>((existing.as_deref() == Some(name)).then_some(index))
        })
        .filter_map(Result::transpose)
        .process_results(|indices| indices.at_most_one().map_err(|matches| pdf_oxide::Error::InvalidOperation(format!("{} optional content configurations use {name:?}", matches.count()))))??;
    match matching {
        None => alternatives.push(Object::Dictionary(active)),
        Some(index) => alternatives[index] = Object::Dictionary(active),
    }
    properties.set(CONFIGS, alternatives);
    catalog.set(OCPROPERTIES, properties);
    document.update(|_, delta| {
        delta.set_object(root, catalog);
        Ok(())
    })
}

const fn state_name(visibility: Visibility) -> &'static [u8] {
    match visibility {
        Visibility::Visible => ON,
        Visibility::Hidden => OFF,
    }
}

pub(super) fn states(config: &mut Dictionary, groups: impl Iterator<Item = ObjectId>, base: Option<Visibility>, visibility: impl Fn(ObjectId) -> Option<Visibility>) {
    let stated = groups.filter_map(|id| Some((visibility(id).or(base)?, Object::Reference(id))));
    let (on, off): (Vec<_>, Vec<_>) = stated.partition_map(|(state, group)| match state {
        Visibility::Visible => Either::Left(group),
        Visibility::Hidden => Either::Right(group),
    });
    config.set(BASE_STATE, Object::Name(base.map_or(UNCHANGED, state_name).to_vec()));
    config.set(ON, on);
    config.set(OFF, off);
}

pub(super) fn configuration_policy(structure: &lopdf::Document, split: Option<&Group>) -> Result<(bool, bool), PdfError> {
    let (permitted, named) = conformance::declared(structure)?.try_fold((true, false), |(permitted, named), standard| {
        Ok::<_, PdfError>(match standard? {
            Standard::Archival(level) => (permitted && level.max() >= PdfVersion::Pdf20, true),
            Standard::Accessibility(PdfUaLevel::Ua1 | PdfUaLevel::Ua2) => (false, named),
            Standard::Press(_) => (false, true),
        })
    })?;
    split.filter(|_| !permitted).map_or(Ok((permitted, named)), |group| Err(PdfError::Named { name: group.name.clone(), refusal: Refusal::Usage }))
}

fn configure(structure: &lopdf::Document, ocgs: &[(ObjectId, Group)], application: Option<&str>) -> Result<(ObjectId, Dictionary), PdfError> {
    let root = structure.trailer.get(ROOT)?.as_reference()?;
    let mut catalog = structure.get_dictionary(root)?.clone();
    let split = ocgs.iter().filter(|(_, group)| group.print != group.view).collect::<Vec<_>>();
    let (permitted, named) = configuration_policy(structure, split.first().map(|(_, group)| group))?;
    let changed = ocgs.iter().map(|&(id, _)| id).collect::<IndexSet<_>>();
    let existing = identifiers(structure)?.collect::<Result<IndexSet<_>, _>>()?;
    let all = existing.union(&changed).copied().map(Object::Reference).collect::<Vec<_>>();
    let mut properties = properties(structure)?.cloned().unwrap_or_default();
    let mut configuration = nested(structure, &properties, &[D])?.cloned().unwrap_or_default();
    let additions = changed.difference(&existing).copied().map(Object::Reference);
    let order = listed(structure, &configuration, ORDER)?.map_or_else(|| all.clone(), |order| order.iter().cloned().chain(additions).collect());
    let automatic = (!split.is_empty()).then_some([VIEW, PRINT]).into_iter().flatten().map(|event| {
        let groups = split.iter().map(|(id, _)| Object::Reference(*id)).collect::<Vec<_>>();
        Object::from(dictionary! { EVENT => Object::Name(event.to_vec()), CATEGORY => vec![Object::Name(event.to_vec())], OCGS => groups })
    });
    let usage = permitted
        .then(|| applications(structure, &configuration))
        .transpose()?
        .into_iter()
        .flatten()
        .map(|usage| unaffected(structure, usage?, &existing, &changed))
        .process_results(|rules| rules.flatten().chain(automatic).collect::<Vec<_>>())?;

    [Visibility::Visible, Visibility::Hidden].into_iter().try_for_each(|visibility| {
        let key = state_name(visibility);
        let kept = array(structure, &configuration, key)?.iter().map(Object::as_reference);
        let selected = ocgs.iter().filter(|(_, group)| group.view == visibility).map(|&(id, _)| Object::Reference(id));
        let states = kept.process_results(|ids| ids.filter(|id| !changed.contains(id)).map(Object::Reference).chain(selected).collect::<Vec<_>>())?;
        configuration.set(key, states);
        Ok::<_, lopdf::Error>(())
    })?;
    application.or(named.then_some("Default")).into_iter().for_each(|name| {
        configuration.as_hashmap_mut().entry(NAME.to_vec()).or_insert_with(|| text_string(name));
    });
    configuration.set(ORDER, order);
    place(&mut configuration, AS, (!usage.is_empty()).then_some(Object::Array(usage)));
    properties.set(OCGS, all);
    properties.set(D, configuration);
    catalog.set(OCPROPERTIES, properties);
    Ok((root, catalog))
}

fn unaffected(structure: &lopdf::Document, usage: &Dictionary, registered: &IndexSet<ObjectId>, changed: &IndexSet<ObjectId>) -> Result<Vec<Object>, lopdf::Error> {
    let mut usage = usage.clone();
    (entry(structure, &usage, OCGS)?.is_none() && !changed.is_subset(registered)).then(|| usage.set(OCGS, registered.iter().copied().map(Object::Reference).collect::<Vec<_>>()));
    let event = usage.get_deref(EVENT, structure)?.as_name()?;
    let categories = usage.get_deref(CATEGORY, structure)?.as_array()?;
    let others = categories
        .iter()
        .map(|category| {
            let name = resolved(structure, category)?.as_name()?;
            Ok::<_, lopdf::Error>((name != event).then(|| category.clone()))
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    match event {
        VIEW | PRINT if others.len() < categories.len() => {
            let visible = listed(structure, &usage, OCGS)?.map_or_else(|| Ok(registered.clone()), |targets| targets.iter().map(Object::as_reference).collect::<Result<IndexSet<_>, _>>())?;
            let retained = visible.difference(changed).copied().map(Object::Reference).collect::<Vec<_>>();
            let unmodified = (!others.is_empty()).then(|| {
                let mut kept = usage.clone();
                kept.set(CATEGORY, others);
                Object::Dictionary(kept)
            });
            let scoped = (!retained.is_empty()).then(|| {
                let mut kept = usage.clone();
                kept.set(CATEGORY, vec![Object::Name(event.to_vec())]);
                kept.set(OCGS, retained);
                Object::Dictionary(kept)
            });
            Ok(unmodified.into_iter().chain(scoped).collect())
        }
        _ => Ok(vec![Object::Dictionary(usage)]),
    }
}

// --- [PAGE_CONTENT]

pub(crate) fn bind(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: &[Vec<(Group, usize)>], application: Option<&str>) -> Result<(), PdfError> {
    let mut registered = IndexSet::new();
    let bindings = pages
        .iter()
        .map(|groups| {
            let mut counts = HashMap::new();
            groups
                .iter()
                .filter_map(|(group, forms)| {
                    let count = counts.entry(group).or_insert(0_usize);
                    *count += 1;
                    let (index, _) = registered.insert_full((group, *count));
                    (*forms > 0).then_some((index, *forms))
                })
                .collect::<Vec<_>>()
        })
        .collect::<Vec<_>>();
    let ocgs = registered.into_iter().map(|(group, _)| insert(structure, group.clone())).collect::<Result<Vec<_>, _>>()?;
    let (root, catalog) = configure(structure, &ocgs, application)?;
    structure.set_object(root, catalog);

    iter::zip(sheets, bindings).filter(|(_, layers)| !layers.is_empty()).try_for_each(|(&page, layers)| {
        let bound = layers
            .into_iter()
            .map(|(index, forms)| {
                let id = ocgs[index].0;
                (format!("oc{}", id.0).into_bytes(), id, forms)
            })
            .collect::<Vec<_>>();
        let mut pending = bound.iter().flat_map(|(name, _, count)| iter::repeat_n(name, *count));
        let content = streams::joined(structure, page)?.unwrap_or_default();
        let figures = resources(structure, page)?.map(|resources| nested(structure, resources, &[XOBJECT])).transpose()?.flatten();
        let mismatch = || pdf_oxide::Error::InvalidOperation(format!("form placements on page {} {} R disagree with its drawing layers", page.0, page.1));
        let operations = Content::decode_iter(&content)
            .map(|operation| {
                let operation = operation?;
                let label = form_invocation(structure, figures, &operation)?.then(|| pending.next().ok_or_else(mismatch)).transpose()?;
                Ok::<_, PdfError>(match label {
                    Some(name) => Either::Left([Operation::new("BDC", vec![Object::Name(OC.to_vec()), Object::Name(name.clone())]), operation, Operation::new("EMC", Vec::new())].into_iter()),
                    None => Either::Right(iter::once(operation)),
                })
            })
            .process_results(|operations| operations.flatten().collect::<Vec<_>>())?;
        pending.next().is_none().ok_or_else(mismatch)?;
        structure.change_page_content(page, Content { operations }.encode()?)?;
        let properties = structure.get_or_create_resources(page)?.as_dict_mut()?.as_hashmap_mut().entry(PROPERTIES.to_vec()).or_insert_with(|| Object::Dictionary(Dictionary::new())).as_dict_mut()?;
        properties.as_hashmap_mut().extend(bound.into_iter().map(|(name, id, _)| (name, Object::Reference(id))));
        Ok(())
    })
}

fn form_invocation(structure: &lopdf::Document, figures: Option<&Dictionary>, operation: &Operation) -> Result<bool, lopdf::Error> {
    match &operation.operands {
        deref!([Object::Name(resource)]) if operation.operator == "Do" => {
            let form = figures.ok_or(lopdf::Error::ObjectIdMismatch)?.get_deref(resource, structure)?.as_stream()?;
            Ok(form.dict.get_deref(SUBTYPE, structure)?.as_name()? == FORM)
        }
        _ => Ok(false),
    }
}
