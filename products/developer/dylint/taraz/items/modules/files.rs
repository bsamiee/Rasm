use core::fmt::Display;
use core::iter;
use std::ffi::OsStr;
use std::io::{self, ErrorKind};
use std::path::{self, Path, PathBuf};
use std::sync::Arc;

use cargo_metadata::MetadataCommand;
use clippy_utils::tokenize_with_text;
use itertools::Itertools as _;
use rustc_ast::visit;
use rustc_attr_ir::find_attr;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_errors::emitter::SilentEmitter;
use rustc_errors::{DiagCtxt, FatalError, catch_fatal_errors};
use rustc_expand::module::{DirOwnership, ModError, default_submod_path};
use rustc_hir::def_id::{CRATE_DEF_ID, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{CRATE_HIR_ID, Item, ItemKind};
use rustc_lexer::TokenKind;
use rustc_lint::LateContext;
use rustc_middle::hir::nested_filter;
use rustc_middle::ty::TyCtxt;
use rustc_parse::lexer::StripTokens;
use rustc_parse::{new_parser_from_source_str, unwrap_or_emit_fatal};
use rustc_session::parse::ParseSess;
use rustc_span::{BytePos, FileName, Ident, Pos as _, RelativeBytePos, SourceFile, Span, Symbol, kw, sym};

use super::ORPHAN_MODULE;
use crate::report::emit;

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Sources {
    folders: Vec<(Arc<SourceFile>, PathBuf)>,
    declared: FxHashSet<PathBuf>,
    unseen: FxHashSet<Symbol>,
    foreign: FxHashSet<Symbol>,
    shared: FxHashSet<BytePos>,
}

impl Sources {
    pub(crate) fn read(cx: &LateContext<'_>, named: &FxHashMap<&str, Symbol>) -> Option<Self> {
        let tcx = cx.tcx;
        let mut walk = Walk { tcx, seen: FxHashSet::default(), modules: FxHashMap::default() };
        tcx.hir_walk_toplevel_module(&mut walk);
        let map = tcx.sess.source_map();
        let crate_file = map.lookup_source_file(tcx.def_span(CRATE_DEF_ID).lo());
        walk.modules.insert(crate_file.start_pos, true);
        let local = |name: &FileName| match name {
            FileName::Real(real) => real.local_path().map(Path::to_path_buf),
            _ => None,
        };
        let identity = |file: &Path, siblings: bool| {
            let absolute = path::absolute(file)?;
            let resolved = fs_err::canonicalize(&absolute)?;
            let directory = absolute.parent().map(fs_err::canonicalize).transpose()?;
            Ok::<_, io::Error>((
                dunce::simplified(&resolved).to_owned(),
                directory.as_deref().map(dunce::simplified).map(Path::to_path_buf),
                absolute.file_stem().filter(|_| !siblings).map(ToOwned::to_owned),
            ))
        };
        let mod_file = |file: &Path| file.file_stem().is_some_and(|stem| stem == kw::Mod.as_str());
        let own = map
            .files()
            .iter()
            .filter(|file| file.is_real_file() && !file.is_imported())
            .filter_map(|file| {
                let path = local(&file.name)?;
                let siblings = walk.modules.get(&file.start_pos).map(|&overridden| overridden || mod_file(&path));
                Some((file.clone(), path, siblings))
            })
            .collect::<Vec<_>>();
        let mut parser = ParseSess::with_dcx(DiagCtxt::new(Box::new(SilentEmitter)), tcx.sess.psess.clone_source_map());
        parser.edition = tcx.sess.edition();
        let failed = |error: &dyn Display| emit(cx, ORPHAN_MODULE, CRATE_HIR_ID, tcx.def_span(CRATE_DEF_ID), error.to_string(), |_| ());
        try {
            let ids = own.iter().map(|(_, path, siblings)| identity(path, siblings.unwrap_or_default())).collect::<io::Result<Vec<_>>>().inspect_err(|error| failed(error)).ok()?;
            let folders = iter::zip(&own, &ids)
                .filter(|((_, _, siblings), _)| siblings.is_some())
                .unique_by(|&(_, (_, directory, stem))| (directory, stem))
                .filter_map(|((file, path, siblings), _)| {
                    let folder = match siblings {
                        Some(true) => path.parent().map(Path::to_path_buf),
                        Some(false) => Some(path.with_extension("")),
                        None => None,
                    }?;
                    Some((file.clone(), folder))
                })
                .collect::<Vec<_>>();
            let starts = iter::zip(&own, &ids).map(|((file, ..), (resolved, ..))| (resolved.clone(), file.start_pos)).collect::<FxHashMap<_, _>>();
            let mut known = ids.into_iter().collect::<FxHashSet<_>>();
            let rooted = local(&crate_file.name).map(path::absolute).transpose().inspect_err(|error| failed(error)).ok()?;
            let metadata = MetadataCommand::new().no_deps().exec().inspect_err(|error| failed(error)).ok()?;
            let package = metadata.packages.iter().find(|package| package.targets.iter().any(|target| rooted.as_deref() == Some(target.src_path.as_std_path()))).or_else(|| {
                failed(&format_args!("no package of the workspace at `{}` names this crate root as a target", metadata.workspace_root));
                None
            })?;
            let targets = package.targets.iter().map(|target| identity(target.src_path.as_std_path(), true)).collect::<io::Result<Vec<_>>>().inspect_err(|error| failed(error)).ok()?;
            let other_targets = targets
                .iter()
                .filter(|&id| !known.contains(id))
                .map(|(sibling, ..)| map.load_file(sibling).map(|file| (file, sibling.clone(), Some(true), false)))
                .collect::<io::Result<Vec<_>>>()
                .inspect_err(|error| failed(error))
                .ok()?;
            let mut pending = iter::chain(other_targets, own.into_iter().map(|(file, path, siblings)| (file, path, siblings, true))).collect::<Vec<_>>();
            known.extend(targets);
            let (mut unseen, mut foreign, mut shared) = (FxHashSet::default(), FxHashSet::default(), FxHashSet::default());
            iter::from_fn(|| {
                let (file, path, siblings, walked) = pending.pop()?;
                let source = file.src.as_deref().map(String::as_str);
                let mentions = source.into_iter().filter(|_| !named.is_empty()).flat_map(tokenize_with_text).filter(|(kind, ..)| matches!(kind, TokenKind::Ident | TokenKind::RawIdent)).filter_map(
                    |(_, text, span)| {
                        let spelling = text.trim_prefix("r#");
                        let name = *named.get(spelling)?;
                        (!walked || !walk.seen.contains(&file.absolute_position(RelativeBytePos::from_usize(span.end - spelling.len())))).then_some(name)
                    },
                );
                let identifiers = if walked { &mut unseen } else { &mut foreign };
                identifiers.extend(mentions);
                let relative = path.file_stem().filter(|_| siblings == Some(false)).and_then(OsStr::to_str).map(Ident::from_str);
                Some(try {
                    let candidates = source.zip(siblings).map(|(contents, _)| module_paths(&parser, file.name.clone(), &path, relative, contents).ok_or(None::<io::Error>)).transpose()?;
                    candidates.into_iter().flatten().try_for_each(|(module, sibling_modules)| {
                        let id = present(identity(&module, sibling_modules))?;
                        shared.extend(id.as_ref().and_then(|(resolved, ..)| starts.get(resolved)).copied().filter(|_| !walked));
                        let opened = id.is_some_and(|id| known.insert(id)).then(|| present(map.load_file(&module))).transpose()?.flatten();
                        pending.extend(opened.map(|submodule| (submodule, module, Some(sibling_modules), walked)));
                        Ok::<_, Option<io::Error>>(())
                    })?
                })
            })
            .try_for_each(core::convert::identity)
            .inspect_err(|failure| failure.iter().for_each(|error| failed(error)))
            .ok()?;
            Self { folders, declared: known.into_iter().map(|(path, ..)| path).collect(), unseen, foreign, shared }
        }
    }

    pub(crate) fn undeclared(&self) -> impl Iterator<Item = (Span, io::Result<PathBuf>)> {
        self.folders
            .iter()
            .flat_map(|(file, folder)| {
                let first = file.src.as_ref().and_then(|source| source.chars().next()).map_or_default(char::len_utf8);
                let span = Span::with_root_ctxt(file.start_pos, file.absolute_position(RelativeBytePos::from_usize(first)));
                let listed = match fs_err::read_dir(folder).and_then(|entries| entries.map_ok(|entry| entry.path()).collect::<Result<Vec<_>, _>>()) {
                    Ok(entries) => entries.into_iter().sorted().map(Ok).collect(),
                    Err(error) if error.kind() == ErrorKind::NotFound => Vec::new(),
                    Err(error) => vec![Err(error)],
                };
                iter::repeat(span).zip(listed)
            })
            .filter_map(|(span, found)| {
                found
                    .and_then(|entry| {
                        let nested = entry.extension().and_then(OsStr::to_str) != Some("rs");
                        let module = if nested { entry.join("mod.rs") } else { entry };
                        match fs_err::canonicalize(&module) {
                            Ok(physical) => Ok((!self.declared.contains(dunce::simplified(&physical))).then_some(module)),
                            Err(error) if nested && matches!(error.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => Ok(None),
                            Err(error) => Err(error),
                        }
                    })
                    .transpose()
                    .map(|module| (span, module))
            })
    }

    pub(crate) fn references(&self, tcx: TyCtxt<'_>, target: LocalDefId, name: Symbol) -> bool {
        self.unseen.contains(&name) || self.foreign.contains(&name) && self.shared.contains(&tcx.sess.source_map().lookup_source_file(tcx.def_span(target).lo()).start_pos)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn present<T>(result: io::Result<T>) -> Result<Option<T>, Option<io::Error>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(Some(error)),
    }
}

fn module_paths(psess: &ParseSess, name: FileName, file: &Path, relative: Option<Ident>, source: &str) -> Option<Vec<(PathBuf, bool)>> {
    fn explicit_paths(directory: &Path, paths: &mut Vec<PathBuf>, attribute: &rustc_ast::MetaItem) {
        match attribute.name() {
            Some(sym::path) => paths.extend(attribute.value_str().map(|path| directory.join(path.as_str()))),
            Some(sym::cfg_attr) => {
                attribute.meta_item_list().into_iter().flatten().skip(1).filter_map(rustc_ast::MetaItemInner::meta_item).for_each(|nested| explicit_paths(directory, paths, nested));
            }
            _ => (),
        }
    }

    struct Modules<'scan> {
        psess: &'scan ParseSess,
        directory: &'scan Path,
        relative: Option<Ident>,
        paths: &'scan mut Vec<(PathBuf, bool)>,
    }

    impl<'ast> visit::Visitor<'ast> for Modules<'_> {
        fn visit_item(&mut self, item: &'ast rustc_ast::Item) {
            match &item.kind {
                rustc_ast::ItemKind::Mod(_, name, module) => {
                    let direct = item.attrs.iter().any(|attribute| attribute.has_name(sym::path));
                    let mut explicit = Vec::new();
                    item.attrs
                        .iter()
                        .take_while_inclusive(|attribute| !attribute.has_name(sym::path))
                        .filter(|attribute| attribute.has_name(sym::path) || attribute.has_name(sym::cfg_attr))
                        .filter_map(rustc_ast::Attribute::meta)
                        .for_each(|attribute| explicit_paths(self.directory, &mut explicit, &attribute));
                    match module {
                        rustc_ast::ModKind::Unloaded => {
                            self.paths.extend(explicit.into_iter().map(|path| (path, true)));
                            match (!direct).then(|| default_submod_path(self.psess, *name, self.relative, self.directory)) {
                                Some(Ok(path)) => self.paths.push((path.file_path, matches!(path.dir_ownership, DirOwnership::Owned { relative: None }))),
                                Some(Err(ModError::MultipleCandidates(_, sibling, folder))) => self.paths.extend([(sibling, false), (folder, true)]),
                                Some(Err(_)) | None => (),
                            }
                        }
                        rustc_ast::ModKind::Loaded(items, ..) => {
                            let default = (!direct).then(|| self.directory.join(self.relative.iter().map(Ident::as_str).chain([name.as_str()]).collect::<PathBuf>()));
                            iter::chain(explicit, default)
                                .cartesian_product(items.iter())
                                .for_each(|(directory, nested)| Modules { psess: self.psess, directory: &directory, relative: None, paths: self.paths }.visit_item(nested));
                        }
                    }
                }
                _ => visit::walk_item(self, item),
            }
        }
    }

    let krate = catch_fatal_errors(|| {
        unwrap_or_emit_fatal(new_parser_from_source_str(psess, name, source.to_owned(), StripTokens::ShebangAndFrontmatter)).parse_crate_mod().unwrap_or_else(|error| {
            error.emit();
            FatalError.raise()
        })
    });
    let failed = psess.dcx().has_errors();
    psess.dcx().reset_err_count();
    match (krate, failed) {
        (Ok(krate), None) => {
            let mut paths = Vec::new();
            visit::Visitor::visit_crate(&mut Modules { psess, directory: file.parent().unwrap_or_else(|| Path::new("")), relative, paths: &mut paths }, &krate);
            Some(paths)
        }
        (Ok(_), Some(_)) | (Err(FatalError), _) => None,
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Walk<'tcx> {
    tcx: TyCtxt<'tcx>,
    seen: FxHashSet<BytePos>,
    modules: FxHashMap<BytePos, bool>,
}
impl<'tcx> Visitor<'tcx> for Walk<'tcx> {
    type NestedFilter = nested_filter::All;

    fn maybe_tcx(&mut self) -> TyCtxt<'tcx> { self.tcx }

    fn visit_ident(&mut self, ident: Ident) { self.seen.insert(ident.span.lo()); }

    fn visit_item(&mut self, i: &'tcx Item<'tcx>) {
        self.modules.extend(match i.kind {
            ItemKind::Mod(_, module)
                if !module.spans.inner_span.is_dummy()
                    && let file = self.tcx.sess.source_map().lookup_source_file(module.spans.inner_span.lo())
                    && !file.contains(i.span.lo()) =>
                Some((file.start_pos, find_attr!(self.tcx, i.hir_id(), Path(..)))),
            _ => None,
        });
        intravisit::walk_item(self, i);
    }
}
