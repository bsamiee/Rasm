use core::iter;
use std::collections::{BTreeMap, BTreeSet};
use std::process::Stdio;

use itertools::Itertools as _;
use tempfile::{Builder, NamedTempFile};

use crate::command::{git, pipe};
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

impl History {
    pub fn thin_pack<'object>(self, worktree: &Worktree, wanted: impl IntoIterator<Item = &'object str>, known: Option<(Self, &[String])>) -> Result<Option<NamedTempFile>, GitError> {
        let known = match (self, known) {
            (Self::Full | Self::Head, None) | (Self::Full, Some((Self::Head, _))) => &[],
            (Self::Head, Some((Self::Head | Self::Full, objects))) | (Self::Full, Some((Self::Full, objects))) => objects,
        };
        let wanted: BTreeSet<_> = wanted.into_iter().collect();
        let packed = || {
            let found = (!known.is_empty())
                .then(|| pipe(&mut git(&worktree.root, &["cat-file", "--batch-check=%(objectname) %(objecttype)"]), format!("{}\n", known.iter().format("\n")).as_bytes(), Stdio::piped()))
                .transpose()?
                .unwrap_or_default();
            let found = String::from_utf8_lossy(&found);
            let present: BTreeMap<_, _> = found.lines().filter_map(|line| line.split_once(' ')).filter(|(_, kind)| *kind != "missing").collect();
            let missing = wanted.iter().copied().filter(|sha| !present.contains_key(sha));
            let shallow = self == Self::Head;
            let held = present.iter().filter(|(_, kind)| !shallow || **kind == "commit").map(|(&sha, _)| sha);
            let boundary = shallow.then(|| iter::once(worktree.head.as_str()).chain(held.clone())).into_iter().flatten();
            let boundary = boundary.map(|sha| format!("--shallow {sha}\n"));
            let revs: String = boundary.chain(missing.map(|sha| format!("{sha}\n"))).chain(held.map(|sha| format!("^{sha}\n"))).collect();
            let file = Builder::new().suffix(".pack").tempfile_in(&worktree.git_dir).map_err(GitError::io("writing the pack"))?;
            let mut command = git(&worktree.root, &["pack-objects", "--stdout", "--revs", "--thin", "--shallow", "--delta-base-offset", "-q"]);
            let stdout = file.reopen().map_err(GitError::io("opening the pack"))?;
            pipe(&mut command, revs.as_bytes(), stdout.into()).map(|_| file)
        };
        wanted.iter().any(|&sha| !known.iter().any(|held| held == sha)).then(packed).transpose()
    }
}
