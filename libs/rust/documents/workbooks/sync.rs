use core::hash::Hash;

use imbl::{HashMap, HashSet};
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use serde::de::Error;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use uuid::Uuid;

use crate::{Changes, Edit, FieldId, ModelError, Record, RecordId, SheetId, Workspace};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHANGES]

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Departure {
    Leave,
    Delete,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refresh<C> {
    Partial { previous: Option<C>, position: C },
    Complete { previous: Option<C>, position: C, absent: Departure },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change<K> {
    Merge { key: K, record: Record },
    Depart { key: K, action: Departure },
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum RefreshError {
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error("refresh does not follow the current position of source {0}")]
    Position(Uuid),
    #[error("source repeats the key from update {first} in update {row}")]
    DuplicateKey { first: usize, row: usize },
    #[error("record {0} is already assigned")]
    Claimed(RecordId),
    #[error("source cannot write field {0}")]
    Field(FieldId),
    #[error("source expects sheet {expected}, got {found}")]
    Sheet { expected: SheetId, found: SheetId },
}

// --- [MEMBERSHIP]

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Member {
    Present(RecordId),
    Left(RecordId),
}

impl Member {
    #[must_use]
    pub const fn record(self) -> RecordId {
        match self {
            Self::Present(record) | Self::Left(record) => record,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Membership<K: Clone + Eq + Hash> {
    keys: HashMap<K, Member>,
    records: HashSet<RecordId>,
}

impl<K: Clone + Eq + Hash> Default for Membership<K> {
    fn default() -> Self { Self { keys: HashMap::new(), records: HashSet::new() } }
}

impl<K: Clone + Eq + Hash> Membership<K> {
    fn depart(&mut self, draft: &mut Edit<'_>, key: &K, sheet: SheetId, action: Departure, assign: &mut impl FnMut(RecordId, bool) -> Result<(), RefreshError>) -> Result<(), RefreshError> {
        match (self.keys.get(key).copied(), action) {
            (Some(Member::Present(id)), Departure::Leave) => {
                assign(id, false)?;
                _ = self.keys.insert(key.clone(), Member::Left(id));
            }
            (Some(Member::Present(id) | Member::Left(id)), Departure::Delete) => {
                assign(id, false)?;
                match draft.record(id) {
                    Ok(record) if record.sheet == sheet => draft.remove(id),
                    Ok(record) => Err(ModelError::WrongSheet { record: id, sheet, actual: record.sheet }),
                    Err(ModelError::MissingRecord(_)) => Ok(()),
                    Err(error) => Err(error),
                }?;
                _ = (self.keys.remove(key), self.records.remove(&id));
            }
            (Some(Member::Left(_)), Departure::Leave) | (None, Departure::Delete | Departure::Leave) => (),
        }
        Ok(())
    }
}

impl<K: Clone + Eq + Hash + Serialize> Serialize for Membership<K> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        serializer.collect_seq(self.keys.iter().sorted_unstable_by_key(|(_, member)| member.record()))
    }
}

impl<'de, K: Clone + Eq + Hash + Deserialize<'de>> Deserialize<'de> for Membership<K> {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where D: Deserializer<'de> {
        let entries = Vec::<(K, Member)>::deserialize(deserializer)?;
        let mut members = Self::default();
        entries
            .into_iter()
            .try_for_each(|(key, member)| {
                (members.keys.insert(key, member).is_none() && members.records.insert(member.record()).is_none()).ok_or_else(|| Error::custom("source has an unpaired record identity"))
            })
            .map(|()| members)
    }
}

// --- [REFRESH]

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Source<K: Clone + Eq + Hash, C> {
    id: Uuid,
    sheet: SheetId,
    fields: IndexSet<FieldId>,
    checkpoint: Option<(Uuid, C)>,
    members: Membership<K>,
}

impl<K: Clone + Eq + Hash, C> Source<K, C> {
    pub fn new(id: Uuid, sheet: SheetId, fields: impl IntoIterator<Item = FieldId>) -> Self {
        Self { id, sheet, fields: fields.into_iter().collect(), checkpoint: None, members: Membership::default() }
    }

    pub const fn id(&self) -> Uuid { self.id }

    pub const fn sheet(&self) -> SheetId { self.sheet }

    pub fn fields(&self) -> impl ExactSizeIterator<Item = FieldId> + '_ { self.fields.iter().copied() }

    pub fn position(&self) -> Option<&C> { self.checkpoint.as_ref().map(|(_, position)| position) }

    pub fn member(&self, key: &K) -> Option<Member> { self.members.keys.get(key).copied() }

    pub fn members(&self) -> impl ExactSizeIterator<Item = (&K, Member)> { self.members.keys.iter().map(|(key, &member)| (key, member)) }

    pub fn refresh<E>(
        &mut self,
        workspace: &mut Workspace,
        refresh: Refresh<C>,
        incoming: impl IntoIterator<Item = Result<Change<K>, E>>,
        mut allocate: impl FnMut(&K) -> RecordId,
    ) -> Result<Changes, E>
    where
        C: Eq,
        E: From<RefreshError> + From<ModelError>,
    {
        let (previous, position, absent) = match refresh {
            Refresh::Partial { previous, position } => (previous, position, None),
            Refresh::Complete { previous, position, absent } => (previous, position, Some(absent)),
        };
        let revision = self.checkpoint.as_ref().map(|(revision, _)| revision);
        (revision == workspace.state.sources.get(&self.id) && self.position() == previous.as_ref() && previous.as_ref() != Some(&position)).ok_or(RefreshError::Position(self.id))?;
        let sheet = workspace.sheet(self.sheet)?;
        self.fields.iter().try_for_each(|&field| {
            let definition = sheet.fields.get(&field).ok_or(ModelError::WrongField { sheet: self.sheet, field })?;
            (!definition.kind.computed()).ok_or(ModelError::Field { field, reason: crate::FieldViolation::Computed })
        })?;
        let mut staged = self.members.clone();
        let owners = workspace.state.members.clone();
        let mut pending = IndexMap::new();
        let mut assign = |id, present| {
            let owner = owners.get(&id);
            owner.is_none_or(|&owner| owner == self.id).ok_or(RefreshError::Claimed(id))?;
            _ = match (owner, present) {
                (Some(_), true) | (None, false) => pending.swap_remove(&id),
                (Some(_), false) | (None, true) => pending.insert(id, present),
            };
            Ok::<_, RefreshError>(())
        };
        let mut changes = workspace.try_edit(|draft| {
            let mut seen = absent.map(|_| IndexMap::new());
            let mut deleted = IndexMap::new();
            incoming.into_iter().enumerate().try_for_each(|(row, change)| {
                let change = change?;
                let incoming_key = match &change {
                    Change::Merge { key, .. } | Change::Depart { key, .. } => key,
                };
                match seen.as_mut().and_then(|keys| keys.insert(incoming_key.clone(), row)) {
                    Some(first) => Err(RefreshError::DuplicateKey { first, row }),
                    None => Ok(()),
                }?;
                match change {
                    Change::Merge { key, record } => {
                        _ = deleted.swap_remove(&key);
                        assign(self.merge(draft, &mut staged, key, record, &mut allocate)?, true)?;
                    }
                    Change::Depart { key, action: Departure::Delete } if staged.keys.contains_key(&key) => {
                        deleted.entry(key).or_insert(row);
                    }
                    Change::Depart { action: Departure::Delete, .. } => (),
                    Change::Depart { key, action: Departure::Leave } => staged.depart(draft, &key, self.sheet, Departure::Leave, &mut assign)?,
                }
                Ok::<(), E>(())
            })?;
            let mut depart = |key: &K, action| staged.depart(draft, key, self.sheet, action, &mut assign).map_err(E::from);
            deleted.into_iter().sorted_unstable_by_key(|&(_, row)| row).try_for_each(|(key, _)| depart(&key, Departure::Delete))?;
            let missing = |(key, member)| match member {
                Member::Present(id) => Some((id, key)),
                Member::Left(_) => None,
            };
            absent.zip(seen).into_iter().try_for_each(|(action, seen)| {
                self.members().filter_map(missing).filter(|&(_, key)| !seen.contains_key(key)).sorted_unstable_by_key(|&(id, _)| id).try_for_each(|(_, key)| depart(key, action))
            })?;
            Ok::<(), E>(())
        })?;
        changes.members.extend(pending.into_iter().map(|(id, present)| {
            _ = match present.then_some(self.id) {
                Some(owner) => workspace.state.members.insert(id, owner),
                None => workspace.state.members.remove(&id),
            };
            id
        }));
        _ = workspace.state.sources.insert(self.id, changes.after);
        self.members = staged;
        self.checkpoint = Some((changes.after, position));
        Ok(changes)
    }

    fn merge(&self, draft: &mut Edit<'_>, staged: &mut Membership<K>, key: K, record: Record, allocate: &mut impl FnMut(&K) -> RecordId) -> Result<RecordId, RefreshError> {
        (record.sheet == self.sheet).ok_or(RefreshError::Sheet { expected: self.sheet, found: record.sheet })?;
        record.fields().try_for_each(|field| self.fields.contains(&field).ok_or(RefreshError::Field(field)))?;
        let member = staged.keys.get(&key).copied();
        let id = match member {
            Some(member) => member.record(),
            None => {
                let id = allocate(&key);
                (draft.find(id).is_none() && staged.records.insert(id).is_none()).ok_or(RefreshError::Claimed(id))?;
                id
            }
        };
        draft.merge(id, record)?;
        _ = (!matches!(member, Some(Member::Present(_)))).then(|| staged.keys.insert(key, Member::Present(id)));
        Ok(id)
    }
}
