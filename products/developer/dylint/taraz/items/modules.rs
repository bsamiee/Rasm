use core::fmt::Display;
use core::ops::ControlFlow;
use core::{iter, mem};
use std::ffi::OsStr;
use std::io::{self, ErrorKind};
use std::path::{self, Path, PathBuf};
use std::sync::Arc;

use cargo_metadata::MetadataCommand;
use clippy_utils::res::{MaybeDef, MaybeResPath as _};
use clippy_utils::visitors::{for_each_expr_without_closures, is_local_used, is_res_used};
use clippy_utils::{desugar_await, get_async_fn_body, peel_blocks_with_stmt, peel_hir_expr_refs, tokenize_with_text};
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
use rustc_hir::{Body, BodyId, CRATE_HIR_ID, Expr, ExprKind, FnDecl, HirId, Item, ItemKind, LocalSource, MatchSource, Node, Pat, PatExprKind, PatKind, StmtKind};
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
    accessed_field, awaited_output, constructed, emit, entry, expanded_externally, exported, fn_item_value, generated, impl_owner, in_test, item_path, parameter, pattern_fields, signature,
    workspace_def,
};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Pass {
    sites: FxIndexMap<LocalDefId, Option<(LocalDefId, HirId)>>,
    forwards: FxHashSet<HirId>,
}

lint!(default Pass;
    ORPHAN_MODULE: "source files and `mod.rs` folders in a module's folder that no module of the package declares and no Cargo target names",
    SINGLE_READER: "crate-private free items and inherent methods with one reference site and no declaration or dispatch that ties them to their module",
    FORWARDING_FUNCTION: "functions and inherent methods that forward their inputs and output without adapting them or fixing a generic choice"
);

