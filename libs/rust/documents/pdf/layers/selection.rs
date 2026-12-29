use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{AS, BASE_STATE, D, INTENT, NAME, OCG, OCGS, OFF, ON, ORDER, UNCHANGED};
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use rasm_drawing::Visibility;

use super::{CONFIGS, RADIO_GROUPS, configuration, initial, intents, properties, shares_intent};
use crate::objects::{entry, listed, place, resolved, trees};

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Selection<'document> {
    pub(crate) source: &'document lopdf::Document,
    pub(crate) groups: IndexMap<ObjectId, ObjectId>,
}

impl Selection<'_> {
    // --- [CONFIGURATION]

    fn configuration(&self, raw: &Dictionary, scoped: bool) -> Result<Dictionary, lopdf::Error> {
        let mut result = self.fields(raw, &mut HashSet::new())?;
        let participants = scoped.then(|| self.scope(raw, &mut result)).transpose()?;
        let controls = result.as_hashmap_mut();
        controls.get_mut(ORDER).map(Object::as_array_mut).transpose()?.into_iter().for_each(prune);
        controls.get_mut(RADIO_GROUPS).map(Object::as_array_mut).transpose()?.into_iter().for_each(|radios| {
            radios.retain(|radio| !matches!(radio, Object::Array(deref!([]))));
        });
        let applications = controls
            .get_mut(AS)
            .map(Object::as_array_mut)
            .transpose()?
            .into_iter()
            .flat_map(|rules| rules.drain(..))
            .map(|mut rule| {
                let usage = rule.as_dict_mut()?;
                let targets = usage.as_hashmap_mut().get_mut(OCGS).map(Object::as_array_mut).transpose()?;
                let keep = match (targets, &participants) {
                    (Some(groups), Some(scope)) => {
                        groups.retain(|group| matches!(group, Object::Reference(id) if scope.contains(id)));
                        !groups.is_empty()
                    }
                    (None, Some(scope)) => {
                        usage.set(OCGS, scope.iter().copied().map(Object::Reference).collect::<Vec<_>>());
                        !scope.is_empty()
                    }
                    (targets, None) => targets.is_none_or(|groups| !groups.is_empty()),
                };
                Ok::<_, lopdf::Error>(keep.then_some(rule))
            })
            .filter_map(Result::transpose)
            .collect::<Result<Vec<_>, _>>()?;
        place(&mut result, AS, (!applications.is_empty()).then_some(Object::Array(applications)));
        Ok(result)
    }

    fn scope(&self, raw: &Dictionary, result: &mut Dictionary) -> Result<IndexSet<ObjectId>, lopdf::Error> {
        let selected = intents(self.source, raw)?;
        let participants = self
            .groups
            .iter()
            .map(|(&source, &target)| {
                let group = intents(self.source, self.source.get_dictionary(source)?)?;
                Ok::<_, lopdf::Error>(shares_intent(&selected, &group).then_some(target))
            })
            .filter_map(Result::transpose)
            .collect::<Result<IndexSet<_>, _>>()?;
        let base = entry(self.source, raw, BASE_STATE)?.map(Object::as_name).transpose()?.unwrap_or(ON);
        let [on, off] = [ON, OFF].try_map(|key| result.as_hashmap().get(key).map(Object::as_array).transpose()?.into_iter().flatten().map(Object::as_reference).collect::<Result<HashSet<_>, _>>())?;
        let states = self.groups.values().filter_map(|id| {
            let state = participants.get(id).map_or(Some(Visibility::Visible), |group| initial(group, base, &on, &off));
            state.map(|visibility| (visibility, Object::Reference(*id)))
        });
        let (visible, hidden): (Vec<_>, Vec<_>) = states.partition_map(|(state, group)| match state {
            Visibility::Visible => Either::Left(group),
            Visibility::Hidden => Either::Right(group),
        });
        result.set(ON, visible);
        result.set(OFF, hidden);
        result.set(BASE_STATE, Object::Name(UNCHANGED.to_vec()));
        result.set(INTENT, selected.into_iter().map(|name| Object::Name(name.to_vec())).collect::<Vec<_>>());
        Ok(participants)
    }

    // --- [OBJECT_REFERENCES]

    #[stacksafe::stacksafe]
    fn project(&self, item: &Object, seen: &mut HashSet<ObjectId>) -> Result<Option<Object>, lopdf::Error> {
        let (id, target) = self.source.dereference(item)?;
        id.map(|id| seen.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))).transpose()?;
        let result = match target {
            Object::Dictionary(group) if group.has_type(OCG) => Ok(id.and_then(|id| self.groups.get(&id).copied().map(Object::Reference))),
            Object::Dictionary(fields) => {
                let projected = self.fields(fields, seen)?;
                Ok(Some(Object::Dictionary(projected)))
            }
            Object::Array(values) => {
                let items = values.iter().map(|child| self.project(child, seen)).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
                Ok(Some(Object::Array(items)))
            }
            Object::Null | Object::Stream(_) => Ok(None),
            value => Ok(Some(value.clone())),
        };
        id.map(|id| seen.remove(&id));
        result
    }

    fn fields(&self, raw: &Dictionary, seen: &mut HashSet<ObjectId>) -> Result<Dictionary, lopdf::Error> {
        raw.iter().map(|(key, field)| self.project(field, seen).map(|value| value.map(|value| (key.clone(), value)))).filter_map(Result::transpose).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn combine<'source>(sources: impl Iterator<Item = Selection<'source>>, unlisted: impl IntoIterator<Item = ObjectId>, application: Option<&str>) -> Result<Option<Dictionary>, lopdf::Error> {
    let sources = sources.filter(|selection| !selection.groups.is_empty()).collect::<Vec<_>>();
    let groups = sources.iter().flat_map(|source| source.groups.values().copied()).chain(unlisted).collect::<IndexSet<_>>();
    let scoped = sources.len() > 1 || sources.first().is_some_and(|source| source.groups.len() != groups.len());
    let mut defaults = Vec::new();
    let mut alternatives = Vec::new();
    let absent = Dictionary::new();
    sources.iter().enumerate().try_for_each(|(index, selection)| {
        let source = selection.source;
        let props = properties(source)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
        let mut default = selection.configuration(configuration(source, props, 0)?.unwrap_or(&absent), scoped)?;
        (scoped && !default.has(ORDER)).then(|| default.set(ORDER, selection.groups.values().copied().map(Object::Reference).collect::<Vec<_>>()));
        defaults.push(default);
        listed(source, props, CONFIGS)?.into_iter().flatten().try_for_each(|item| {
            let raw = resolved(source, item)?.as_dict()?;
            let name = raw.get_deref(NAME, source).and_then(decode_text_string)?;
            let config = selection.configuration(raw, scoped)?;
            alternatives.push((name, (index, config)));
            Ok::<_, lopdf::Error>(())
        })
    })?;

    let mut active = match &defaults {
        deref!([]) => dictionary! { ORDER => groups.iter().copied().map(Object::Reference).collect::<Vec<_>>() },
        deref!([first, ..]) if scoped => {
            let mut merged = first.clone();
            concatenate(&mut merged, &defaults, None)?;
            merged.set(BASE_STATE, Object::Name(ON.to_vec()));
            merged
        }
        deref!([first, ..]) => first.clone(),
    };

    let mut props = dictionary! { OCGS => groups.iter().copied().map(Object::Reference).collect::<Vec<_>>() };
    application.filter(|_| !active.has(NAME)).into_iter().for_each(|name| active.set(NAME, text_string(name)));
    let reserved = active.as_hashmap().get(NAME).map(decode_text_string).transpose()?;
    let alternatives = trees::aliases(reserved, alternatives, |name, ordinal| format!("{name} ({ordinal})"))
        .map(|entry| {
            let (name, (index, mut config)) = entry?;
            scoped.then(|| concatenate(&mut config, &defaults, Some(index))).transpose()?;
            config.set(NAME, text_string(&name));
            Ok::<_, lopdf::Error>(Object::Dictionary(config))
        })
        .collect::<Result<Vec<_>, _>>()?;
    props.set(D, active);
    place(&mut props, CONFIGS, (!alternatives.is_empty()).then_some(Object::Array(alternatives)));
    Ok((!groups.is_empty()).then_some(props))
}

