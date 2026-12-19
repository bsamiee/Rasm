use core::cell::LazyCell;
use std::collections::BTreeSet;
use std::path::Path;

use cargo_metadata::diagnostic::Applicability;
use rustc_lexer::{FrontmatterAllowed, TokenKind, strip_shebang, tokenize};
use thiserror::Error;

use super::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display)]
#[display("target {target:?}, expectation {claim:?}")]
pub(super) struct Annotation<'source> {
    pub(super) target: Option<&'source str>,
    pub(super) claim: Option<Claim<'source>>,
}

impl<'source> Annotation<'source> {
    pub(super) fn read(path: &'source Path, source: &'source str, declared: &'source BTreeSet<&str>) -> impl Iterator<Item = Result<(usize, &'source str, Self), Failure>> {
        let input = strip_shebang(source).and_then(|offset| source.get(offset..)).unwrap_or(source);
        let lines = LazyCell::new(|| source.lines().count());
        tokenize(input, FrontmatterAllowed::Yes)
            .scan((input, 1), |(remaining, row), token| {
                let (written, rest) = remaining.split_at_checked(token.len as usize)?;
                let at = *row;
                *row += written.matches('\n').count();
                *remaining = rest;
                Some((at, written, token.kind))
            })
            .filter_map(|(row, written, kind)| {
                let written = matches!(kind, TokenKind::LineComment { doc_style: None }).then_some(written)?;
                let comment = written.strip_prefix("//")?;
                let (target, marked) =
                    comment.strip_prefix('[').and_then(|bracketed| bracketed.split_once("]~")).map(|(target, after)| (Some(target), after)).or_else(|| Some((None, comment.strip_prefix('~')?)))?;
                Some((row, target, marked, written))
            })
            .scan(None, move |previous, (row, target, marked, written)| {
                let annotation: Result<_, Failure> = try {
                    let invalid = |error| Failure::Annotation { path: path.to_path_buf(), line: row, text: written.to_owned(), source: error };
                    let (direction, message) = marked.split_once(char::is_whitespace).ok_or_else(|| invalid(None))?;
                    let mut fields = message.split_whitespace();
                    let lint = fields.next().ok_or_else(|| invalid(None))?;
                    let aimed = match (direction.as_bytes(), *previous) {
                        ([], _) => Some(row),
                        ([b'|'], Some((prior, aimed))) if prior + 1 == row => Some(aimed),
                        ([b'^', ..], _) if direction.trim_start_matches('^').is_empty() => row.checked_sub(direction.len()).filter(|&aimed| aimed > 0),
                        ([b'v', ..], _) if direction.trim_start_matches('v').is_empty() => (row + direction.len() <= *lines).then_some(row + direction.len()),
                        _ => None,
                    };
                    let aimed = aimed.filter(|_| declared.contains(lint) && target != Some("")).ok_or_else(|| invalid(None))?;
                    let wording = message.trim_start().strip_prefix(lint).map(str::trim).filter(|text| !text.is_empty());
                    let edit = match wording.and_then(|text| text.split_once(' ')) {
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
                        None => wording.map(Claim::Wording),
                    };
                    (aimed, lint, Self { target, claim })
                };
                *previous = annotation.as_ref().ok().map(|&(line, ..)| (row, line));
                Some(annotation)
            })
    }
}

#[derive(Debug)]
pub(super) enum Claim<'source> {
    Wording(&'source str),
    Edit { applicability: Applicability, original: String, replacement: String },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Error)]
pub(super) enum EditError {
    #[error(transparent)]
    Decode(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Trailing(#[from] serde_json::Error),
}