impl Pass {
    fn reference(&mut self, cx: &LateContext<'_>, target: Option<DefId>, node: HirId) {
        let tcx = cx.tcx;
        if let Some(target) = target
            .and_then(DefId::as_local)
            .filter(|&target| match tcx.def_kind(target) {
                DefKind::Fn | DefKind::Const | DefKind::Static { nested: false, .. } => tcx.def_kind(tcx.local_parent(target)) == DefKind::Mod,
                DefKind::AssocFn => tcx.inherent_impl_of_assoc(target.to_def_id()).is_some(),
                _ => false,
            })
            .filter(|target| self.sites.get(target).is_none_or(Option::is_some))
        {
            let owner = tcx.hir_enclosing_body_owner(node);
            let reader = match tcx.def_kind(owner) {
                DefKind::AnonConst => tcx
                    .hir_parent_iter(tcx.local_def_id_to_hir_id(owner))
                    .find_map(|(parent, found)| match found {
                        Node::Expr(_) => Some(Some(tcx.hir_enclosing_body_owner(parent))),
                        _ => found.associated_body().map(|_| None),
                    })
                    .flatten()
                    .filter(|&reader| tcx.def_kind(reader) != DefKind::AnonConst),
                _ => Some(owner),
            };
            match reader.map(|reader| tcx.typeck_root_def_id_local(reader)) {
                Some(reader) if !expanded_externally(cx, tcx.hir_span(node)) && !generated(cx, node) && !self.forwards.contains(&node) =>
                    _ = (reader != target).then(|| {
                        let site = (reader, node);
                        _ = self.sites.entry(target).and_modify(|prior| *prior = prior.filter(|&held| held == site)).or_insert(Some(site));
                    }),
                _ => _ = self.sites.insert(target, None),
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let forwarded = || {
            (!matches!(kind, FnKind::Closure)).then_some(())?;
            let owner = function;
            let tcx = cx.tcx;
            let typeck = cx.typeck_results();
            let asynchronous = tcx.asyncness(owner).is_async();
            let result = peel_blocks_with_stmt(if asynchronous { get_async_fn_body(tcx, body)? } else { body.value });
            let call = if asynchronous { desugar_await(result)? } else { result };
            let moved = match body.value.kind {
                ExprKind::Closure(closure) if asynchronous && let ExprKind::Block(block, _) = tcx.hir_body(closure.body).value.kind => block.stmts,
                _ => &[],
            };
            let unchanged = |held| tcx.normalize_erasing_regions(TypingEnv::post_analysis(tcx, owner), Unnormalized::new(tcx.erase_and_anonymize_regions(held)));
            let contract = signature(tcx, owner.to_def_id());
            let position = |argument: &Expr<'_>| {
                let forwarded = peel_hir_expr_refs(argument).0;
                let position = parameter(body, forwarded).or_else(|| {
                    let local = forwarded.res_local_id()?;
                    moved.iter().find_map(|stmt| match stmt.kind {
                        StmtKind::Let(binding) if matches!(binding.source, LocalSource::AsyncFn) && binding.pat.hir_id == local => parameter(body, binding.init?),
                        _ => None,
                    })
                })?;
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
            (callee != owner.to_def_id()
                && arguments.map(position).sorted().eq((0..body.params.len()).map(Some))
                && unchanged(typeck.expr_ty(result)) == unchanged(awaited_output(tcx, owner.to_def_id()))
                && (!target.safety().is_unsafe() || contract.safety().is_unsafe())
                && (tracks_caller(tcx.hir_enclosing_body_owner(call.hir_id).to_def_id())
                    || !tracks_caller(callee)
                        && (tcx.trait_of_assoc(callee).is_none()
                            || ty::Instance::try_resolve(tcx, cx.typing_env(), callee, generics).is_ok_and(|resolved| resolved.is_some_and(|instance| !instance.def.requires_caller_location(tcx)))))
                && (!exported(cx, owner) || callee.as_local().is_none_or(|callee| exported(cx, callee)))
                && generics.iter().enumerate().all(|(index, argument)| {
                    !selected(argument)
                        || u32::try_from(index).is_ok_and(|index| {
                            target.inputs().iter().any(|&input| {
                                let mut parts = tcx.expand_free_alias_tys(input).walk();
                                iter::from_fn(|| {
                                    let part = parts.next()?;
                                    _ = (part.as_type().is_some_and(|held| matches!(held.kind(), ty::Alias(..)))
                                        || part.as_const().is_some_and(|held| matches!(held.kind(), ty::ConstKind::Alias(..))))
                                    .then(|| parts.skip_current_subtree());
                                    Some(part.kind())
                                })
                                .any(|part| match part {
                                    GenericArgKind::Type(held) => matches!(held.kind(), ty::Param(parameter) if parameter.index == index),
                                    GenericArgKind::Const(held) => matches!(held.kind(), ty::ConstKind::Param(parameter) if parameter.index == index),
                                    GenericArgKind::Lifetime(_) => false,
                                })
                            })
                        })
                }))
            .then_some((call, callee))
        };
        forwarded().into_iter().for_each(|(call, callee)| {
            self.forwards.insert(if let ExprKind::Call(path, _) = call.kind { path.hir_id } else { call.hir_id });
            let tcx = cx.tcx;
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
        let target = match expr.kind {
            ExprKind::Path(qpath) => cx.qpath_res(&qpath, expr.hir_id).opt_def_id(),
            ExprKind::MethodCall(..) => cx.typeck_results().type_dependent_def_id(expr.hir_id),
            _ => None,
        };
        self.reference(cx, target, expr.hir_id);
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
                                    let default = (!direct).then(|| self.relative.map_or_else(|| self.directory.to_path_buf(), |relative| self.directory.join(relative.as_str())).join(name.as_str()));
                                    iter::chain(explicit, default).for_each(|directory| {
                                        let mut inner = Modules { psess: self.psess, directory: &directory, relative: None, paths: self.paths };
                                        items.iter().for_each(|nested| inner.visit_item(nested));
                                    });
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
        let root = map.lookup_source_file(tcx.def_span(CRATE_DEF_ID).lo());
        walk.modules.insert(root.start_pos, true);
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
                Some((Arc::clone(file), path, siblings))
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
                .filter_map(|((file, path, siblings), _)| Some((Arc::clone(file), if (*siblings)? { path.parent()?.to_path_buf() } else { path.with_extension("") })))
                .collect::<Vec<_>>();
            let starts = iter::zip(&own, &ids).map(|((file, _, _), (resolved, _, _))| (resolved.clone(), file.start_pos)).collect::<FxHashMap<_, _>>();
            let mut known = ids.into_iter().collect::<FxHashSet<_>>();
            let rooted = local(&root.name).map(path::absolute).transpose().inspect_err(|error| failed(error)).ok()?;
            let metadata = MetadataCommand::new().no_deps().exec().inspect_err(|error| failed(error)).ok()?;
            let package = metadata
                .packages
                .iter()
                .find(|package| package.targets.iter().any(|target| rooted.as_deref() == Some(target.src_path.as_std_path())))
                .ok_or_else(|| format!("no package of the workspace at `{}` names this crate root as a target", metadata.workspace_root))
                .inspect_err(|error| failed(error))
                .ok()?;
            let targets = package.targets.iter().map(|target| identity(target.src_path.as_std_path(), true)).collect::<io::Result<Vec<_>>>().inspect_err(|error| failed(error)).ok()?;
            let siblings = targets
                .iter()
                .filter(|id| !known.contains(*id))
                .map(|(sibling, ..)| map.load_file(sibling).map(|file| (file, sibling.clone(), Some(true), false)))
                .collect::<io::Result<Vec<_>>>()
                .inspect_err(|error| failed(error))
                .ok()?;
            let mut pending = iter::chain(siblings, own.into_iter().map(|(file, path, sibling_modules)| (file, path, sibling_modules, true))).collect::<Vec<_>>();
            known.extend(targets);
            let (mut unseen, mut foreign, mut shared) = (FxHashSet::default(), FxHashSet::default(), FxHashSet::default());
            iter::from_fn(|| {
                let (source_file, source_path, sibling_modules, walked) = pending.pop()?;
                let source = source_file.src.as_deref();
                source.into_iter().for_each(|source| {
                    let names = tokenize_with_text(source)
                        .filter(|(kind, ..)| matches!(kind, TokenKind::Ident | TokenKind::RawIdent))
                        .map(|(_, text, span)| (text.trim_prefix(RAW_IDENTIFIER_PREFIX), span.end));
                    if walked {
                        unseen.extend(
                            names.filter(|&(name, end)| !walk.seen.contains(&source_file.absolute_position(RelativeBytePos::from_usize(end - name.len())))).map(|(name, _)| Symbol::intern(name)),
                        );
                    } else {
                        foreign.extend(names.map(|(name, _)| Symbol::intern(name)));
                    }
                });
                Some(source.zip(sibling_modules).map_or(Some(()), |(source, sibling_modules)| {
                    let relative = source_path.file_stem().filter(|_| !sibling_modules).and_then(OsStr::to_str).map(Ident::from_str);
                    module_paths(&parser, source_file.name.clone(), &source_path, relative, source)?.into_iter().try_for_each(|(candidate, uses_sibling_modules)| {
                        let id = match identity(&candidate, uses_sibling_modules) {
                            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
                            resolved => resolved.map(Some),
                        }
                        .inspect_err(|error| failed(error))
                        .ok()?;
                        id.map_or(Some(()), |id| {
                            shared.extend((!walked).then(|| starts.get(&id.0).copied()).flatten());
                            match known.insert(id).then(|| map.load_file(&candidate)) {
                                Some(Ok(file)) => {
                                    pending.push((file, candidate, Some(uses_sibling_modules), walked));
                                    Some(())
                                }
                                Some(Err(error)) if error.kind() != ErrorKind::NotFound => {
                                    failed(&error);
                                    None
                                }
                                Some(Err(_)) | None => Some(()),
                            }
                        })
                    })
                }))
            })
            .try_for_each(core::convert::identity)?;
            (folders, known, unseen, foreign, shared)
        };
        scanned.into_iter().for_each(|(folders, known, unseen, foreign, shared)| {
            const EXTENSION: &str = "rs";
            let declared = known.into_iter().map(|(path, _, _)| path).collect::<FxHashSet<_>>();
            folders.into_iter().for_each(|(file, folder)| {
                let first = file.src.as_ref().and_then(|source| source.chars().next()).map_or_default(char::len_utf8);
                let span = Span::with_root_ctxt(file.start_pos, file.absolute_position(RelativeBytePos::from_usize(first)));
                let report = |message: String| emit(cx, ORPHAN_MODULE, CRATE_HIR_ID, span, message, |_| ());
                match fs_err::read_dir(folder).and_then(|entries| entries.map(|entry| entry.map(|entry| entry.path())).collect::<Result<Vec<_>, _>>()) {
                    Ok(entries) =>
                        entries.into_iter().sorted().map(|entry| if entry.extension().is_none_or(|extension| extension != EXTENSION) { (true, entry.join("mod.rs")) } else { (false, entry) }).for_each(
                            |(nested, module)| match fs_err::canonicalize(&module) {
                                Ok(physical) if declared.contains(dunce::simplified(&physical)) => (),
                                Ok(_) => report(format!("`{}` sits in this module's folder with no module declaring it, declare it here or delete it", module.display())),
                                Err(error) if nested && matches!(error.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => (),
                                Err(error) => report(error.to_string()),
                            },
                        ),
                    Err(error) if error.kind() == ErrorKind::NotFound => {}
                    Err(error) => report(error.to_string()),
                }
            });
            self.sites
                .iter()
                .filter_map(|(&target, &site)| {
                    let (caller, read) = site?;
                    let (name, module) = (tcx.item_name(target), tcx.parent_module_from_def_id(caller));
                    let co_located = module == tcx.parent_module_from_def_id(target);
                    let owner = tcx.hir_enclosing_body_owner(read);
                    let listed = matches!(tcx.def_kind(owner), DefKind::Const | DefKind::AssocConst | DefKind::Static { .. })
                        && matches!(tcx.hir_node(read), Node::Expr(expr) if fn_item_value(cx, expr).is_some());
                    (!listed
                        && !entry(cx, caller)
                        && !tcx.def_span(target).from_expansion()
                        && !exported(cx, target)
                        && !entry(cx, target)
                        && !find_attr!(tcx, target, Used { .. })
                        && !unseen.contains(&name)
                        && !(foreign.contains(&name) && shared.contains(&map.lookup_source_file(tcx.def_span(target).lo()).start_pos)))
                    .then_some(())?;
                    let native_protocol = impl_owner(tcx, target.to_def_id()).and_then(Ty::ty_adt_def).is_some_and(|adt| adt.has_dtor(tcx))
                        && tcx.hir_maybe_body_owned_by(target).is_some_and(|body| {
                            let mut first = None;
                            for_each_expr_without_closures(body.value, |expr| match expr.kind {
                                ExprKind::Call(function, _)
                                    if let Some(native) = function.basic_res().opt_def_id()
                                        && tcx.def_kind(tcx.parent(native)) == DefKind::ForeignMod
                                        && *first.get_or_insert(native) != native =>
                                    ControlFlow::Break(()),
                                _ => ControlFlow::Continue(()),
                            })
                            .is_some()
                        });
                    let enumerated = |subject: &Expr<'_>| {
                        let outside = tcx.typeck(tcx.hir_enclosing_body_owner(subject.hir_id)).expr_ty(subject);
                        let owned_enum = |part: Ty<'_>| part.ty_adt_def().is_some_and(|adt| adt.is_enum() && workspace_def(cx, adt.did()));
                        owned_enum(outside.peel_refs()) || (!co_located && outside.walk().filter_map(GenericArg::as_type).any(owned_enum))
                    };
                    let (scoped, recursive) = tcx.hir_maybe_body_owned_by(target).map_or((false, false), |body| match body.value.kind {
                        ExprKind::Block(block, _) => block.stmts.iter().fold((false, false), |(scoped, recursive), statement| match statement.kind {
                            StmtKind::Item(item) if tcx.def_kind(item.owner_id) == DefKind::Fn => {
                                let function = Res::Def(DefKind::Fn, item.owner_id.to_def_id());
                                let used = is_res_used(cx, function, body.id());
                                (scoped || used, recursive || (used && tcx.hir_maybe_body_owned_by(item.owner_id.def_id).is_some_and(|nested| is_res_used(cx, function, nested.id()))))
                            }
                            StmtKind::Let(binding)
                                if co_located
                                    && !scoped
                                    && matches!(binding.init, Some(Expr { kind: ExprKind::Closure(_), .. }))
                                    && let PatKind::Binding(_, callback, ..) = binding.pat.kind =>
                                (is_local_used(cx, body.value, callback), recursive),
                            _ => (scoped, recursive),
                        }),
                        _ => (false, false),
                    });
                    let dispatched = (!co_located || scoped)
                        && iter::once(read)
                            .chain(tcx.hir_parent_id_iter(read))
                            .tuple_windows()
                            .map(|(child, parent)| (child, parent, tcx.hir_node(parent)))
                            .take_while(|(_, _, node)| {
                                !(matches!(node, Node::Item(_) | Node::ImplItem(_) | Node::TraitItem(_)) || co_located && matches!(node, Node::Expr(Expr { kind: ExprKind::Closure(_), .. })))
                            })
                            .any(|(child, parent, node)| match node {
                                Node::Arm(arm) if !co_located || arm.body.hir_id == child =>
                                    matches!(tcx.parent_hir_node(parent), Node::Expr(Expr { kind: ExprKind::Match(scrutinee, arms, source), .. })
                                    if (!co_located || matches!(source, MatchSource::Normal | MatchSource::Postfix) && arms.len() > 1) && enumerated(scrutinee)),
                                Node::LetStmt(bound) if !co_located => bound.els.is_some_and(|otherwise| otherwise.hir_id == child) && bound.init.is_some_and(enumerated),
                                Node::Block(block) if !co_located => block
                                    .stmts
                                    .iter()
                                    .take_while(|stmt| stmt.hir_id != child)
                                    .any(|stmt| matches!(stmt.kind, StmtKind::Let(bound) if bound.els.is_some() && bound.init.is_some_and(enumerated))),
                                _ => false,
                            });
                    let movable = || {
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
                        let operation = held
                            .flat_map(Ty::walk)
                            .filter_map(GenericArg::as_type)
                            .any(|ty| ty.ty_adt_def().and_then(|adt| adt.did().as_local()).is_some_and(|adt| tcx.parent_module_from_def_id(adt) == home));
                        let mut reach = Reach { tcx, typeck: tcx.typeck(target), module: module.to_def_id(), hidden: false };
                        !operation && {
                            match tcx.hir_node_by_def_id(target) {
                                Node::Item(item) => reach.visit_item(item),
                                Node::ImplItem(item) => reach.visit_impl_item(item),
                                _ => (),
                            }
                            !reach.hidden
                        }
                    };
                    (!recursive && !dispatched && !native_protocol && (co_located || movable())).then_some((target, caller, name, tcx.hir_span(read)))
                })
                .for_each(|(target, caller, name, read)| {
                    let caller_name = tcx.item_name(caller);
                    emit(cx, SINGLE_READER, tcx.local_def_id_to_hir_id(target), tcx.def_span(target), format!("`{name}` has one reader, `{caller_name}`"), |diag| {
                        diag.span_note(read, "read here").help(format!("rebuild `{caller_name}` to perform `{name}`'s steps in its chain and delete `{name}`"));
                    });
                });
        });
    }
}