fn concatenate(target: &mut Dictionary, defaults: &[Dictionary], selected: Option<usize>) -> Result<(), lopdf::Error> {
    let states = selected.is_none().then_some([ON, OFF]).into_iter().flatten();
    states.chain([ORDER, RADIO_GROUPS, b"Locked", AS, INTENT]).try_for_each(|key| {
        let inherited = matches!(key, ORDER | RADIO_GROUPS);
        let supplied = target.as_hashmap().get(key);
        let fields = defaults.iter().enumerate().map(|(index, default)| {
            match selected {
                Some(active) if active == index && (supplied.is_some() || !inherited) => supplied,
                _ => default.as_hashmap().get(key),
            }
            .map(Object::as_array)
            .transpose()
        });
        let values = match key {
            INTENT =>
                fields.process_results(|fields| fields.flatten().flatten().map(Object::as_name).collect::<Result<IndexSet<_>, _>>())??.into_iter().map(|name| Object::Name(name.to_vec())).collect(),
            _ => fields.process_results(|fields| fields.flatten().flatten().cloned().collect::<Vec<_>>())?,
        };
        place(target, key, (!values.is_empty() || inherited || key == INTENT).then_some(Object::Array(values)));
        Ok(())
    })
}

#[stacksafe::stacksafe]
fn prune(items: &mut Vec<Object>) {
    items.retain_mut(|item| match item {
        Object::Array(children) => {
            prune(children);
            !matches!(children, deref!([] | [Object::String(..)]))
        }
        _ => true,
    });
}
