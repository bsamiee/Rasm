use core::iter;
use std::collections::BTreeSet;
use std::path::Path;

use cargo_metadata::diagnostic::Applicability;
use rustc_lexer::{FrontmatterAllowed, TokenKind, strip_shebang, tokenize};
use thiserror::Error;

use super::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display)]
#[display("target {target:?}, expectation {claim:?}")]
pub(crate) struct Annotation {
    pub(crate) target: Option<String>,
    pub(crate) claim: Option<Claim>,
}

impl Annotation {
    pub(crate) fn read(path: &Path, source: &str, declared: &BTreeSet<String>) -> Result<Vec<(usize, String, Self)>, Failure> {
        let line_starts = iter::once(0).chain(source.match_indices('\n').map(|(at, _)| at + 1)).collect::<Vec<_>>();
        let lines = line_starts.len() - usize::from(source.ends_with('\n'));
        let (_, body) = source.split_at(strip_shebang(source).unwrap_or_default());
        tokenize(body, FrontmatterAllowed::Yes)
            .scan(body, |remaining, token| {
                let start = source.len() - remaining.len();
                let (written, rest) = remaining.split_at_checked(token.len as usize)?;
                *remaining = rest;
                Some((start, token.kind, written))
            })
            .filter_map(|(at, kind, written)| {
                let comment = matches!(kind, TokenKind::LineComment { doc_style: None }).then_some(written)?.strip_prefix("//")?;
                let (target, marked) =
                    comment.strip_prefix('[').and_then(|bracketed| bracketed.split_once("]~")).map(|(target, after)| (Some(target), after)).or_else(|| Some((None, comment.strip_prefix('~')?)))?;
                Some((line_starts.partition_point(|&start| start <= at), target, marked, written))
            })
            .scan(None, |previous, (row, target, marked, written)| {
                let annotation: Result<_, Failure> = try {
                    let invalid = |error| Failure::Annotation { path: path.to_path_buf(), line: row, text: written.to_owned(), source: error };
                    let (direction, named) = marked.split_at(marked.find(char::is_whitespace).unwrap_or(marked.len()));
                    let named = named.trim();
                    let (lint, wording) = named.split_at(named.find(char::is_whitespace).unwrap_or(named.len()));
                    let aimed = match (direction.as_bytes(), *previous) {
                        ([], _) => Some(row),
                        ([b'|'], Some((prior, aimed))) if prior + 1 == row => Some(aimed),
                        ([b'^', ..], _) if direction.trim_start_matches('^').is_empty() => row.checked_sub(direction.len()).filter(|&aimed| aimed > 0),
                        ([b'v', ..], _) if direction.trim_start_matches('v').is_empty() => (row + direction.len() <= lines).then_some(row + direction.len()),
                        _ => None,
                    };
                    let aimed = aimed.filter(|_| declared.contains(lint) && target != Some("")).ok_or_else(|| invalid(None))?;
                    let wording = wording.trim();
                    let edit = match wording.split_once(' ') {
                        Some(("fix", edit)) if edit.starts_with('[') => Some((Applicability::MachineApplicable, edit)),
                        Some(("suggest", edit)) if edit.starts_with('[') => Some((Applicability::MaybeIncorrect, edit)),
                        _ => None,
                    };
                    let claim = match edit {
                        Some((applicability, edit)) => {
                            let mut json = serde_json::Deserializer::from_str(edit);
                            let [original, replacement] = serde_path_to_error::deserialize(&mut json).map_err(|error| invalid(Some(error.into())))?;
                            json.end().map_err(|error| invalid(Some(error.into())))?;
                            Some(Claim::Edit { applicability, original, replacement })
                        }
                        None if wording.is_empty() => None,
                        None => Some(Claim::Wording(wording.to_owned())),
                    };
                    (aimed, lint.to_owned(), Self { target: target.map(str::to_owned), claim })
                };
                *previous = annotation.as_ref().ok().map(|&(line, ..)| (row, line));
                Some(annotation)
            })
            .collect()
    }
}

#[derive(Debug)]
pub(crate) enum Claim {
    Wording(String),
    Edit { applicability: Applicability, original: String, replacement: String },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Error)]
pub(crate) enum EditError {
    #[error(transparent)]
    Decode(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Trailing(#[from] serde_json::Error),
}
