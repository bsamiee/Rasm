#![feature(error_reporter, rustc_private)]

extern crate rustc_driver as _;
extern crate rustc_lexer;

use core::iter;
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus};

use cargo_metadata::diagnostic::{Applicability, Diagnostic, DiagnosticLevel};
use cargo_metadata::{Message, MetadataCommand};
use itertools::Itertools as _;
use rustc_lexer::{FrontmatterAllowed, TokenKind, tokenize};
use thiserror::Error;
use walkdir::WalkDir;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Stage {
    Start,
    #[display("read the output of")]
    Output,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display)]
#[display("{lint} (target {target:?}, expectation {claim:?})")]
struct Annotation {
    line: usize,
    target: Option<String>,
    lint: String,
    claim: Option<Claim>,
}

#[derive(Debug, derive_more::Display)]
#[display("{lint} at {:?} from {target} through {primaries} primary spans\n{diagnostic}", diagnostic.level)]
struct Finding {
    line: usize,
    lint: String,
    target: String,
    primaries: usize,
    diagnostic: Diagnostic,
}

#[derive(Debug)]
enum Claim {
    Wording(String),
    Edit { applicability: Applicability, original: String, replacement: String },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display)]
enum Problem {
    #[display("{}:{} expects {annotation} and no diagnostic matches", path.display(), annotation.line)]
    Missing { path: PathBuf, annotation: Annotation },
    #[display("{}:{} reports with no annotation {finding}", path.display(), finding.line)]
    Unexpected { path: PathBuf, finding: Finding },
    #[display("{} allows {lint}, the lint it exists to exercise", path.display())]
    Silenced { path: PathBuf, lint: String },
    #[display("{lint} fires in no fixture")]
    Unfired { lint: String },
    #[display("{} opens with no sentence `{sentence}`", path.display())]
    Undocumented { path: PathBuf, sentence: String },
    #[display("{} names target `{target}`, but Cargo compiled no such target", path.display())]
    Uncompiled { path: PathBuf, target: String },
}

#[derive(Debug, Error)]
enum Failure {
    #[error("cannot {stage} cargo dylint")]
    Io { stage: Stage, source: io::Error },
    #[error("cannot locate the workspace root")]
    Metadata { source: cargo_metadata::Error },
    #[error("{} mirrors no library under the workspace root `{}`", manifest.display(), root.display())]
    Library { manifest: PathBuf, root: PathBuf },
    #[error("cannot load the lint inventory from cargo dylint list (exit {status})\n{errors}")]
    List { errors: String, status: ExitStatus },
    #[error("cannot read fixture annotations")]
    Fixture { source: walkdir::Error },
    #[error("cannot read {}", path.display())]
    Read { path: PathBuf, source: io::Error },
    #[error("{}:{line} has an invalid diagnostic annotation `{text}`", path.display())]
    Annotation { path: PathBuf, line: usize, text: String, source: Option<EditError> },
    #[error("cargo dylint exited with {status}\n{errors}\n{stderr}")]
    Compile { errors: String, status: ExitStatus, stderr: String },
    #[error("fixtures and lint diagnostics differ\n{}", problems.iter().format("\n"))]
    Mismatch { problems: Vec<Problem> },
}

