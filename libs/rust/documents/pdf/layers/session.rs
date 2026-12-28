use core::iter;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

use hayro_syntax::object::dict::keys::ORDER;
use pdf_oxide::object::ObjectRef;
use pdf_oxide::optional_content::{OcConfig, OcProperties};
use rasm_drawing::Visibility;

use super::{Event, RADIO_GROUPS, configuration, project, properties, usage_groups, usage_visibility, visibility};
use crate::objects::entry;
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
        document.engine()?.optional_content()?.map(|mut inventory| {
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
        }).transpose()
    }

    pub fn select(&mut self, index: usize) -> Result<(), PdfError> {
        let configuration = self.config(index)?;
        let on = configuration.on.iter().copied().collect::<HashSet<_>>();
        let off = configuration.off.iter().copied().collect::<HashSet<_>>();
        let mut state = self.inventory.groups.iter().map(|group| {
            let id = group.id;
            let hidden = match configuration.base_state.as_str() {
                "OFF" => !on.contains(&id),
                "Unchanged" => !on.contains(&id) && self.state.get(&id) == Some(&Visibility::Hidden),
                _ => false,
            };
            (id, visibility(participates(configuration, &group.intents) && (hidden || off.contains(&id))))
        }).collect();
        self.apply(index, Event::View, &mut state)?;
        self.state = state;
        self.selected = index;
        Ok(())
    }

    #[must_use]
    pub fn visibility(&self, group: ObjectRef) -> Option<Visibility> { self.state.get(&group).copied() }

    pub fn show(&mut self, group: ObjectRef, shown: Visibility) -> Result<(), PdfError> {
        let current = self.visibility(group).ok_or(PdfError::Group((group.id, group.r#gen)))?;
        match shown {
            same if same == current => Ok(()),
            shown => {
                let config = self.config(self.selected)?;
                let peers = (shown == Visibility::Visible).then_some(&config.rb_groups).into_iter().flatten()
                    .filter(|peers| peers.contains(&group))
                    .flatten()
                    .copied()
                    .filter(|&peer| peer != group && self.state.get(&peer) == Some(&Visibility::Visible))
                    .collect::<Vec<_>>();
                let locked = iter::once(group).chain(peers.iter().copied()).find(|id| config.locked.contains(id));
                locked.map_or(Ok(()), |id| Err(pdf_oxide::Error::InvalidOperation(format!("optional content group {id} is locked"))))?;
                self.state.extend(peers.into_iter().map(|peer| (peer, Visibility::Hidden)).chain(iter::once((group, shown))));
                Ok(())
            }
        }
    }

    pub fn preview(&self, event: Event) -> Result<Document, PdfError> {
        let mut state = Cow::Borrowed(&self.state);
        (event != Event::View).then(|| self.apply(self.selected, event, state.to_mut())).transpose()?;
        project(self.document, self.selected, |(id, generation)| state.get(&ObjectRef::new(id, generation)) == Some(&Visibility::Hidden))
    }

    fn config(&self, index: usize) -> Result<&OcConfig, PdfError> {
        match index {
            0 => Some(&self.inventory.default_config),
            index => self.inventory.configs.get(index - 1),
        }.ok_or_else(|| {
            pdf_oxide::Error::InvalidOperation(format!("optional content configuration {index} is outside {} configurations", 1 + self.inventory.configs.len())).into()
        })
    }

    fn apply(&self, index: usize, event: Event, state: &mut HashMap<ObjectRef, Visibility>) -> Result<(), PdfError> {
        let structure = self.document.structure()?;
        let properties = properties(structure)?.ok_or(lopdf::Error::ObjectIdMismatch)?;
        let config = self.config(index)?;
        let applied = configuration(structure, properties, index)?.map(|configuration| usage_groups(structure, configuration)).transpose()?.unwrap_or_default();
        applied.contains_key(&event).then(|| self.inventory.groups.iter().filter(|group| participates(config, &group.intents)).try_for_each(|group| {
            let id = (group.id.id, group.id.r#gen);
            let usage = usage_visibility(structure, id, structure.get_dictionary(id)?, &applied, event)?;
            usage.into_iter().for_each(|usage| { state.insert(group.id, usage); });
            Ok::<_, lopdf::Error>(())
        })).transpose()?;
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn participates(configuration: &OcConfig, intents: &[String]) -> bool {
    configuration.intent.iter().any(|intent| intent == "All" || intents.iter().any(|candidate| candidate == "All" || candidate == intent))
}
