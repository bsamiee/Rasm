use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{AS, BASE_STATE, D, INTENT, NAME, OCG, OCGS, OFF, ON, ORDER, UNCHANGED};
use indexmap::{IndexMap, IndexSet};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};

use super::{CONFIGS, RADIO_GROUPS, configuration, intents, listed, properties};
use crate::objects::{entry, place, references, resolved, trees};

// --- [VALUES] --------------------------------------------------------------------------

const LOCKED: &[u8] = b"Locked";
const CONTROLS: [&[u8]; 6] = [ON, OFF, ORDER, LOCKED, RADIO_GROUPS, AS];

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Selection<'document> {
    pub(crate) source: &'document lopdf::Document,
    pub(crate) groups: IndexMap<ObjectId, ObjectId>,
}

impl Selection<'_> {
    fn members(&self) -> Vec<Object> { self.groups.values().copied().map(Object::Reference).collect() }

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
                let items = values.iter().map(|item| self.project(item, seen)).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
                Ok(Some(Object::Array(items)))
            }
            Object::Stream(_) => Ok(None),
            value => Ok(Some(value.clone())),
        };
        id.map(|id| seen.remove(&id));
        result
    }

    fn fields(&self, raw: &Dictionary, seen: &mut HashSet<ObjectId>) -> Result<Dictionary, lopdf::Error> {
        raw.iter().map(|(key, field)| {
            self.project(field, seen).map(|value| value.map(|value| (key.clone(), value)))
        }).filter_map(Result::transpose).collect()
    }

    fn configuration(&self, raw: &Dictionary, scope: bool) -> Result<Dictionary, lopdf::Error> {
        let mut result = self.fields(raw, &mut HashSet::new())?;
        match result.as_hashmap_mut().get_mut(ORDER) {
            Some(Object::Array(order)) => prune(order),
            None if scope => result.set(ORDER, self.members()),
            _ => (),
        }
        let controls = result.as_hashmap_mut();
        match controls.get_mut(RADIO_GROUPS) {
            Some(Object::Array(radios)) => radios.retain(|radio| matches!(radio, Object::Array(groups) if groups.len() > 1)),
            _ => (),
        }
        match controls.get_mut(AS) {
            Some(Object::Array(applications)) => applications.retain_mut(|application| match application {
                Object::Dictionary(usage) => {
                    (scope && !usage.has(OCGS)).then(|| usage.set(OCGS, self.members()));
                    !matches!(usage.get(OCGS), Ok(Object::Array(groups)) if groups.is_empty())
                }
                _ => false,
            }),
            _ => (),
        }
        match scope.then(|| entry(self.source, raw, BASE_STATE)).transpose()?.flatten().map(Object::as_name).transpose()? {
            Some(UNCHANGED) => (),
            base if scope => {
                let (include, exclude) = match base {
                    Some(OFF) => (OFF, ON),
                    _ => (ON, OFF),
                };
                let excluded = listed(self.source, raw, exclude)?.into_iter().flat_map(references).collect::<HashSet<_>>();
                let visible = self.groups.iter().filter(|(group, _)| !excluded.contains(*group)).map(|(_, &id)| Object::Reference(id)).collect::<Vec<_>>();
                result.set(include, visible);
                result.set(BASE_STATE, Object::Name(UNCHANGED.to_vec()));
            }
            _ => (),
        }
        Ok(result)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[stacksafe::stacksafe]
fn prune(items: &mut Vec<Object>) {
    items.retain_mut(|item| match item {
        Object::Array(children) => {
            prune(children);
            !matches!(children.as_slice(), [] | [Object::String(..)])
        }
        _ => true,
    });
}

pub(crate) fn combine<'source>(
    sources: impl Iterator<Item = Selection<'source>>,
    unlisted: impl IntoIterator<Item = ObjectId>,
    application: Option<&str>,
) -> Result<Option<Dictionary>, lopdf::Error> {
    let sources = sources.filter(|selection| !selection.groups.is_empty()).collect::<Vec<_>>();
    let groups = sources.iter().flat_map(|source| source.groups.values().copied()).chain(unlisted).collect::<IndexSet<_>>();
    let scoped = sources.len() > 1 || sources.first().is_some_and(|source| source.groups.len() != groups.len());
    let mut defaults = Vec::new();
    let mut alternatives = Vec::new();
    let absent = Dictionary::new();
    let mut declared = IndexSet::new();
    sources.iter().enumerate().try_for_each(|(index, selection)| {
        let source = selection.source;
        let props = properties(source)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
        let raw = configuration(source, props, 0)?.unwrap_or(&absent);
        declared.extend(intents(source, raw)?);
        defaults.push(selection.configuration(raw, scoped)?);
        listed(source, props, CONFIGS)?.into_iter().flatten().try_for_each(|item| {
            let raw = resolved(source, item)?.as_dict()?;
            let name = raw.get_deref(NAME, source).and_then(decode_text_string)?;
            let mut config = selection.configuration(raw, scoped)?;
            [ORDER, RADIO_GROUPS].into_iter().filter(|key| !raw.has(key)).for_each(|key| { config.remove(key); });
            alternatives.push((name, (index, config)));
            Ok::<_, lopdf::Error>(())
        })
    })?;
    let mut active = defaults.first().cloned().unwrap_or_default();
    let mut props = dictionary! { OCGS => groups.iter().copied().map(Object::Reference).collect::<Vec<_>>() };
    match (scoped, defaults.is_empty()) {
        (true, false) => {
            concatenate(&mut active, &defaults, None);
            active.set(BASE_STATE, Object::Name(ON.to_vec()));
            active.set(INTENT, declared.into_iter().map(|intent| Object::Name(intent.to_vec())).collect::<Vec<_>>());
        }
        (_, true) => active.set(ORDER, groups.iter().copied().map(Object::Reference).collect::<Vec<_>>()),
        _ => (),
    }
    application.filter(|_| !active.has(NAME)).into_iter().for_each(|name| active.set(NAME, text_string(name)));
    let reserved = active.get(NAME).ok().map(decode_text_string).transpose()?;
    let alternatives = trees::aliases(reserved, alternatives, |name, n| format!("{name} ({n})")).map(|entry| {
        let (name, (index, mut config)) = entry?;
        scoped.then(|| concatenate(&mut config, &defaults, Some(index)));
        config.set(NAME, text_string(&name));
        Ok::<_, lopdf::Error>(Object::Dictionary(config))
    }).collect::<Result<Vec<_>, _>>()?;
    props.set(D, active);
    place(&mut props, CONFIGS, (!alternatives.is_empty()).then_some(Object::Array(alternatives)));
    Ok((!groups.is_empty()).then_some(props))
}

fn concatenate(target: &mut Dictionary, defaults: &[Dictionary], selected: Option<usize>) {
    CONTROLS.into_iter().filter(|key| selected.is_none() || !matches!(*key, ON | OFF)).for_each(|key| {
        let values = defaults.iter().enumerate().filter_map(|(index, default)| {
            let inherited = matches!(key, ORDER | RADIO_GROUPS);
            match selected == Some(index) {
                true => target.get(key).ok().or_else(|| inherited.then(|| default.get(key).ok()).flatten()),
                false => default.get(key).ok(),
            }
        }).filter_map(|field| field.as_array().ok()).flatten().cloned().collect::<Vec<_>>();
        place(target, key, (!values.is_empty() || key == ORDER).then_some(Object::Array(values)));
    });
}
