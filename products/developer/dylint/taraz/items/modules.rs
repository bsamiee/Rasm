use core::iter;

use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::{is_local_used, is_res_used};
use clippy_utils::{desugar_await, get_async_fn_body, get_parent_expr, peel_blocks_with_stmt, peel_hir_expr_refs};
use itertools::{Either, Itertools as _};
use rustc_attr_ir::find_attr;
use rustc_data_structures::fx::{FxHashMap, FxHashSet, FxIndexMap};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::FnKind;
use rustc_hir::{Body, CRATE_HIR_ID, Expr, ExprKind, FnDecl, HirId, LetStmt, LocalSource, MatchSource, Node, Pat, PatExprKind, PatKind, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
use rustc_middle::ty::{self, GenericArg, GenericArgKind, Ty, TypingEnv, Unnormalized};
use rustc_span::Span;

use self::files::Sources;
use self::visibility::Reach;
use crate::bodies::{NESTING_LIMIT, deepest, fn_item_value, levels};
use crate::definitions::{impl_owner, item_path};
use crate::origins::{entry, expanded_externally, exported, generated, in_test, workspace_def};
use crate::report::emit;
use crate::types::{awaited_output, signature};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn dispatched<'tcx>(cx: &LateContext<'tcx>, read: HirId, co_located: bool) -> bool {
    let tcx = cx.tcx;
    let initialized = |stmt: &rustc_hir::Stmt<'tcx>| match stmt.kind {
        StmtKind::Let(&LetStmt { els: Some(_), init, .. }) => init,
        _ => None,
    };
    let owned_enum = |part: Ty<'_>| part.ty_adt_def().is_some_and(|adt| adt.is_enum() && workspace_def(cx, adt.did()));
    iter::once(read)
        .chain(tcx.hir_parent_id_iter(read))
        .tuple_windows()
        .map(|(child, parent)| (child, parent, tcx.hir_node(parent)))
        .take_while(|&(.., node)| !(matches!(node, Node::Item(_) | Node::ImplItem(_) | Node::TraitItem(_)) || co_located && matches!(node, Node::Expr(Expr { kind: ExprKind::Closure(_), .. }))))
        .flat_map(|(child, parent, node)| match node {
            Node::Arm(arm) if !co_located || arm.body.hir_id == child => Either::Left(
                match tcx.parent_hir_node(parent) {
                    Node::Expr(Expr { kind: ExprKind::Match(scrutinee, arms, source), .. }) if !co_located || matches!(source, MatchSource::Normal | MatchSource::Postfix) && arms.len() > 1 =>
                        Some(*scrutinee),
                    _ => None,
                }
                .into_iter(),
            ),
            Node::LetStmt(bound) if !co_located => Either::Left(bound.els.filter(|otherwise| otherwise.hir_id == child).and(bound.init).into_iter()),
            Node::Block(block) if !co_located => Either::Right(block.stmts.iter().take_while(move |stmt| stmt.hir_id != child).filter_map(initialized)),
            _ => Either::Left(None.into_iter()),
        })
        .any(|subject| {
            let outside = tcx.typeck(tcx.hir_enclosing_body_owner(subject.hir_id)).expr_ty(subject);
            owned_enum(outside.peel_refs()) || (!co_located && outside.walk().filter_map(GenericArg::as_type).any(owned_enum))
        })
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
            let (callee, generics, receiver, arguments) = match call.kind {
                _ if call.span.from_expansion() => None,
                ExprKind::Call(&Expr { kind: ExprKind::Path(qpath), hir_id, .. }, arguments) if let Res::Def(DefKind::Fn | DefKind::AssocFn, callee) = typeck.qpath_res(&qpath, hir_id) =>
                    Some((callee, typeck.node_args(hir_id), None, arguments)),
                ExprKind::MethodCall(_, receiver, arguments, _) => Some((typeck.type_dependent_def_id(call.hir_id)?, typeck.node_args(call.hir_id), Some(receiver), arguments)),
                _ => None,
            }?;
            (callee != function.to_def_id() && arguments.len() + usize::from(receiver.is_some()) == body.params.len()).then_some(())?;
            let moved = match body.value.kind {
                ExprKind::Closure(closure) if asynchronous && let ExprKind::Block(block, _) = tcx.hir_body(closure.body).value.kind => block.stmts,
                _ => &[],
            }
            .iter()
            .filter_map(|stmt| match stmt.kind {
                StmtKind::Let(binding) if matches!(binding.source, LocalSource::AsyncFn) => Some((binding.pat.hir_id, binding.init?.res_local_id()?)),
                _ => None,
            })
            .collect::<FxHashMap<_, _>>();
            let environment = TypingEnv::post_analysis(tcx, function);
            let unchanged = |held| tcx.normalize_erasing_regions(environment, Unnormalized::new(tcx.erase_and_anonymize_regions(held)));
            let contract = signature(tcx, function.to_def_id());
            let mut inputs = body.params.iter().map(|parameter| parameter.pat.hir_id).zip(contract.inputs().iter().copied()).collect::<FxHashMap<_, _>>();
            let forwarded = |argument: &Expr<'_>| {
                let local = peel_hir_expr_refs(argument).0.res_local_id()?;
                let input = inputs.remove(moved.get(&local).unwrap_or(&local))?;
                (unchanged(typeck.expr_ty_adjusted(argument)) == unchanged(input)).then_some(())
            };
            iter::chain(receiver, arguments).try_for_each(forwarded)?;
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
            (unchanged(typeck.expr_ty(result)) == unchanged(awaited_output(tcx, function.to_def_id()))
                && contract.abi() == target.abi()
                && contract.c_variadic() == target.c_variadic()
                && (!target.safety().is_unsafe() || contract.safety().is_unsafe())
                && (tracks_caller(tcx.hir_enclosing_body_owner(call.hir_id).to_def_id())
                    || !tracks_caller(callee)
                        && (tcx.trait_of_assoc(callee).is_none()
                            || matches!(ty::Instance::try_resolve(tcx, cx.typing_env(), callee, generics), Ok(Some(instance)) if !instance.def.requires_caller_location(tcx))))
                && (!exported(cx, function) || callee.as_local().is_none_or(|callee| exported(cx, callee)))
                && generics.iter().enumerate().all(|(index, argument)| !selected(argument) || u32::try_from(index).is_ok_and(|index| inferred.contains(&index))))
            .then_some((call, callee))?
        };
        self.forwards.extend(forwarded.map(|(call, _)| match call.kind {
            ExprKind::Call(path, _) => path.hir_id,
            _ => call.hir_id,
        }));
        let node = tcx.local_def_id_to_hir_id(function);
        forwarded
            .filter(|_| {
                !span.from_expansion()
                    && tcx.trait_impl_of_assoc(function.to_def_id()).is_none()
                    && tcx.trait_of_assoc(function.to_def_id()).is_none()
                    && !entry(cx, function)
                    && !tcx.codegen_fn_attrs(function).contains_extern_indicator()
                    && !generated(cx, node)
                    && !in_test(tcx, node)
            })
            .into_iter()
            .for_each(|(call, callee)| {
                let (name, target) = (item_path(cx, function.to_def_id()), item_path(cx, callee));
                emit(cx, FORWARDING_FUNCTION, node, tcx.def_span(function), format!("`{name}` passes its parameters unchanged to `{target}`"), |diag| {
                    diag.span_note(call.span, "forwarded here");
                    diag.help(format!("call `{target}` at each call site of `{name}` and delete `{name}`"));
                });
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
        let tcx = cx.tcx;
        let symbols = self.sites.iter().filter_map(|(&target, site)| site.map(|_| tcx.item_name(target))).collect::<FxHashSet<_>>();
        let names = symbols.iter().map(|name| (name.as_str(), *name)).collect();
        let sources = Sources::read(cx, &names);
        sources.iter().flat_map(Sources::undeclared).for_each(|(span, found)| {
            let message =
                found.map_or_else(|error| error.to_string(), |module| format!("`{}` sits in this module's folder with no module declaring it, declare it here or delete it", module.display()));
            emit(cx, ORPHAN_MODULE, CRATE_HIR_ID, span, message, |_| ());
        });
        sources
            .iter()
            .flat_map(|files| iter::repeat(files).zip(&self.sites))
            .filter_map(|(files, (&target, &site))| {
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
                    && !files.references(tcx, target, name))
                .then_some((target, caller, name, read, module, module == tcx.parent_module_from_def_id(target)))
            })
            .filter(|&(target, _, _, read, _, co_located)| {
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
                !recursive && !native_protocol && (co_located && !scoped || !dispatched(cx, read, co_located))
            })
            .filter(|&(target, _, _, _, module, co_located)| co_located || Reach::movable(tcx, target, module.to_def_id()))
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

mod files;
mod visibility;
