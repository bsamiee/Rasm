use core::iter;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

use hayro_syntax::object::dict::keys::{AS, D, INTENT, OCPROPERTIES, OFF, ON, ORDER, ROOT};
use lopdf::{Dictionary, Object};
use pdf_oxide::annotations::LinkAction;
use pdf_oxide::object::ObjectRef;
use pdf_oxide::optional_content::{OcConfig, OcProperties};
use rasm_drawing::Visibility;

use super::catalog::{self, save};
use super::membership::Membership;
use super::{ALL_INTENTS, Event, RADIO_GROUPS, configuration, identifiers, initial, properties, shares_intent, usage_groups, usage_visibility};
use crate::objects::{entry, graph, place};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

struct Changes<'session> {
    state: &'session HashMap<ObjectRef, Visibility>,
    radios: &'session [Vec<ObjectRef>],
    locked: &'session [ObjectRef],
    next: HashMap<ObjectRef, Visibility>,
}

impl Changes<'_> {
    fn assign(&mut self, group: ObjectRef, visibility: impl FnOnce(Visibility) -> Visibility) -> Result<(), PdfError> {
        let current = |id: &ObjectRef| self.next.get(id).or_else(|| self.state.get(id)).copied();
        let before = current(&group).ok_or(PdfError::Group((group.id, group.r#gen)))?;
        let after = visibility(before);
        let peers = (after == Visibility::Visible)
            .then_some(self.radios)
            .into_iter()
            .flatten()
            .filter(|radio| radio.contains(&group))
            .flatten()
            .copied()
            .filter(|&peer| peer != group && current(&peer) == Some(Visibility::Visible))
            .collect::<Vec<_>>();
        let locked = iter::once(group).filter(|_| before != after).chain(peers.iter().copied()).find(|id| self.locked.contains(id));
        locked.map_or(Ok(()), |id| Err(pdf_oxide::Error::InvalidOperation(format!("optional content group {id} is locked"))))?;
        self.next.extend(peers.into_iter().map(|peer| (peer, Visibility::Hidden)).chain(iter::once((group, after))));
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct Session<'document> {
    document: &'document Document,
    pub mut(self) inventory: OcProperties,
    pub mut(self) selected: usize,
    state: HashMap<ObjectRef, Visibility>,
}

impl<'document> Session<'document> {
    pub fn new(document: &'document Document) -> Result<Option<Self>, PdfError> {
        document
            .reader()?
            .optional_content()?
            .map(|mut inventory| {
                let structure = document.structure()?;
                let properties = properties(structure)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
                inventory.configs.iter_mut().enumerate().try_for_each(|(index, alternate)| {
                    let raw = configuration(structure, properties, index + 1)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
                    entry(structure, raw, ORDER)?.is_none().then(|| alternate.order.clone_from(&inventory.default_config.order));
                    entry(structure, raw, RADIO_GROUPS)?.is_none().then(|| alternate.rb_groups.clone_from(&inventory.default_config.rb_groups));
                    Ok::<_, lopdf::Error>(())
                })?;
                let mut session = Self { document, inventory, selected: 0, state: HashMap::new() };
                session.select(0)?;
                Ok(session)
            })
            .transpose()
    }

    // --- [CONFIGURATION]

    pub fn select(&mut self, index: usize) -> Result<(), PdfError> {
        let configuration = self.config(index)?;
        let on = configuration.on.iter().copied().collect::<HashSet<_>>();
        let off = configuration.off.iter().copied().collect::<HashSet<_>>();
        let mut state = self
            .inventory
            .groups
            .iter()
            .map(|group| {
                let id = group.id;
                let state = initial(&id, configuration.base_state.as_bytes(), &on, &off).or_else(|| self.visibility(id));
                (id, state.filter(|_| participates(configuration, &group.intents)).unwrap_or(Visibility::Visible))
            })
            .collect();
        self.apply(index, Event::View, &mut state)?;
        self.state = state;
        self.selected = index;
        Ok(())
    }

    fn config(&self, index: usize) -> Result<&OcConfig, PdfError> {
        match index {
            0 => Some(&self.inventory.default_config),
            index => self.inventory.configs.get(index - 1),
        }
        .ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("optional content configuration {index} is outside {} configurations", 1 + self.inventory.configs.len())).into())
    }

    fn apply(&self, index: usize, event: Event, state: &mut HashMap<ObjectRef, Visibility>) -> Result<(), PdfError> {
        let structure = self.document.structure()?;
        let properties = properties(structure)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
        let config = self.config(index)?;
        let applied = configuration(structure, properties, index)?.map(|configuration| usage_groups(structure, configuration)).transpose()?.unwrap_or_default();
        applied
            .contains_key(&event)
            .then(|| {
                self.inventory.groups.iter().filter(|group| participates(config, &group.intents)).try_for_each(|group| {
                    let id = (group.id.id, group.id.r#gen);
                    let usage = usage_visibility(structure, id, structure.get_dictionary(id)?, &applied, event)?;
                    usage.into_iter().for_each(|usage| {
                        state.insert(group.id, usage);
                    });
                    Ok::<_, lopdf::Error>(())
                })
            })
            .transpose()?;
        Ok(())
    }

    // --- [VISIBILITY]

    #[must_use]
    pub fn visibility(&self, group: ObjectRef) -> Option<Visibility> { self.state.get(&group).copied() }

    pub fn show(&mut self, group: ObjectRef, shown: Visibility) -> Result<(), PdfError> {
        let config = self.config(self.selected)?;
        let mut changes = Changes { state: &self.state, radios: &config.rb_groups, locked: &config.locked, next: HashMap::new() };
        changes.assign(group, |_| shown)?;
        self.state.extend(changes.next);
        Ok(())
    }

    pub fn action(&mut self, action: &LinkAction) -> Result<bool, PdfError> {
        match action {
            LinkAction::SetOcgState { state, preserve_rb } => {
                let config = self.config(self.selected)?;
                let radios = preserve_rb.then_some(config.rb_groups.as_slice()).unwrap_or_default();
                let mut changes = Changes { state: &self.state, radios, locked: &[], next: HashMap::new() };
                state.iter().try_for_each(|(operation, groups)| {
                    let transition = transition(operation)?;
                    groups.iter().copied().try_for_each(|group| changes.assign(group, transition))
                })?;
                self.state.extend(changes.next);
                Ok(true)
            }
            _ => Ok(false),
        }
    }

    // --- [OUTPUT]

    pub fn preview(&self, event: Event) -> Result<Document, PdfError> {
        let mut state = Cow::Borrowed(&self.state);
        (event != Event::View).then(|| self.apply(self.selected, event, state.to_mut())).transpose()?;
        let config = self.config(self.selected)?;
        let participants = self.inventory.groups.iter().filter(|group| participates(config, &group.intents)).map(|group| group.id).collect::<HashSet<_>>();
        let visibility = |(id, generation)| {
            let reference = ObjectRef::new(id, generation);
            participants.contains(&reference).then(|| state.get(&reference).copied()).flatten()
        };
        self.document
            .revise(|prior, delta| {
                let root = prior.trailer.get(ROOT)?.as_reference()?;
                let mut root_catalog = prior.get_dictionary(root)?.clone();
                let mut properties = properties(prior)?.ok_or(lopdf::Error::ObjectIdMismatch)?.clone();
                let selected = configuration(prior, &properties, self.selected)?;
                let mut active = configuration(prior, &properties, 0)?.cloned().unwrap_or_default();
                place(&mut active, INTENT, selected.and_then(|settings| settings.as_hashmap().get(INTENT)).cloned());
                let groups = identifiers(prior)?.collect::<Result<Vec<_>, _>>()?;
                let anchor = groups.iter().copied().find(|&id| visibility(id).is_some());
                catalog::states(&mut active, groups.iter().copied(), |id| visibility(id) == Some(Visibility::Hidden));
                active.remove(AS);
                let mut membership = Membership::new(prior, visibility, anchor.or_else(|| groups.first().copied()));
                let mut resolve = |fields: &Dictionary| membership.resolve(fields);
                prior.objects.iter().filter(|(id, _)| **id != root).try_for_each(|(&id, object)| {
                    graph::changed(object, &mut resolve)?.into_iter().for_each(|object| delta.set_object(id, object));
                    Ok::<_, PdfError>(())
                })?;
                (anchor.is_none() && !delta.objects.is_empty()).then(|| active.set(INTENT, Object::Name(ALL_INTENTS.to_vec())));
                properties.set(D, active);
                root_catalog.set(OCPROPERTIES, properties);
                delta.set_object(root, root_catalog);
                Ok(())
            })
            .map(|(projected, ())| projected)
    }

    pub fn save_as(&self, name: &str) -> Result<Document, PdfError> {
        save(self.document, self.selected, name, |(id, generation)| self.state.get(&ObjectRef::new(id, generation)) == Some(&Visibility::Hidden))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn transition(operation: &str) -> Result<fn(Visibility) -> Visibility, PdfError> {
    match operation.as_bytes() {
        ON => Ok(|_| Visibility::Visible),
        OFF => Ok(|_| Visibility::Hidden),
        b"Toggle" => Ok(|current| match current {
            Visibility::Visible => Visibility::Hidden,
            Visibility::Hidden => Visibility::Visible,
        }),
        _ => Err(pdf_oxide::Error::InvalidOperation(format!("unrecognized optional content state operation {operation:?}")).into()),
    }
}

fn participates(configuration: &OcConfig, intents: &[String]) -> bool { shares_intent(&configuration.intent, intents) }
