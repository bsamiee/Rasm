#![feature(error_reporter, rustc_private, try_blocks)]

extern crate rustc_driver as _;
extern crate rustc_lexer;

use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus};

use cargo_metadata::diagnostic::{Diagnostic, DiagnosticLevel};
use cargo_metadata::{CompilerMessage, Message, MetadataCommand};
use itertools::{Itertools as _, process_results};
use petgraph::algo::maximum_matching;
use petgraph::graph::{NodeIndex, UnGraph};
use thiserror::Error;
use walkdir::WalkDir;

use self::annotations::{Annotation, Claim, EditError};

mod annotations;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
#[display("{}:{line} {lint}", path.display())]
struct Site {
    path: PathBuf,
    line: usize,
    lint: String,
}

#[derive(Default)]
struct Case {
    annotations: Vec<Annotation>,
    findings: Vec<Finding>,
}

#[derive(Debug, derive_more::Display)]
#[display("{:?} from {target} through {primaries} primary spans\n{diagnostic}", diagnostic.level)]
struct Finding {
    target: String,
    primaries: usize,
    diagnostic: Diagnostic,
}

impl Finding {
    fn matches(&self, annotation: &Annotation, site: &Site, root: &Path, fixture: Option<&str>) -> bool {
        self.primaries == 1
            && self.diagnostic.level == DiagnosticLevel::Warning
            && annotation.target.as_ref().is_none_or(|target| target == &self.target)
            && match &annotation.claim {
                None => true,
                Some(Claim::Wording(text)) =>
                    self.diagnostic.message.contains(text)
                        || self.diagnostic.children.iter().any(|part| {
                            part.message.contains(text)
                                || part.spans.iter().filter_map(|span| span.suggested_replacement.as_deref()).any(|replacement| format!("{}: `{replacement}`", part.message).contains(text))
                        }),
                Some(Claim::Edit { applicability, original, replacement }) =>
                    self.diagnostic.children.iter().flat_map(|child| &child.spans).filter(|span| span.suggested_replacement.is_some()).exactly_one().ok().zip(fixture).is_some_and(|(span, source)| {
                        span.suggestion_applicability.as_ref() == Some(applicability)
                            && span.suggested_replacement.as_ref() == Some(replacement)
                            && root.join(&span.file_name) == site.path
                            && span.line_start == site.line
                            && source.get(span.byte_start as usize..span.byte_end as usize) == Some(original)
                    }),
            }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display)]
enum Problem {
    #[display("{site} expects {annotation} and no diagnostic matches")]
    Missing { site: Site, annotation: Annotation },
    #[display("{site} reports with no annotation {finding}")]
    Unexpected { site: Site, finding: Finding },
    #[display("{} allows {lint}, the lint it exists to exercise", path.display())]
    Silenced { path: PathBuf, lint: String },
    #[display("{lint} fires in no fixture")]
    Unfired { lint: String },
    #[display("{} names target `{target}`, but Cargo compiled no such target", path.display())]
    Uncompiled { path: PathBuf, target: String },
}

