use core::iter;
use std::collections::BTreeSet;

use camino::Utf8PathBuf;
use dap_types::{Breakpoint, BreakpointReason};
use itertools::Itertools as _;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_with::skip_serializing_none;

use crate::adapter::{Feature, Language};
use crate::session::Capability;
use crate::{DerangError, Retry};

// --- [MODELS] --------------------------------------------------------------------------

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum At {
    Statement {
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
    Line {
        line: u32,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Spec {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets (<string>, a text block name), which takes line alone")]
    file: String,
    #[serde(flatten)]
    at: At,
    condition: Option<String>,
    #[schemars(description = "Stop on this hit count, in the adapter's syntax (\"3\", \">=5\")")]
    hit: Option<String>,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    log: Option<String>,
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct FunctionSpec {
    name: String,
    condition: Option<String>,
    hit: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets")]
    pub(crate) file: String,
    pub(crate) line: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub(crate) enum Place {
    #[display("{_0}")]
    File(Utf8PathBuf),
    #[display("{_0}")]
    Named(String),
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
pub(crate) enum Anchor {
    #[display("{_0}:{_1}")]
    Line(Place, u32),
    #[display("{_0}")]
    Function(String),
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(crate) enum Binding {
    Pending,
    #[display("bound{}", core::fmt::from_fn(|formatter| moved.map_or(Ok(()), |line| write!(formatter, ", moved to line {line}"))))]
    Bound {
        moved: Option<u64>,
    },
    Failed,
}

#[derive(Debug, Clone)]
pub(crate) struct Placed {
    pub(crate) anchor: Anchor,
    pub(crate) condition: Option<String>,
    pub(crate) hit: Option<String>,
    pub(crate) log: Option<String>,
    pub(crate) binding: Binding = Binding::Pending,
    pub(crate) message: Option<String> = None,
    pub(crate) stops: u64 = 0,
    pub(crate) ids: BTreeSet<u64> = BTreeSet::new(),
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Registry {
    pub(crate) placed: Vec<Placed>,
    pub(crate) exceptions: Option<Vec<String>>,
}

impl Place {
    pub(crate) fn of(language: Language, given: String) -> Result<Self, DerangError> {
        match (given.starts_with('<') && given.ends_with('>'), language.profile().has(Feature::Named)) {
            (true, true) => Ok(Self::Named(given)),
            (true, false) => Err(Retry::Source { name: given, language }.into()),
            (false, _) => Ok(Self::File(given.into())),
        }
    }
}

impl Placed {
    pub(crate) fn of(language: Language, Spec { file: given, at, condition, hit, log }: Spec) -> Result<Self, DerangError> {
        let place = Place::of(language, given)?;
        let line = match (&place, at) {
            (Place::File(_) | Place::Named(_), At::Line { line }) => line,
            (Place::File(file), At::Statement { statement, near }) => {
                let source = fs_err::read_to_string(file)?;
                let numbered = iter::zip(1_u32.., source.lines().map(str::trim)).collect_vec();
                let exact = numbered.iter().filter(|(_, line)| *line == statement.trim()).map(|(number, _)| *number).collect_vec();
                let found = if exact.is_empty() { numbered.iter().filter(|(_, line)| line.contains(statement.trim())).map(|(number, _)| *number).collect_vec() } else { exact };
                match (found.as_slice(), near) {
                    ([only], _) => *only,
                    ([_, _, ..], Some(near)) => found.iter().copied().min_by_key(|line| line.abs_diff(near)).unwrap_or(near),
                    ([], _) | ([_, _, ..], None) => return Err(Retry::Statement { statement, file: file.clone(), lines: found }.into()),
                }
            }
            (Place::Named(name), At::Statement { statement: _, near: _ }) => return Err(Retry::Named { name: name.clone() }.into()),
        };
        Ok(Self { anchor: Anchor::Line(place, line), condition, hit, log, .. })
    }

    pub(crate) const fn line(&self) -> Option<(&Place, u32)> {
        match &self.anchor {
            Anchor::Line(place, line) => Some((place, *line)),
            Anchor::Function(_) => None,
        }
    }

    pub(crate) fn needs(&self) -> impl Iterator<Item = Capability> {
        let wanted = [self.line().is_none(), self.condition.is_some(), self.hit.is_some(), self.log.is_some()];
        iter::zip(wanted, [Capability::FunctionBreakpoints, Capability::Conditions, Capability::HitCounts, Capability::Logpoints]).filter_map(|(wanted, capability)| wanted.then_some(capability))
    }

    pub(crate) fn bind(&mut self, answer: Breakpoint) {
        self.ids.extend(answer.id);
        let line = self.line().map(|(_, line)| u64::from(line));
        self.binding = match (answer.verified, answer.reason, &self.binding) {
            (false, _, Binding::Bound { moved: _ }) => return,
            (true, _, Binding::Pending | Binding::Bound { moved: _ } | Binding::Failed) => Binding::Bound { moved: answer.line.filter(|bound| line.is_some_and(|line| *bound != line)) },
            (false, Some(BreakpointReason::Failed), Binding::Pending | Binding::Failed) => Binding::Failed,
            (false, Some(BreakpointReason::Pending) | None, held @ (Binding::Pending | Binding::Failed)) => held.clone(),
        };
        self.message = answer.message.or_else(|| self.message.take());
    }

    pub(crate) fn stopped(self) -> Self {
        let binding = match self.binding {
            Binding::Bound { moved } => Binding::Bound { moved },
            Binding::Pending | Binding::Failed => Binding::Bound { moved: None },
        };
        Self { binding, stops: self.stops.saturating_add(1), ..self }
    }
}

impl From<FunctionSpec> for Placed {
    fn from(FunctionSpec { name, condition, hit }: FunctionSpec) -> Self { Self { anchor: Anchor::Function(name), condition, hit, log: None, .. } }
}

impl Registry {
    pub(crate) fn of(language: Language, lines: Vec<Spec>, functions: Vec<FunctionSpec>, exceptions: Option<Vec<String>>) -> Result<Self, DerangError> {
        let lines = lines.into_iter().map(|spec| Placed::of(language, spec)).collect::<Result<Vec<_>, _>>()?;
        Ok(Self { placed: iter::chain(lines, functions.into_iter().map(Placed::from)).collect(), exceptions })
    }

    #[must_use]
    pub(crate) fn reset(self) -> Self { Self { placed: self.placed.into_iter().map(|placed| Placed { binding: Binding::Pending, ids: BTreeSet::new(), ..placed }).collect(), ..self } }

    #[must_use]
    pub(crate) fn edited(self, clear: bool, removed: &[Anchor], added: Vec<Placed>, functions: Option<Vec<Placed>>, exceptions: Option<Vec<String>>) -> Self {
        let kept = if clear { Self::default() } else { self };
        let replacing = functions.is_some();
        let fresh = |placed: &Placed| match &placed.anchor {
            Anchor::Line(_, _) => !removed.contains(&placed.anchor) && !added.iter().any(|new| new.anchor == placed.anchor),
            Anchor::Function(_) => !replacing,
        };
        let placed = kept.placed.into_iter().filter(fresh).collect_vec();
        Self { placed: iter::chain(placed, added).chain(functions.into_iter().flatten()).collect(), exceptions: exceptions.or(kept.exceptions) }
    }

    pub(crate) fn files(&self) -> Vec<Utf8PathBuf> {
        let files = self.places().into_iter().filter_map(|place| match place {
            Place::File(file) => Some(file),
            Place::Named(_) => None,
        });
        files.collect()
    }

    pub(crate) fn places(&self) -> Vec<Place> { self.placed.iter().filter_map(Placed::line).map(|(place, _)| place.clone()).unique().collect() }
}
