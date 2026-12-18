use core::cell::RefCell;
use core::fmt::Display;
use core::{iter, mem};
use std::ffi::OsStr;
use std::io::{self, ErrorKind};
use std::path::{self, Path, PathBuf};

use cargo_metadata::MetadataCommand;
use clippy_utils::res::{MaybeDef, MaybeResPath as _};
use clippy_utils::visitors::{is_local_used, is_res_used};
use clippy_utils::{desugar_await, get_async_fn_body, get_parent_expr, peel_blocks_with_stmt, peel_hir_expr_refs, tokenize_with_text};
use itertools::{Either, Itertools as _};
use rustc_ast::visit;
use rustc_attr_ir::find_attr;
use rustc_data_structures::fx::{FxHashMap, FxHashSet, FxIndexMap};
use rustc_errors::emitter::SilentEmitter;
use rustc_errors::{DiagCtxt, FatalError, catch_fatal_errors};
use rustc_expand::module::{DirOwnership, ModError, default_submod_path};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{CRATE_DEF_ID, DefId, LocalDefId};
use rustc_hir::intravisit::{self, FnKind, Visitor};
use rustc_hir::{Body, BodyId, CRATE_HIR_ID, Expr, ExprKind, FnDecl, HirId, Item, ItemKind, LetStmt, LocalSource, MatchSource, Node, Pat, PatExprKind, PatKind, Stmt, StmtKind};
use rustc_lexer::TokenKind;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::hir::nested_filter;
use rustc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
use rustc_middle::ty::{self, GenericArg, GenericArgKind, Ty, TyCtxt, TypeckResults, TypingEnv, Unnormalized};
use rustc_parse::lexer::StripTokens;
use rustc_parse::{new_parser_from_source_str, unwrap_or_emit_fatal};
use rustc_session::parse::ParseSess;
use rustc_span::{BytePos, FileName, Ident, Pos as _, RelativeBytePos, Span, Symbol, kw, sym};

use crate::{
    NESTING_LIMIT, accessed_field, awaited_output, constructed, deepest, emit, entry, expanded_externally, exported, fn_item_value, generated, impl_owner, in_test, item_path, levels, parameter,
    pattern_fields, signature, workspace_def,
};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|_, _| Pass {
    sites: FxIndexMap<LocalDefId, Option<(LocalDefId, HirId)>>,
    forwards: FxHashSet<HirId>,
    natives: FxHashMap<LocalDefId, FxHashSet<DefId>>,
};
    ORPHAN_MODULE: "source files and `mod.rs` folders in a module's folder that no module of the package declares and no Cargo target names",
    SINGLE_READER: "crate-private free items and inherent methods with one reference site when their declarations can move to the reader",
    FORWARDING_FUNCTION: "a function or inherent method that calls another operation with each unchanged argument and returns the same result",
);