#[derive(Debug, Error)]
enum Failure {
    #[error("cannot start cargo dylint")]
    Start { source: io::Error },
    #[error("cannot locate the workspace root")]
    Metadata { source: cargo_metadata::Error },
    #[error("{} mirrors no library under the workspace root `{}`", manifest.display(), root.display())]
    Library { manifest: PathBuf, root: PathBuf },
    #[error("cannot load the lint inventory from cargo dylint list (exit {status})\n{errors}")]
    List { errors: String, status: ExitStatus },
    #[error("cannot read fixture annotations")]
    Fixture(#[from] walkdir::Error),
    #[error(transparent)]
    Read(#[from] io::Error),
    #[error("{}:{line} has an invalid diagnostic annotation `{text}`", path.display())]
    Annotation { path: PathBuf, line: usize, text: String, source: Option<EditError> },
    #[error("cargo dylint exited with {status}\n{errors}\n{stderr}")]
    Compile { errors: String, status: ExitStatus, stderr: String },
    #[error("fixtures and lint diagnostics differ\n{}", problems.iter().format("\n"))]
    Mismatch { problems: Vec<Problem> },
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[test]
fn diagnostics_and_edits_match_the_fixtures() -> Result<(), Report<Failure>> {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    let metadata = MetadataCommand::new().current_dir(manifest).no_deps().other_options(["--locked".to_owned()]).exec().map_err(|source| Failure::Metadata { source })?;
    let root = metadata.workspace_root.as_std_path();
    let (library, name) = manifest
        .strip_prefix(root)
        .ok()
        .and_then(|relative| relative.strip_prefix("tests").ok())
        .map(|mirrored| root.join(mirrored))
        .and_then(|library| metadata.packages.iter().find(|package| package.manifest_path.as_std_path().parent() == Some(library.as_path())).map(|package| (library, &package.name)))
        .ok_or_else(|| Failure::Library { manifest: manifest.to_path_buf(), root: root.to_path_buf() })?;
    let dylint = |args: &[&str]| {
        let mut command = Command::new(env!("CARGO"));
        command.current_dir(root).arg("dylint").args(args).args(["--fail-on-no-libraries", "--path"]).arg(&library);
        command
    };
    let listed = dylint(&["list"]).output().map_err(|source| Failure::Start { source })?;
    let declared = String::from_utf8_lossy(&listed.stdout)
        .lines()
        .filter_map(|line| match line.split_whitespace().next_tuple()? {
            (lint, "deny" | "forbid" | "warn" | "allow") => Some(lint.to_owned()),
            _ => None,
        })
        .collect::<BTreeSet<_>>();
    (listed.status.success() && !declared.is_empty()).ok_or_else(|| Failure::List { errors: String::from_utf8_lossy(&listed.stderr).into_owned(), status: listed.status })?;
    let fixtures = WalkDir::new(manifest)
        .into_iter()
        .filter_ok(|entry| entry.path().extension().is_some_and(|extension| extension == "rs"))
        .map(|entry| {
            let path = entry?.into_path();
            let source = fs_err::read_to_string(&path)?;
            Ok::<_, Failure>((path, source))
        })
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    let mut cases = BTreeMap::<Site, Case>::new();
    fixtures.iter().try_for_each(|(path, source)| {
        Annotation::read(path, source, &declared).map(|rows| {
            rows.into_iter().for_each(|(line, lint, annotation)| {
                cases.entry(Site { path: path.clone(), line, lint }).or_default().annotations.push(annotation);
            })
        })
    })?;
    let targets = metadata
        .packages
        .iter()
        .filter(|package| package.manifest_path.as_std_path().starts_with(manifest))
        .flat_map(|package| package.targets.iter().filter(|target| target.is_example() || target.is_test() && !target.test).map(|target| (package.name.as_str(), target)))
        .collect::<Vec<_>>();
    let output = dylint(&[])
        .args(targets.iter().map(|(package, _)| *package).unique().flat_map(|package| ["-p", package]))
        .args(["--", "--locked", "--keep-going", "--examples", "--message-format=json"])
        .args(targets.iter().filter(|(_, target)| target.is_test()).flat_map(|(_, target)| ["--test", target.name.as_str()]))
        .output()
        .map_err(|source| Failure::Start { source })?;
    let mut errors = String::new();
    let mut uncompiled = targets.into_iter().map(|(_, target)| (target.src_path.clone(), target.name.clone())).collect::<BTreeSet<_>>();
    let mut record = |CompilerMessage { message: diagnostic, target, .. }: CompilerMessage| match &diagnostic.code {
        Some(code) if declared.contains(&code.code) => {
            let mut primary = diagnostic.spans.iter().filter(|span| span.is_primary);
            let (path, line, primaries) = primary.next().map_or((PathBuf::new(), 0, 0), |span| (root.join(&span.file_name), span.line_start, primary.count() + 1));
            cases.entry(Site { path, line, lint: code.code.clone() }).or_default().findings.push(Finding { target: target.name, primaries, diagnostic });
        }
        _ if matches!(diagnostic.level, DiagnosticLevel::Warning | DiagnosticLevel::Error | DiagnosticLevel::Ice) => {
            errors.extend([diagnostic.rendered.as_deref().unwrap_or(&diagnostic.message).trim_end(), "\n\n"]);
        }
        _ => {}
    };
    let finished = process_results(Message::parse_stream(output.stdout.as_slice()), |messages| {
        messages.fold(false, |success, message| match message {
            Message::BuildFinished(build) => build.success,
            Message::CompilerArtifact(artifact) => {
                uncompiled.remove(&(artifact.target.src_path, artifact.target.name));
                success
            }
            Message::CompilerMessage(message) => {
                record(message);
                success
            }
            _ => success,
        })
    })
    .map_err(Failure::from)?;
    (output.status.success() && finished && errors.is_empty()).ok_or_else(|| Failure::Compile { errors, status: output.status, stderr: String::from_utf8_lossy(&output.stderr).into_owned() })?;
    let mut met = BTreeSet::new();
    let mut problems = cases
        .into_iter()
        .flat_map(|(site, Case { annotations, findings })| {
            let source = fixtures.get(&site.path).map(String::as_str);
            let offset = annotations.len();
            let edges = annotations
                .iter()
                .enumerate()
                .cartesian_product(findings.iter().enumerate())
                .filter_map(|((left, annotation), (right, finding))| finding.matches(annotation, &site, root, source).then_some((left, offset + right)));
            let graph = UnGraph::<(), (), usize>::from_edges(edges);
            let paired = maximum_matching(&graph);
            met.extend((!paired.is_empty()).then(|| site.lint.clone()));
            let missing =
                annotations.into_iter().enumerate().filter(|(index, _)| !paired.contains_node(NodeIndex::new(*index))).map(|(_, annotation)| Problem::Missing { site: site.clone(), annotation });
            let extra =
                findings.into_iter().enumerate().filter(|(index, _)| !paired.contains_node(NodeIndex::new(offset + index))).map(|(_, finding)| Problem::Unexpected { site: site.clone(), finding });
            missing.chain(extra).collect::<Vec<_>>()
        })
        .collect::<Vec<_>>();
    problems.extend(declared.difference(&met).cloned().map(|lint| Problem::Unfired { lint }));
    problems.extend(uncompiled.into_iter().map(|(path, target)| Problem::Uncompiled { path: path.into_std_path_buf(), target }));
    let allowed = format!("dylint_lib = \"{}\", allow(", name.replace('-', "_"));
    problems.extend(fixtures.iter().flat_map(|(path, text)| {
        let subject =
            path.strip_prefix(manifest).ok().and_then(|relative| relative.ancestors().filter_map(Path::file_stem).filter_map(std::ffi::OsStr::to_str).find(|&candidate| declared.contains(candidate)));
        text.lines()
            .filter_map(|line| line.split_once(&allowed))
            .flat_map(|(_, options)| options.split([',', ')']).map(str::trim))
            .filter(move |&lint| Some(lint) == subject)
            .map(move |lint| Problem::Silenced { path: path.clone(), lint: lint.to_owned() })
    }));
    Ok(problems.is_empty().ok_or(Failure::Mismatch { problems })?)
}