#[derive(Debug, Error)]
enum EditError {
    #[error(transparent)]
    Decode(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Trailing(#[from] serde_json::Error),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[test]
fn diagnostics_and_edits_match_the_fixtures() -> Result<(), Report<Failure>> {
    let metadata = MetadataCommand::new().no_deps().other_options(["--locked".to_owned()]).exec().map_err(|source| Failure::Metadata { source })?;
    let root = metadata.workspace_root.as_std_path();
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    let (library, allowed) = manifest
        .strip_prefix(root)
        .ok()
        .and_then(|relative| relative.strip_prefix("tests").ok())
        .map(|mirrored| root.join(mirrored))
        .and_then(|library| {
            metadata
                .packages
                .iter()
                .find(|package| package.manifest_path.parent().is_some_and(|folder| folder.as_std_path() == library))
                .map(|package| (library, format!("dylint_lib = \"{}\", allow(", package.name.replace('-', "_"))))
        })
        .ok_or_else(|| Failure::Library { manifest: manifest.to_path_buf(), root: root.to_path_buf() })?;
    let listed = Command::new(env!("CARGO"))
        .current_dir(root)
        .args(["dylint", "list", "--fail-on-no-libraries", "--path"])
        .arg(&library)
        .output()
        .map_err(|source| Failure::Io { stage: Stage::Start, source })?;
    let declared = String::from_utf8_lossy(&listed.stdout)
        .lines()
        .filter_map(|line| {
            let (lint, rest) = line.trim().split_once(char::is_whitespace)?;
            let (level, description) = rest.trim_start().split_once(char::is_whitespace)?;
            matches!(level, "deny" | "forbid" | "warn" | "allow").then(|| (lint.to_owned(), description.trim_start().to_owned()))
        })
        .collect::<BTreeMap<_, _>>();
    (listed.status.success() && !declared.is_empty()).ok_or_else(|| Failure::List { errors: String::from_utf8_lossy(&listed.stderr).into_owned(), status: listed.status })?;
    let fixtures = WalkDir::new(manifest)
        .into_iter()
        .filter_ok(|entry| entry.path().extension().is_some_and(|extension| extension == "rs"))
        .map(|entry| {
            let path = entry.map_err(|source| Failure::Fixture { source })?.into_path();
            let text = fs_err::read_to_string(&path).map_err(|source| Failure::Read { path: path.clone(), source })?;
            Ok::<_, Failure>((path, text))
        })
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    let annotations = |path: &Path, source: &str| {
        let line_starts = iter::once(0).chain(source.match_indices('\n').map(|(at, _)| at + 1)).collect::<Vec<_>>();
        tokenize(source, FrontmatterAllowed::Yes)
            .scan(source, |remaining, token| {
                let start = source.len() - remaining.len();
                let (written, rest) = remaining.split_at_checked(token.len as usize)?;
                *remaining = rest;
                Some((start, token.kind, written))
            })
            .filter_map(|(at, kind, written)| {
                let comment = matches!(kind, TokenKind::LineComment { doc_style: None }).then_some(written)?.strip_prefix("//")?;
                let (target, marked) = comment
                    .strip_prefix('[')
                    .and_then(|bracketed| bracketed.split_once("]~"))
                    .map(|(target, after)| (Some(target), after))
                    .or_else(|| comment.strip_prefix('~').map(|after| (None, after)))?;
                Some((line_starts.partition_point(|&start| start <= at), target, marked, written))
            })
            .try_fold(Vec::<(usize, Annotation)>::new(), |mut held, (row, target, marked, written)| {
                let invalid = |error| Failure::Annotation { path: path.to_path_buf(), line: row, text: written.to_owned(), source: error };
                let (direction, named) = marked.split_at(marked.find(char::is_whitespace).unwrap_or(marked.len()));
                let named = named.trim();
                let (lint, wording) = named.split_at(named.find(char::is_whitespace).unwrap_or(named.len()));
                let aimed = match direction.as_bytes() {
                    [] => Some(row),
                    [b'|'] => held.last().filter(|(previous, _)| *previous + 1 == row).map(|(_, annotation)| annotation.line),
                    [b'^', ..] if direction.bytes().all(|step| step == b'^') => row.checked_sub(direction.len()).filter(|aimed| *aimed > 0),
                    [b'v', ..] if direction.bytes().all(|step| step == b'v') => Some(row + direction.len()).filter(|aimed| *aimed <= source.lines().count()),
                    _ => None,
                };
                let aimed = aimed.filter(|_| declared.contains_key(lint) && target.is_none_or(|name| !name.is_empty())).ok_or_else(|| invalid(None))?;
                let wording = wording.trim();
                let claim = match wording.split_once(' ') {
                    Some((mode @ ("fix" | "suggest"), edit)) if edit.starts_with('[') => {
                        let mut json = serde_json::Deserializer::from_str(edit);
                        let [original, replacement] = serde_path_to_error::deserialize(&mut json).map_err(|error| invalid(Some(error.into())))?;
                        json.end().map_err(|error| invalid(Some(error.into())))?;
                        let applicability = if mode == "fix" { Applicability::MachineApplicable } else { Applicability::MaybeIncorrect };
                        Some(Claim::Edit { applicability, original, replacement })
                    }
                    _ => (!wording.is_empty()).then(|| Claim::Wording(wording.to_owned())),
                };
                held.push((row, Annotation { line: aimed, target: target.map(str::to_owned), lint: lint.to_owned(), claim }));
                Ok::<_, Failure>(held)
            })
    };
    let mut expected = fixtures
        .iter()
        .map(|(path, source)| Ok::<_, Failure>((path.clone(), annotations(path, source)?.into_iter().map(|(_, annotation)| annotation).collect::<Vec<_>>())))
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    let targets = metadata
        .packages
        .iter()
        .filter(|package| package.manifest_path.as_std_path().starts_with(manifest))
        .flat_map(|package| package.targets.iter().filter(|target| target.is_example() || target.is_test() && !target.test).map(|target| (package.name.as_str(), target)))
        .collect::<Vec<_>>();
    let output = Command::new(env!("CARGO"))
        .current_dir(root)
        .args(["dylint", "--path"])
        .arg(&library)
        .args(targets.iter().map(|(package, _)| *package).unique().flat_map(|package| ["-p", package]))
        .args(["--fail-on-no-libraries", "--", "--locked", "--keep-going", "--examples", "--message-format=json"])
        .args(targets.iter().filter(|(_, target)| target.is_test()).flat_map(|(_, target)| ["--test", target.name.as_str()]))
        .output()
        .map_err(|source| Failure::Io { stage: Stage::Start, source })?;
    let worded = |diagnostic: &Diagnostic| {
        let helps = diagnostic.children.iter().flat_map(|part| {
            part.spans.iter().filter_map(|span| span.suggested_replacement.as_deref()).map(|replacement| format!("{}: `{replacement}`", part.message)).chain(iter::once(part.message.clone()))
        });
        iter::once(diagnostic.message.clone()).chain(helps).join("\n")
    };
    let (errors, mut found, compiled, finished) = Message::parse_stream(output.stdout.as_slice()).try_fold(
        (String::new(), BTreeMap::<PathBuf, Vec<Finding>>::new(), BTreeSet::new(), None),
        |(mut errors, mut found, mut compiled, finished), message| {
            let finished = match message.map_err(|source| Failure::Io { stage: Stage::Output, source })? {
                Message::CompilerArtifact(artifact) => {
                    compiled.insert((artifact.target.src_path, artifact.target.name));
                    finished
                }
                Message::CompilerMessage(message) => {
                    let diagnostic = &message.message;
                    let rendered = diagnostic.rendered.as_deref().unwrap_or(&diagnostic.message).trim_end();
                    match &diagnostic.code {
                        Some(code) if declared.contains_key(&code.code) => {
                            let mut primaries = diagnostic.spans.iter().filter(|span| span.is_primary);
                            let (path, line, primaries) = primaries.next().map_or((PathBuf::new(), 0, 0), |span| (root.join(&span.file_name), span.line_start, primaries.count() + 1));
                            found.entry(path).or_default().push(Finding { line, lint: code.code.clone(), target: message.target.name.clone(), primaries, diagnostic: diagnostic.clone() });
                            _ = compiled.insert((message.target.src_path, message.target.name));
                        }
                        _ if matches!(diagnostic.level, DiagnosticLevel::Warning | DiagnosticLevel::Error | DiagnosticLevel::Ice) => errors.extend([rendered, "\n\n"]),
                        _ => (),
                    }
                    finished
                }
                Message::BuildFinished(build) => Some(build.success),
                _ => finished,
            };
            Ok::<_, Failure>((errors, found, compiled, finished))
        },
    )?;
    (output.status.code().is_some() && finished == Some(found.is_empty()) && output.status.success() == found.is_empty() && errors.is_empty()).ok_or_else(|| Failure::Compile {
        errors,
        status: output.status,
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    })?;
    let paths = expected.keys().chain(found.keys()).cloned().collect::<BTreeSet<_>>();
    let meets = |path: &Path, annotation: &Annotation, finding: &Finding| {
        finding.line == annotation.line
            && finding.lint == annotation.lint
            && finding.primaries == 1
            && finding.diagnostic.level == DiagnosticLevel::Error
            && annotation.target.as_ref().is_none_or(|target| *target == finding.target)
            && match &annotation.claim {
                Some(Claim::Wording(text)) => worded(&finding.diagnostic).contains(text.as_str()),
                Some(Claim::Edit { applicability, original, replacement }) =>
                    finding.diagnostic.children.iter().flat_map(|child| &child.spans).filter(|span| span.suggested_replacement.is_some()).exactly_one().is_ok_and(|span| {
                        span.suggestion_applicability.as_ref() == Some(applicability)
                            && span.suggested_replacement.as_ref() == Some(replacement)
                            && root.join(&span.file_name) == path
                            && span.line_start == annotation.line
                            && fixtures.get(path).and_then(|source| source.get(span.byte_start as usize..span.byte_end as usize)) == Some(original)
                    }),
                None => true,
            }
    };
    let (mut problems, met) = paths.into_iter().fold((Vec::new(), BTreeSet::new()), |(mut problems, mut met), path| {
        let mut written = expected.remove(&path).unwrap_or_default();
        written.sort_by_key(|annotation| usize::from(annotation.target.is_none()) + usize::from(annotation.claim.is_none()));
        let mut open = found.remove(&path).unwrap_or_default().into_iter().map(Some).collect::<Vec<_>>();
        written.into_iter().for_each(|annotation| match open.iter_mut().find(|slot| slot.as_ref().is_some_and(|finding| meets(&path, &annotation, finding))).and_then(Option::take) {
            Some(finding) => _ = met.insert(finding.lint),
            None => problems.push(Problem::Missing { path: path.clone(), annotation }),
        });
        problems.extend(open.into_iter().flatten().map(|finding| Problem::Unexpected { path: path.clone(), finding }));
        (problems, met)
    });
    problems.extend(declared.keys().filter(|lint| !met.contains(*lint)).map(|lint| Problem::Unfired { lint: lint.clone() }));
    let undocumented = declared.iter().map(|(lint, description)| {
        let path = library.join("rules").join(lint).with_extension("md");
        let sentence = format!("Reports {description}.");
        match fs_err::read_to_string(&path) {
            Ok(page) => Ok((!page.lines().nth(2).is_some_and(|line| line.starts_with(&sentence))).then_some(Problem::Undocumented { path, sentence })),
            Err(source) => Err(Failure::Read { path, source }),
        }
    });
    problems.extend(undocumented.filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?);
    problems.extend(
        targets
            .into_iter()
            .map(|(_, target)| (target.src_path.clone(), target.name.clone()))
            .filter(|id| !compiled.contains(id))
            .map(|(path, target)| Problem::Uncompiled { path: path.into_std_path_buf(), target }),
    );
    problems.extend(fixtures.iter().flat_map(|(path, text)| {
        let subject =
            path.strip_prefix(manifest).ok().and_then(|relative| relative.ancestors().filter_map(Path::file_stem).filter_map(std::ffi::OsStr::to_str).find(|name| declared.contains_key(*name)));
        text.lines()
            .filter_map(|line| line.split_once(allowed.as_str()))
            .flat_map(|(_, options)| options.split([',', ')']).map(str::trim))
            .filter(move |lint| Some(*lint) == subject)
            .map(move |lint| Problem::Silenced { path: path.clone(), lint: lint.to_owned() })
    }));
    Ok(problems.is_empty().ok_or(Failure::Mismatch { problems })?)
}