impl Pass {
    fn reference(&mut self, cx: &LateContext<'_>, target: Option<DefId>, node: HirId) {
        let tcx = cx.tcx;
        target
            .and_then(DefId::as_local)
            .filter(|&target| match tcx.def_kind(target) {
                DefKind::Fn | DefKind::Const | DefKind::Static { nested: false, .. } => tcx.def_kind(tcx.local_parent(target)) == DefKind::Mod,
                DefKind::AssocFn => tcx.inherent_impl_of_assoc(target.to_def_id()).is_some(),
                _ => false,
            })
            .filter(|target| self.sites.get(target).is_none_or(Option::is_some))
            .map(|target| (target, tcx.hir_enclosing_body_owner(node)))
            .map(|(target, owner)| match tcx.def_kind(owner) {
                DefKind::AnonConst => (
                    target,
                    tcx.hir_parent_iter(tcx.local_def_id_to_hir_id(owner))
                        .find(|(_, found)| matches!(found, Node::Expr(_)) || found.associated_body().is_some())
                        .filter(|(_, found)| matches!(found, Node::Expr(_)))
                        .map(|(parent, _)| tcx.hir_enclosing_body_owner(parent))
                        .filter(|&reader| tcx.def_kind(reader) != DefKind::AnonConst),
                ),
                _ => (target, Some(owner)),
            })
            .into_iter()
            .for_each(|(target, reader)| {
                match reader.map(|reader| tcx.typeck_root_def_id_local(reader)).filter(|_| !expanded_externally(cx, tcx.hir_span(node)) && !generated(cx, node) && !self.forwards.contains(&node)) {
                    Some(reader) if reader == target => (),
                    Some(reader) => {
                        self.sites.insert(target, match self.sites.get(&target) {
                            None => Some((reader, node)),
                            Some(&prior) => (prior == Some((reader, node))).then_some((reader, node)),
                        });
                    }
                    None => {
                        self.sites.insert(target, None);
                    }
                }
            });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        let forwarded: Option<_> = try {
            (!matches!(kind, FnKind::Closure)).then_some(())?;
            let typeck = cx.typeck_results();
            let asynchronous = tcx.asyncness(function).is_async();
            let result = peel_blocks_with_stmt(if asynchronous { get_async_fn_body(tcx, body)? } else { body.value });
            let call = if asynchronous { desugar_await(result)? } else { result };
            let moved = match body.value.kind {
                ExprKind::Closure(closure) if asynchronous && let ExprKind::Block(block, _) = tcx.hir_body(closure.body).value.kind => block.stmts,
                _ => &[],
            }
            .iter()
            .filter_map(|stmt| match stmt.kind {
                StmtKind::Let(binding) if matches!(binding.source, LocalSource::AsyncFn) => Some((binding.pat.hir_id, parameter(body, binding.init?)?)),
                _ => None,
            })
            .collect::<FxHashMap<_, _>>();
            let unchanged = |held| tcx.normalize_erasing_regions(TypingEnv::post_analysis(tcx, function), Unnormalized::new(tcx.erase_and_anonymize_regions(held)));
            let contract = signature(tcx, function.to_def_id());
            let position = |argument: &Expr<'_>| {
                let forwarded = peel_hir_expr_refs(argument).0;
                let position = parameter(body, forwarded).or_else(|| moved.get(&forwarded.res_local_id()?).copied())?;
                (unchanged(typeck.expr_ty_adjusted(argument)) == unchanged(*contract.inputs().get(position)?)).then_some(position)
            };
            let (callee, generics, arguments) = match call.kind {
                _ if call.span.from_expansion() => None,
                ExprKind::Call(&Expr { kind: ExprKind::Path(qpath), hir_id, .. }, arguments) if let Res::Def(DefKind::Fn | DefKind::AssocFn, callee) = typeck.qpath_res(&qpath, hir_id) =>
                    Some((callee, typeck.node_args(hir_id), Either::Left(arguments.iter()))),
                ExprKind::MethodCall(_, receiver, arguments, _) =>
                    Some((typeck.type_dependent_def_id(call.hir_id)?, typeck.node_args(call.hir_id), Either::Right(iter::once(receiver).chain(arguments)))),
                _ => None,
            }?;
            let target = signature(tcx, callee);
            let tracks_caller = |item| tcx.codegen_fn_attrs(item).flags.contains(CodegenFnAttrFlags::TRACK_CALLER);
            let selected = |argument: GenericArg<'_>| match argument.kind() {
                GenericArgKind::Type(held) => !matches!(held.kind(), ty::Param(_)),
                GenericArgKind::Const(held) => !matches!(held.kind(), ty::ConstKind::Param(_)),
                GenericArgKind::Lifetime(_) => false,
            };
            let mut parts = tcx.expand_free_alias_tys(Ty::new_tup(tcx, target.inputs())).walk();
            let inferred = iter::from_fn(|| {
                let part = parts.next()?;
                if match part.kind() {
                    GenericArgKind::Type(held) => matches!(held.kind(), ty::Alias(..)),
                    GenericArgKind::Const(held) => matches!(held.kind(), ty::ConstKind::Alias(..)),
                    GenericArgKind::Lifetime(_) => false,
                } {
                    parts.skip_current_subtree()
                } else {
                    Default::default()
                }
                Some(part.kind())
            })
            .filter_map(|part| match part {
                GenericArgKind::Type(held) if let ty::Param(parameter) = held.kind() => Some(parameter.index),
                GenericArgKind::Const(held) if let ty::ConstKind::Param(parameter) = held.kind() => Some(parameter.index),
                GenericArgKind::Type(_) | GenericArgKind::Const(_) | GenericArgKind::Lifetime(_) => None,
            })
            .collect::<FxHashSet<_>>();
            (callee != function.to_def_id()
                && arguments.map(position).sorted().eq((0..body.params.len()).map(Some))
                && unchanged(typeck.expr_ty(result)) == unchanged(awaited_output(tcx, function.to_def_id()))
                && (!target.safety().is_unsafe() || contract.safety().is_unsafe())
                && (tracks_caller(tcx.hir_enclosing_body_owner(call.hir_id).to_def_id())
                    || !tracks_caller(callee)
                        && (tcx.trait_of_assoc(callee).is_none()
                            || matches!(ty::Instance::try_resolve(tcx, cx.typing_env(), callee, generics), Ok(Some(instance)) if !instance.def.requires_caller_location(tcx))))
                && (!exported(cx, function) || callee.as_local().is_none_or(|callee| exported(cx, callee)))
                && generics.iter().enumerate().all(|(index, argument)| !selected(argument) || u32::try_from(index).is_ok_and(|index| inferred.contains(&index))))
            .then_some((call, callee))?
        };
        forwarded.into_iter().for_each(|(call, callee)| {
            self.forwards.insert(if let ExprKind::Call(path, _) = call.kind { path.hir_id } else { call.hir_id });
            let node = tcx.local_def_id_to_hir_id(function);
            if !span.from_expansion()
                && tcx.trait_impl_of_assoc(function.to_def_id()).is_none()
                && tcx.trait_of_assoc(function.to_def_id()).is_none()
                && !entry(cx, function)
                && !tcx.codegen_fn_attrs(function).contains_extern_indicator()
                && !generated(cx, node)
                && !in_test(tcx, node)
            {
                let (name, target) = (item_path(cx, function.to_def_id()), item_path(cx, callee));
                emit(cx, FORWARDING_FUNCTION, node, tcx.def_span(function), format!("`{name}` passes its parameters unchanged to `{target}`"), |diag| {
                    diag.span_note(call.span, "forwarded here");
                    diag.help(format!("call `{target}` at each call site of `{name}` and delete `{name}`"));
                });
            }
        });
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let (target, native) = match expr.kind {
            ExprKind::Path(qpath) => (cx.qpath_res(&qpath, expr.hir_id).opt_def_id(), None),
            ExprKind::MethodCall(..) => (cx.typeck_results().type_dependent_def_id(expr.hir_id), None),
            ExprKind::Call(function, _) => (None, function.basic_res().opt_def_id().filter(|&native| cx.tcx.def_kind(cx.tcx.parent(native)) == DefKind::ForeignMod)),
            _ => (None, None),
        };
        self.reference(cx, target, expr.hir_id);
        native.into_iter().for_each(|native| _ = self.natives.entry(cx.tcx.hir_enclosing_body_owner(expr.hir_id)).or_default().insert(native));
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        if let PatKind::Expr(pattern) = pat.kind
            && let PatExprKind::Path(qpath) = &pattern.kind
        {
            self.reference(cx, cx.qpath_res(qpath, pattern.hir_id).opt_def_id(), pat.hir_id);
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        const RAW_IDENTIFIER_PREFIX: &str = "r#";
        const EXTENSION: &str = "rs";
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

        let module_paths = |psess: &ParseSess, name: FileName, file: &Path, relative, source: &str| {
            fn explicit_paths(directory: &Path, paths: &mut Vec<PathBuf>, attribute: &rustc_ast::MetaItem) {
                if attribute.has_name(sym::path) {
                    paths.extend(attribute.value_str().map(|path| directory.join(path.as_str())));
                } else if attribute.has_name(sym::cfg_attr) {
                    attribute.meta_item_list().into_iter().flatten().skip(1).filter_map(rustc_ast::MetaItemInner::meta_item).for_each(|nested| explicit_paths(directory, paths, nested));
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
        };
        let tcx = cx.tcx;
        let mut walk = Walk { tcx, seen: FxHashSet::default(), modules: FxHashMap::default() };
        tcx.hir_walk_toplevel_module(&mut walk);
        let map = tcx.sess.source_map();
        let crate_file = map.lookup_source_file(tcx.def_span(CRATE_DEF_ID).lo());
        walk.modules.insert(crate_file.start_pos, true);
        let local = |name: &FileName| {
            if let FileName::Real(real) = name { real.local_path().map(Path::to_path_buf) } else { None }
        };
        let identity = |file: &Path, siblings: bool| {
            let absolute = path::absolute(file)?;
            let resolved = fs_err::canonicalize(&absolute)?;
            let directory = absolute.parent().map(fs_err::canonicalize).transpose()?;
            Ok::<_, io::Error>((
                dunce::simplified(&resolved).to_owned(),
                directory.as_deref().map(dunce::simplified).map(Path::to_path_buf),
                if siblings { None } else { absolute.file_stem().map(ToOwned::to_owned) },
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
        let scanned: Option<_> = try {
            let ids = own.iter().map(|(_, path, siblings)| identity(path, siblings.unwrap_or_default())).collect::<io::Result<Vec<_>>>().inspect_err(|error| failed(error)).ok()?;
            let folders = iter::zip(&own, &ids)
                .filter(|((_, _, siblings), _)| siblings.is_some())
                .unique_by(|&(_, (_, directory, stem))| (directory, stem))
                .filter_map(|((file, path, siblings), _)| Some((file.clone(), if (*siblings)? { path.parent()?.to_path_buf() } else { path.with_extension("") })))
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
            let siblings = targets
                .iter()
                .filter(|&id| !known.contains(id))
                .map(|(sibling, ..)| map.load_file(sibling).map(|file| (file, sibling.clone(), Some(true), false)))
                .collect::<io::Result<Vec<_>>>()
                .inspect_err(|error| failed(error))
                .ok()?;
            let pending = RefCell::new(iter::chain(siblings, own.into_iter().map(|(file, path, sibling_modules)| (file, path, sibling_modules, true))).collect::<Vec<_>>());
            let opened = pending.borrow().iter().cloned().map(|(file, _, _, walked)| (file, walked)).collect::<Vec<_>>();
            known.extend(targets);
            let (reached, loaded): (Vec<_>, Vec<_>) = iter::from_fn(|| pending.borrow_mut().pop())
                .map(|(source_file, source_path, sibling_modules, walked)| {
                    let relative = source_path.file_stem().filter(|_| sibling_modules == Some(false)).and_then(OsStr::to_str).map(Ident::from_str);
                    source_file
                        .src
                        .as_deref()
                        .zip(sibling_modules)
                        .map_or(Some(Vec::new()), |(source, _)| module_paths(&parser, source_file.name.clone(), &source_path, relative, source))
                        .map(|paths| iter::repeat(walked).zip(paths))
                        .ok_or(None)
                })
                .flatten_ok()
                .map_ok(|(walked, (candidate, uses_sibling_modules))| (walked, identity(&candidate, uses_sibling_modules), candidate, uses_sibling_modules))
                .filter_map(|step| match step {
                    Ok((_, Err(error), ..)) if error.kind() == ErrorKind::NotFound => None,
                    Ok((_, Err(error), ..)) => Some(Err(Some(error))),
                    Ok((walked, Ok(id), candidate, uses_sibling_modules)) => Some(Ok((walked, id, candidate, uses_sibling_modules))),
                    Err(failure) => Some(Err(failure)),
                })
                .map_ok(|(walked, id, candidate, uses_sibling_modules)| {
                    (starts.get(&id.0).copied().filter(|_| !walked), known.insert(id).then(|| map.load_file(&candidate)), candidate, uses_sibling_modules, walked)
                })
                .map(|step| match step {
                    Ok((shared, Some(Ok(file)), candidate, uses_sibling_modules, walked)) => Ok((shared, Some((file, candidate, Some(uses_sibling_modules), walked)))),
                    Ok((_, Some(Err(error)), ..)) if error.kind() != ErrorKind::NotFound => Err(Some(error)),
                    Ok((shared, Some(Err(_)) | None, ..)) => Ok((shared, None)),
                    Err(failure) => Err(failure),
                })
                .map_ok(|(shared, loaded)| {
                    pending.borrow_mut().extend(loaded.clone());
                    (shared, loaded.map(|(file, _, _, walked)| (file, walked)))
                })
                .collect::<Result<_, Option<io::Error>>>()
                .inspect_err(|failure| failure.iter().for_each(|error| failed(error)))
                .ok()?;
            let (unseen, foreign): (FxHashSet<_>, FxHashSet<_>) = iter::chain(&opened, loaded.iter().flatten())
                .filter_map(|(file, walked)| Some((file, walked, file.src.as_deref()?)))
                .flat_map(|(file, &walked, source)| {
                    tokenize_with_text(source)
                        .filter(|(kind, ..)| matches!(kind, TokenKind::Ident | TokenKind::RawIdent))
                        .map(move |(_, text, span)| (file, walked, text.trim_prefix(RAW_IDENTIFIER_PREFIX), span.end))
                })
                .filter(|&(file, walked, name, end)| !walked || !walk.seen.contains(&file.absolute_position(RelativeBytePos::from_usize(end - name.len()))))
                .partition_map(|(_, walked, name, _)| if walked { Either::Left(Symbol::intern(name)) } else { Either::Right(Symbol::intern(name)) });
            (folders, known.into_iter().map(|(path, ..)| path).collect::<FxHashSet<_>>(), unseen, foreign, reached.into_iter().flatten().collect::<FxHashSet<_>>())
        };
        scanned
            .iter()
            .flat_map(|(folders, declared, ..)| iter::repeat(declared).zip(folders))
            .flat_map(|(declared, (file, folder))| {
                let first = file.src.as_ref().and_then(|source| source.chars().next()).map_or_default(char::len_utf8);
                let span = Span::with_root_ctxt(file.start_pos, file.absolute_position(RelativeBytePos::from_usize(first)));
                let listed = match fs_err::read_dir(folder).and_then(|entries| entries.map_ok(|entry| entry.path()).collect::<Result<Vec<_>, _>>()) {
                    Ok(entries) => entries.into_iter().sorted().map(Ok).collect(),
                    Err(error) if error.kind() == ErrorKind::NotFound => Vec::new(),
                    Err(error) => vec![Err(error)],
                };
                iter::repeat((declared, span)).zip(listed)
            })
            .map(|(context, found)| (context, found.map(|entry| if entry.extension().is_none_or(|extension| extension != EXTENSION) { (true, entry.join("mod.rs")) } else { (false, entry) })))
            .map(|(context, listed)| (context, listed.map(|(nested, module)| (nested, fs_err::canonicalize(&module), module))))
            .filter_map(|((declared, span), outcome)| match outcome {
                Ok((_, Ok(physical), _)) if declared.contains(dunce::simplified(&physical)) => None,
                Ok((_, Ok(_), module)) => Some((span, Either::Left(module))),
                Ok((true, Err(error), _)) if matches!(error.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => None,
                Ok((_, Err(error), _)) | Err(error) => Some((span, Either::Right(error))),
            })
            .for_each(|(span, found)| {
                emit(
                    cx,
                    ORPHAN_MODULE,
                    CRATE_HIR_ID,
                    span,
                    found.either(|module| format!("`{}` sits in this module's folder with no module declaring it, declare it here or delete it", module.display()), |error| error.to_string()),
                    |_| (),
                );
            });
        let owned_enum = |part: Ty<'_>| part.ty_adt_def().is_some_and(|adt| adt.is_enum() && workspace_def(cx, adt.did()));
        let staged = scanned
            .iter()
            .flat_map(|(_, _, unseen, foreign, shared)| iter::repeat((unseen, foreign, shared)).zip(&self.sites))
            .filter_map(|((unseen, foreign, shared), (&target, &site))| {
                let (caller, read) = site?;
                let (name, module) = (tcx.item_name(target), tcx.parent_module_from_def_id(caller));
                let owner = tcx.hir_enclosing_body_owner(read);
                let listed =
                    matches!(tcx.def_kind(owner), DefKind::Const | DefKind::AssocConst | DefKind::Static { .. }) && matches!(tcx.hir_node(read), Node::Expr(expr) if fn_item_value(cx, expr).is_some());
                (!listed
                    && !entry(cx, caller)
                    && !tcx.def_span(target).from_expansion()
                    && !exported(cx, target)
                    && !entry(cx, target)
                    && !find_attr!(tcx, target, Used { .. })
                    && !unseen.contains(&name)
                    && !(foreign.contains(&name) && shared.contains(&map.lookup_source_file(tcx.def_span(target).lo()).start_pos)))
                .then_some((target, caller, name, read, module, module == tcx.parent_module_from_def_id(target)))
            })
            .map(|(target, caller, name, read, module, co_located)| {
                let (scoped, recursive) = tcx
                    .hir_maybe_body_owned_by(target)
                    .and_then(|body| match body.value.kind {
                        ExprKind::Block(block, _) => Some((body, block.stmts)),
                        _ => None,
                    })
                    .into_iter()
                    .flat_map(|(body, statements)| statements.iter().map(move |statement| (body, statement)))
                    .fold((false, false), |(scoped, recursive), (body, statement)| match statement.kind {
                        StmtKind::Item(item) if tcx.def_kind(item.owner_id) == DefKind::Fn => {
                            let function = Res::Def(DefKind::Fn, item.owner_id.to_def_id());
                            let used = is_res_used(cx, function, body.id());
                            (scoped || used, recursive || (used && is_res_used(cx, function, tcx.hir_body_owned_by(item.owner_id.def_id).id())))
                        }
                        StmtKind::Let(binding)
                            if co_located
                                && !scoped
                                && matches!(binding.init, Some(Expr { kind: ExprKind::Closure(_), .. }))
                                && let PatKind::Binding(_, callback, ..) = binding.pat.kind =>
                            (is_local_used(cx, body.value, callback), recursive),
                        _ => (scoped, recursive),
                    });
                let native_protocol =
                    impl_owner(tcx, target.to_def_id()).and_then(Ty::ty_adt_def).is_some_and(|adt| adt.has_dtor(tcx)) && self.natives.get(&target).is_some_and(|natives| natives.len() > 1);
                (target, caller, name, read, module, co_located, scoped, recursive, native_protocol)
            })
            .collect::<Vec<_>>();
        let dispatched = staged
            .iter()
            .filter(|&&(_, _, _, _, _, co_located, scoped, ..)| !co_located || scoped)
            .flat_map(|&(target, _, _, read, _, co_located, ..)| {
                iter::once(read).chain(tcx.hir_parent_id_iter(read)).tuple_windows().map(move |(child, parent)| (target, co_located, child, parent, tcx.hir_node(parent))).take_while(
                    move |&(.., node)| !(matches!(node, Node::Item(_) | Node::ImplItem(_) | Node::TraitItem(_)) || co_located && matches!(node, Node::Expr(Expr { kind: ExprKind::Closure(_), .. }))),
                )
            })
            .flat_map(|(target, co_located, child, parent, node)| {
                match node {
                    Node::Arm(arm) if !co_located || arm.body.hir_id == child => Either::Left(
                        match tcx.parent_hir_node(parent) {
                            Node::Expr(Expr { kind: ExprKind::Match(scrutinee, arms, source), .. })
                                if !co_located || matches!(source, MatchSource::Normal | MatchSource::Postfix) && arms.len() > 1 =>
                                Some(Either::Left(*scrutinee)),
                            _ => None,
                        }
                        .into_iter(),
                    ),
                    Node::LetStmt(bound) if !co_located => Either::Left(bound.els.filter(|otherwise| otherwise.hir_id == child).and(bound.init).map(Either::Left).into_iter()),
                    Node::Block(block) if !co_located => Either::Right(block.stmts.iter().take_while(move |stmt| stmt.hir_id != child).map(Either::Right)),
                    _ => Either::Left(None.into_iter()),
                }
                .map(move |found| (target, co_located, found))
            })
            .filter_map(|(target, co_located, found)| match found {
                Either::Left(subject) | Either::Right(&Stmt { kind: StmtKind::Let(&LetStmt { els: Some(_), init: Some(subject), .. }), .. }) => Some((target, co_located, subject)),
                Either::Right(_) => None,
            })
            .filter(|&(_, co_located, subject)| {
                let outside = tcx.typeck(tcx.hir_enclosing_body_owner(subject.hir_id)).expr_ty(subject);
                owned_enum(outside.peel_refs()) || (!co_located && outside.walk().filter_map(GenericArg::as_type).any(owned_enum))
            })
            .map(|(target, ..)| target)
            .collect::<FxHashSet<_>>();
        staged
            .into_iter()
            .filter(|&(target, .., recursive, native_protocol)| !recursive && !native_protocol && !dispatched.contains(&target))
            .filter(|&(target, _, _, _, module, co_located, ..)| {
                co_located || {
                    struct Reach<'tcx> {
                        tcx: TyCtxt<'tcx>,
                        typeck: &'tcx TypeckResults<'tcx>,
                        module: DefId,
                        hidden: bool,
                    }
                    impl Reach<'_> {
                        fn read(&mut self, item: DefId) {
                            self.hidden = self.hidden
                                || item.as_local().is_some_and(|local| {
                                    !matches!(
                                        self.tcx.def_kind(local),
                                        DefKind::TyParam | DefKind::ConstParam | DefKind::LifetimeParam | DefKind::OpaqueTy | DefKind::AnonConst | DefKind::Closure | DefKind::Impl { .. }
                                    ) && !self.tcx.visibility(local).is_accessible_from(self.module, self.tcx)
                                });
                        }
                    }
                    impl<'tcx> Visitor<'tcx> for Reach<'tcx> {
                        type NestedFilter = nested_filter::OnlyBodies;

                        fn maybe_tcx(&mut self) -> TyCtxt<'tcx> { self.tcx }

                        fn visit_nested_body(&mut self, id: BodyId) {
                            let enclosing = mem::replace(&mut self.typeck, self.tcx.typeck_body(id));
                            self.visit_body(self.tcx.hir_body(id));
                            self.typeck = enclosing;
                        }

                        fn visit_path(&mut self, path: &rustc_hir::Path<'tcx>, _: HirId) {
                            path.segments.iter().map(|segment| segment.res).chain([path.res]).filter_map(MaybeDef::opt_def_id).for_each(|item| self.read(item));
                            intravisit::walk_path(self, path);
                        }

                        fn visit_expr(&mut self, ex: &'tcx Expr<'tcx>) {
                            let typeck = self.typeck;
                            match ex.kind {
                                ExprKind::MethodCall(..) => typeck.type_dependent_def_id(ex.hir_id).into_iter().for_each(|item| self.read(item)),
                                ExprKind::Field(..) => accessed_field(typeck, ex).into_iter().for_each(|item| self.read(item)),
                                _ => constructed(typeck, ex).into_iter().flat_map(|(_, fields)| fields).for_each(|(field, _)| self.read(field.did)),
                            }
                            intravisit::walk_expr(self, ex);
                        }

                        fn visit_pat(&mut self, p: &'tcx Pat<'tcx>) {
                            pattern_fields(self.typeck, p).for_each(|(field, _)| self.read(field));
                            intravisit::walk_pat(self, p);
                        }
                    }
                    let home = tcx.parent_module_from_def_id(target);
                    let held = match tcx.def_kind(target) {
                        DefKind::Fn | DefKind::AssocFn => Either::Left(signature(tcx, target.to_def_id()).inputs_and_output.iter()),
                        _ => Either::Right(iter::once(tcx.type_of(target).instantiate_identity().skip_normalization())),
                    };
                    let mut reach = Reach { tcx, typeck: tcx.typeck(target), module: module.to_def_id(), hidden: false };
                    !held.flat_map(Ty::walk).filter_map(GenericArg::as_type).filter_map(Ty::ty_adt_def).filter_map(|adt| adt.did().as_local()).any(|adt| tcx.parent_module_from_def_id(adt) == home)
                        && {
                            match tcx.hir_node_by_def_id(target) {
                                Node::Item(item) => reach.visit_item(item),
                                Node::ImplItem(item) => reach.visit_impl_item(item),
                                _ => (),
                            }
                            !reach.hidden
                        }
                }
            })
            .filter(|&(target, caller, _, read, ..)| {
                let exceeds: Option<bool> = try {
                    let reading = match tcx.hir_node(read) {
                        Node::Expr(expr) => Some(expr),
                        _ => None,
                    }?;
                    let call = match reading.kind {
                        ExprKind::MethodCall(..) => Some(reading),
                        _ => get_parent_expr(cx, reading).filter(|call| matches!(call.kind, ExprKind::Call(callee, _) if callee.hir_id == read)),
                    };
                    let body = tcx.hir_maybe_body_owned_by(caller)?;
                    let root = get_async_fn_body(tcx, body).unwrap_or(body.value).hir_id;
                    let enclosed = tcx
                        .hir_parent_iter(read)
                        .take_while(|&(node, _)| node != root)
                        .any(|(_, node)| matches!(node, Node::Expr(closure @ Expr { kind: ExprKind::Closure(_), .. }) if !closure.span.from_expansion()));
                    (enclosed || call.is_none() && fn_item_value(cx, reading).is_some()).then_some(())?;
                    let depth = levels(tcx, root, read)?;
                    let awaited = call
                        .and_then(|call| tcx.hir_parent_id_iter(call.hir_id).filter(|&parent| matches!(tcx.hir_node(parent), Node::Expr(_))).nth(1))
                        .is_some_and(|scrutinee| matches!(tcx.hir_node(scrutinee), Node::Expr(Expr { kind: ExprKind::Match(_, _, MatchSource::AwaitDesugar), .. })));
                    let wrapped = call.is_none() || tcx.asyncness(target).is_async() && !awaited;
                    depth + usize::from(wrapped) + deepest(tcx, target).map_or(0, |(levels, _)| levels) > NESTING_LIMIT
                };
                exceeds != Some(true)
            })
            .for_each(|(target, caller, name, read, ..)| {
                let caller_name = tcx.item_name(caller);
                emit(cx, SINGLE_READER, tcx.local_def_id_to_hir_id(target), tcx.def_span(target), format!("`{name}` has one reader, `{caller_name}`"), |diag| {
                    diag.span_note(tcx.hir_span(read), "read here").help(format!("rebuild `{caller_name}` to perform `{name}`'s steps in its chain and delete `{name}`"));
                });
            });
    }
}
