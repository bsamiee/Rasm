use core::iter;
use std::collections::{BTreeMap, BTreeSet};
use std::process::Stdio;

use itertools::Itertools as _;
use tempfile::{Builder, NamedTempFile};

use crate::command::{command, run};
use crate::{GitError, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Deserialize, serde::Serialize, strum::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum History {
    #[default]
    Head,
    Full,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn thin_pack(worktree: &Worktree, history: History, wanted: &[&str], known: &[String], namespace: &str) -> Result<Option<NamedTempFile>, GitError> {
    let packed = || {
        let found = (!known.is_empty())
            .then(|| run(command(&worktree.root, &["cat-file", "--batch-check=%(objectname) %(objecttype)"]), format!("{}\n", known.iter().format("\n")).as_bytes(), Stdio::piped()))
            .transpose()?
            .unwrap_or_default();
        let found = String::from_utf8_lossy(&found);
        let present: BTreeMap<_, _> = found.lines().filter_map(|line| line.split_once(' ')).filter(|(_, kind)| *kind != "missing").collect();
        let missing: BTreeSet<_> = wanted.iter().copied().filter(|sha| !present.contains_key(sha)).collect();
        let shallow = history == History::Head;
        let held = present.iter().filter(|(_, kind)| !shallow || **kind == "commit").map(|(&sha, _)| sha);
        let boundary = shallow.then(|| iter::once(worktree.head.as_str()).chain(held.clone()).map(|sha| format!("--shallow {sha}\n"))).into_iter().flatten();
        let revs: String = boundary.chain(missing.iter().map(|sha| format!("{sha}\n"))).chain(held.map(|sha| format!("^{sha}\n"))).collect();
        let file = Builder::new().prefix(&format!("{namespace}-pack-")).suffix(".pack").tempfile_in(&worktree.git_dir).map_err(GitError::io("writing the pack"))?;
        let command = command(&worktree.root, &["pack-objects", "--stdout", "--revs", "--thin", "--shallow", "--delta-base-offset", "-q"]);
        let stdout = file.reopen().map_err(GitError::io("opening the pack"))?;
        run(command, revs.as_bytes(), stdout.into()).map(|_| file)
    };
    wanted.iter().any(|sha| !known.iter().any(|held| held == *sha)).then(packed).transpose()
}
