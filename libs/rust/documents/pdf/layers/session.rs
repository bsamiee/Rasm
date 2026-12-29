use core::iter;
use std::collections::{HashMap, HashSet};

use hayro_syntax::object::dict::keys::{AS, D, INTENT, OCPROPERTIES, OFF, ON, ORDER, ROOT};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object};
use pdf_oxide::annotations::LinkAction;
use pdf_oxide::object::ObjectRef;
use pdf_oxide::optional_content::{OcConfig, OcProperties};
use rasm_drawing::Visibility;

use super::catalog::{self, save};
use super::membership::Membership;
use super::{ALL_INTENTS, Event, RADIO_GROUPS, configuration, identifiers, initial, properties, shares_intent, usage_groups};
use crate::objects::{entry, graph, place};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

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
                (id, state.filter(|_| shares_intent(&configuration.intent, &group.intents)).unwrap_or(Visibility::Visible))
            })
            .collect();
        self.apply(index, configuration, Event::View, &mut state)?;
        self.state = state;
        self.selected = index;
        Ok(())
    }

    fn config(&self, index: usize) -> Result<&OcConfig, PdfError> {
        iter::once(&self.inventory.default_config)
            .chain(&self.inventory.configs)
            .nth(index)
            .ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("optional content configuration {index} is outside {} configurations", 1 + self.inventory.configs.len())).into())
    }

    fn participants(&self, config: &OcConfig) -> impl Iterator<Item = ObjectRef> {
        self.inventory.groups.iter().filter(move |group| shares_intent(&config.intent, &group.intents)).map(|group| group.id)
    }

    fn apply(&self, index: usize, config: &OcConfig, event: Event, state: &mut HashMap<ObjectRef, Visibility>) -> Result<(), PdfError> {
        let structure = self.document.structure()?;
        let properties = properties(structure)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
        let applied = configuration(structure, properties, index)?.map(|configuration| usage_groups(structure, configuration)).transpose()?.unwrap_or_default();
        applied.get(&event).into_iter().try_for_each(|targets| {
            self.participants(config).try_for_each(|group| {
                let id = (group.id, group.r#gen);
                let usage = event.visibility(structure, id, structure.get_dictionary(id)?, targets.as_ref())?;
                state.extend(usage.map(|visibility| (group, visibility)));
                Ok(())
            })
        })
    }

    // --- [VISIBILITY]

    #[must_use]
    pub fn visibility(&self, group: ObjectRef) -> Option<Visibility> { self.state.get(&group).copied() }

    pub fn show(&mut self, group: ObjectRef, shown: Visibility) -> Result<(), PdfError> {
        let config = self.config(self.selected)?;
        let changes = self.changes(&config.rb_groups, &config.locked, [Ok((group, |_| shown))])?;
        self.state.extend(changes);
        Ok(())
    }

    pub fn action(&mut self, action: &LinkAction) -> Result<bool, PdfError> {
        match action {
            LinkAction::SetOcgState { state, preserve_rb } => {
                let config = self.config(self.selected)?;
                let radios = preserve_rb.then_some(config.rb_groups.as_slice()).unwrap_or_default();
                let edits = state.iter().map(|(operation, groups)| transition(operation).map(|apply| groups.iter().copied().zip(iter::repeat(apply))));
                let changes = self.changes(radios, &[], edits.flatten_ok())?;
                self.state.extend(changes);
                Ok(true)
            }
            _ => Ok(false),
        }
    }

    fn changes<F>(&self, radios: &[Vec<ObjectRef>], locked: &[ObjectRef], edits: impl IntoIterator<Item = Result<(ObjectRef, F), PdfError>>) -> Result<HashMap<ObjectRef, Visibility>, PdfError>
    where F: FnOnce(Visibility) -> Visibility {
        let mut pending = HashMap::new();
        edits.into_iter().try_for_each(|edit| {
            let (group, apply) = edit?;
            let before = pending.get(&group).or_else(|| self.state.get(&group)).ok_or(PdfError::Group((group.id, group.r#gen)))?;
            let after = apply(*before);
            let peers = (after == Visibility::Visible).then_some(radios).into_iter().flatten().filter(|radio| radio.contains(&group)).flatten();
            let hidden = peers.filter_map(|&peer| (peer != group).then_some((peer, Visibility::Hidden)));
            iter::once((group, after)).chain(hidden).try_for_each(|(id, target)| match pending.get(&id).or_else(|| self.state.get(&id)) {
                None => Ok(()),
                Some(&current) if current == target => Ok(()),
                Some(_) if locked.contains(&id) => Err(pdf_oxide::Error::InvalidOperation(format!("optional content group {id} is locked")).into()),
                Some(_) => {
                    pending.insert(id, target);
                    Ok::<_, PdfError>(())
                }
            })
        })?;
        Ok(pending)
    }

    // --- [OUTPUT]

    pub fn preview(&self, event: Event) -> Result<Document, PdfError> {
        let config = self.config(self.selected)?;
        let mut state = self.participants(config).filter_map(|group| Some((group, self.visibility(group)?))).collect();
        (event != Event::View).then(|| self.apply(self.selected, config, event, &mut state)).transpose()?;
        let visibility = |(id, generation)| state.get(&ObjectRef::new(id, generation)).copied();
        self.document.update(|prior, delta| {
            let root = prior.trailer.get(ROOT)?.as_reference()?;
            let mut root_catalog = prior.get_dictionary(root)?.clone();
            let mut properties = properties(prior)?.ok_or(lopdf::Error::ObjectIdMismatch)?.clone();
            let selected = configuration(prior, &properties, self.selected)?;
            let mut active = configuration(prior, &properties, 0)?.cloned().unwrap_or_default();
            place(&mut active, INTENT, selected.and_then(|settings| settings.as_hashmap().get(INTENT)).cloned());
            let groups = identifiers(prior)?.collect::<Result<Vec<_>, _>>()?;
            let anchor = groups.iter().copied().find(|&id| visibility(id).is_some());
            catalog::states(&mut active, groups.iter().copied(), Some(Visibility::Visible), visibility);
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
    }

    pub fn save_as(&self, name: &str) -> Result<Document, PdfError> { save(self.document, self.selected, name, |(id, generation)| self.visibility(ObjectRef::new(id, generation))) }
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
