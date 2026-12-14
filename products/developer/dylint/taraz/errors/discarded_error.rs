use core::ops::ControlFlow;
use std::borrow::Cow;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::macros::matching_root_macro_call;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeResPath as _};
use clippy_utils::ty::{get_iterator_item_ty, is_copy};
use clippy_utils::usage::local_used_after_expr;
use clippy_utils::visitors::{Descend, contains_break_or_continue, find_all_ret_expressions, for_each_expr_without_closures, is_const_evaluatable, is_local_used};
use clippy_utils::{
    ExprUseNode, contains_return, eq_expr_value, fn_def_id, get_enclosing_block, get_expr_use_site, get_parent_expr, is_from_proc_macro, is_inside_always_const_context, peel_blocks, sym,
};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{Arm, Block, Expr, ExprKind, HirId, LetStmt, LocalSource, MatchSource, Node, Param, Pat, PatKind, Stmt, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{Ty, TyCtxt};
use rustc_span::{Span, Symbol};

use super::{Cause, body_output, failure_cause, receiver_and_arguments, singular, unread, untyped_kind};
use crate::{Shared, associated_trait, emit, expanded_externally, fn_item_value, is_error, path, paths, pointee, result_parts};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Discard {
    Fallback,
    Success,
    Absence,
    Unmatched,
    View,
    Iterated,
    Flattened,
    Statement,
    Unnamed,
}

#[derive(Clone, Copy)]
enum Gate {
    Always,
    Unread,
    Succeeds,
    Relayed,
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    exit_code: Option<DefId>,
    methods: FxHashMap<DefId, Option<(Discard, Gate)>>,
    query_results: FxHashSet<DefId>,
    inspect_err: Option<DefId>,
    reply: Option<DefId>,
}

lint! {
    Pass;
    DISCARDED_ERROR:
        "`Result` errors replaced by a non-saturating fallback, success, or `None`, skipped by a pattern or loop, tested into a `bool` outside a `bool` body, or dropped by a statement or `Err(_)`",
}

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        let methods: [(&[&str], _); _] = [
            (
                &[
                    "core::result::Result::unwrap_or",
                    "core::option::Option::unwrap_or",
                    "core::result::Result::unwrap_or_default",
                    "core::option::Option::unwrap_or_default",
                    "core::result::Result::map_or",
                    "core::option::Option::map_or",
                    "core::result::Result::map_or_default",
                    "core::option::Option::map_or_default",
                ],
                Some((Discard::Fallback, Gate::Always)),
            ),
            (
                &["core::result::Result::unwrap_or_else", "core::option::Option::unwrap_or_else", "core::result::Result::map_or_else", "core::option::Option::map_or_else"],
                Some((Discard::Fallback, Gate::Unread)),
            ),
            (
                &[
                    "core::result::Result::or",
                    "core::option::Option::or",
                    "core::option::Option::xor",
                    "core::option::Option::reduce",
                    "core::result::Result::or_else",
                    "core::option::Option::or_else",
                    "core::option::Option::get_or_try_insert_with",
                ],
                Some((Discard::Success, Gate::Succeeds)),
            ),
            (&["core::result::Result::ok"], Some((Discard::Absence, Gate::Relayed))),
            (
                &[
                    "core::result::Result::is_ok",
                    "core::option::Option::is_some",
                    "core::result::Result::is_err",
                    "core::option::Option::is_none",
                    "core::result::Result::is_ok_and",
                    "core::option::Option::is_some_and",
                    "core::option::Option::is_none_or",
                ],
                Some((Discard::View, Gate::Always)),
            ),
            (&["core::result::Result::is_err_and"], Some((Discard::View, Gate::Unread))),
            (
                &["core::result::Result::iter", "core::option::Option::iter", "core::result::Result::iter_mut", "core::option::Option::iter_mut", "core::iter::IntoIterator::into_iter"],
                Some((Discard::Iterated, Gate::Always)),
            ),
            (&["tokio::sync::broadcast::Sender::send", "tokio::sync::oneshot::Sender::send"], None),
        ];
        Self {
            exit_code: path(tcx, PathNS::Type, "std::process::ExitCode"),
            methods: methods.into_iter().flat_map(|(listed, classification)| paths(tcx, PathNS::Value, listed).into_iter().map(move |method| (method, classification))).collect(),
            query_results: paths(tcx, PathNS::Type, &["itertools::structs::ExactlyOneError", "itertools::structs::AllEqualValueError"]),
            inspect_err: path(tcx, PathNS::Value, "core::result::Result::inspect_err"),
            reply: path(tcx, PathNS::Type, "tokio::sync::oneshot::Sender"),
        }
    }

    fn query_result<'tcx>(&self, cx: &LateContext<'tcx>, error: Ty<'tcx>) -> bool { pointee(cx, error).opt_def_id().is_some_and(|result| self.query_results.contains(&result)) }

    fn failing<'tcx>(&self, cx: &LateContext<'tcx>, error: Ty<'tcx>) -> bool { !self.query_result(cx, error) && super::failing(cx, error) }

    fn settled<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> bool {
        matches!(fn_def_id(cx, expr).and_then(|method| self.methods.get(&method)), Some(None))
            || match expr.kind {
                ExprKind::MethodCall(_, _, arguments, _) | ExprKind::Call(_, arguments) => for_each_expr_without_closures(arguments, |part| match part.kind {
                    ExprKind::AddrOf(..) => ControlFlow::Continue(Descend::No),
                    _ if self.reply.is_some_and(|reply| cx.typeck_results().expr_ty(part).opt_def_id() == Some(reply)) => ControlFlow::Break(()),
                    _ => ControlFlow::Continue(Descend::Yes),
                })
                .is_some(),
                _ => false,
            }
            || associated_trait(cx.tcx, cx.tcx.hir_enclosing_body_owner(expr.hir_id).to_def_id()).is_lang_item(cx, LangItem::Drop)
    }

    fn failure<'tcx>(&self, cx: &LateContext<'tcx>, held: &'tcx Expr<'tcx>, site: &Expr<'_>) -> Option<Ty<'tcx>> {
        let (_, error) = result_parts(cx, cx.typeck_results().expr_ty_adjusted(held).peel_refs())?;
        let called = fn_def_id(cx, held);
        let viewed = match (called.map(|method| cx.tcx.item_name(method)), receiver_and_arguments(held)) {
            (Some(sym::as_ref | sym::as_mut | sym::as_deref | sym::as_deref_mut), Some((_, base, []))) if called.opt_parent(cx).opt_impl_ty(cx).is_diag_item(cx, sym::Result) => base,
            _ => held,
        };
        (self.failing(cx, error) && self.inspect_err.is_none_or(|inspect_err| called != Some(inspect_err)) && viewed.res_local_id().is_none_or(|local| !local_used_after_expr(cx, local, site)))
            .then_some(error)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn skipped(cx: &LateContext<'_>, pattern: &Pat<'_>, discard: Discard) -> bool {
    match pattern.kind {
        PatKind::Or(alternatives) => alternatives.iter().any(|alternative| skipped(cx, alternative, discard)),
        PatKind::TupleStruct(qpath, fields, _) =>
            cx.qpath_res(&qpath, pattern.hir_id).ctor_parent(cx).is_lang_item(cx, LangItem::ResultErr)
                && match fields {
                    [] | [Pat { kind: PatKind::Wild | PatKind::Binding(_, _, _, None), .. }] => true,
                    [Pat { kind: PatKind::Struct(named, [], Some(_)), hir_id, .. }] => !matches!(discard, Discard::Unnamed) && !matches!(cx.qpath_res(named, *hir_id), Res::Def(DefKind::Variant, _)),
                    _ => false,
                },
        _ => false,
    }
}

fn report<'tcx>(cx: &LateContext<'tcx>, node: HirId, span: Span, discard: Discard, label: &str, error: Ty<'tcx>) {
    const HANDLED: &str = "match the `Result`, handle each error the caller acts on, and return the rest with `?`";
    let error = with_forced_trimmed_paths!(error.to_string());
    let (message, help) = match discard {
        Discard::Fallback => (format!("`{label}` replaces `{error}` with a fallback value"), Cow::Borrowed(HANDLED)),
        Discard::Success => (format!("`{label}` turns `{error}` into success"), Cow::Borrowed(HANDLED)),
        Discard::Absence => (format!("`{label}` turns `{error}` into `None`"), Cow::Borrowed("return the `Result` with `?`, or convert its error into a caller variant with `map_err`")),
        Discard::Unmatched => (format!("pattern of `{label}` leaves `{error}` unmatched"), Cow::Borrowed(HANDLED)),
        Discard::View => (format!("`{label}` tests the `Result` and drops `{error}`"), Cow::Borrowed("match the `Result` and handle `Err` in place of the test")),
        Discard::Iterated => (format!("`{label}` iterates the `Result` and skips its `{error}`"), Cow::Borrowed(HANDLED)),
        Discard::Flattened =>
            (format!("`{label}` iterates results and skips each `{error}`"), Cow::Owned(format!("collect the results into `validated::Validated<Vec<_>, {error}>` and call `.ok()`"))),
        Discard::Statement => (format!("`{label}` drops a `Result` and its unhandled `{error}`"), Cow::Borrowed("match the `Result`, or return it with `?`")),
        Discard::Unnamed => (format!("`{label}` drops `{error}` without naming its type"), Cow::Borrowed("match the `Err` value by its type, `Err(<Type> { .. })`")),
    };
    emit(cx, DISCARDED_ERROR, node, span, message, |diag| {
        diag.help(help);
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let saturates = |call: &'tcx Expr<'tcx>| {
            let (method, (_, receiver, arguments)) = fn_def_id(cx, call).zip(receiver_and_arguments(call))?;
            let (cause, (held, _)) = failure_cause(cx, receiver).zip(result_parts(cx, cx.typeck_results().expr_ty_adjusted(receiver).peel_refs()))?;
            let edge = match cause {
                Cause::Above => held.numeric_min_and_max_as_bits(cx.tcx).map(|(_, max)| max),
                Cause::Below => Some(0),
                Cause::Layout => None,
            };
            let name = cx.tcx.item_name(method);
            let value = match (name, arguments) {
                (sym::unwrap_or | sym::map_or, [value, ..]) => Some(value),
                (sym::unwrap_or_else | sym::map_or_else, [handler, ..]) => unread(cx, handler),
                _ => None,
            };
            Some(value.map_or_else(
                || name == sym::unwrap_or_default && edge == Some(0),
                |value| {
                    let bounding = |site: &'tcx Expr<'tcx>| {
                        let bound = fn_def_id(cx, site)?;
                        let (_, base, limits) = receiver_and_arguments(site)?;
                        match (cx.tcx.item_name(bound), cause, limits) {
                            (sym::min, Cause::Above, [limit]) | (sym::max, Cause::Below, [limit]) | (sym::clamp, Cause::Above, [_, limit]) | (sym::clamp, Cause::Below, [limit, _])
                                if associated_trait(cx.tcx, bound).is_diag_item(cx, sym::Ord) && eq_expr_value(cx, call.span.ctxt(), limit, value) =>
                                Some(base),
                            (_, Cause::Above | Cause::Below | Cause::Layout, _) => None,
                        }
                    };
                    match arguments {
                        [_] =>
                            edge.is_some_and(|edge| ConstEvalCtxt::new(cx).eval(value) == Some(Constant::Int(edge)))
                                || get_parent_expr(cx, call).and_then(bounding).is_some_and(|base| base.hir_id == call.hir_id),
                        [_, Expr { kind: ExprKind::Closure(mapper), .. }] => {
                            let body = cx.tcx.hir_body(mapper.body);
                            match body.params {
                                [Param { pat: Pat { kind: PatKind::Binding(_, binding, _, None), .. }, .. }] =>
                                    bounding(peel_blocks(body.value)).is_some_and(|base| base.res_local_id() == Some(*binding)),
                                _ => false,
                            }
                        }
                        _ => false,
                    }
                },
            ))
        };
        let typeck = cx.typeck_results();
        let idle = |body: &Expr<'_>| match peel_blocks(body).kind {
            ExprKind::Block(Block { stmts: [], expr: None, .. }, _) | ExprKind::Tup([]) | ExprKind::Continue(_) | ExprKind::Ret(None) => true,
            ExprKind::Block(Block { stmts: [Stmt { kind: StmtKind::Semi(left), .. }], expr: None, .. }, _) => matches!(left.kind, ExprKind::Continue(_) | ExprKind::Ret(None)),
            _ => false,
        };
        let absent = |body: &Expr<'_>| peel_blocks(body).res(cx).ctor_parent(cx).is_lang_item(cx, LangItem::OptionNone);
        let fallback = |body: &'tcx Expr<'tcx>| !absent(body) && (is_const_evaluatable(cx.tcx, typeck, body) || fn_def_id(cx, peel_blocks(body)).is_diag_item(cx, sym::default_fn));
        let translated = |output: Ty<'tcx>| result_parts(cx, output).is_some_and(|(_, error)| is_error(cx, error) && untyped_kind(cx, error).is_none());
        let discarded = |relayed: Option<Ty<'tcx>>, call: &'tcx Expr<'tcx>| {
            let called = fn_def_id(cx, call)?;
            let (discard, gate) = (*self.methods.get(&called)?)?;
            let (span, receiver, arguments) = receiver_and_arguments(call)?;
            let error = relayed.or_else(|| self.failure(cx, receiver, call))?;
            match gate {
                Gate::Always => true,
                Gate::Unread => relayed.is_some() || arguments.first().is_some_and(|handler| unread(cx, handler).is_some()),
                Gate::Succeeds => arguments.first().is_some_and(|value| {
                    let body = unread(cx, value).unwrap_or_else(|| peel_blocks(value));
                    match relayed {
                        Some(_) => !find_all_ret_expressions(cx, body, |leaf| match leaf.kind {
                            ExprKind::Call(_, [argument]) =>
                                fn_def_id(cx, leaf).ctor_parent(cx).is_lang_item(cx, LangItem::ResultErr)
                                    && translated(typeck.expr_ty(leaf))
                                    && !contains_return(argument)
                                    && !contains_break_or_continue(argument),
                            _ => absent(leaf),
                        }),
                        None => fn_def_id(cx, body).ctor_parent(cx).is_lang_item(cx, LangItem::ResultOk),
                    }
                }),
                Gate::Relayed =>
                    matches!(get_expr_use_site(cx.tcx, typeck, call.span.ctxt(), call).use_node(cx), ExprUseNode::Return(_))
                        || get_parent_expr(cx, call).is_some_and(|parent| match parent.kind {
                            ExprKind::MethodCall(_, unwrapped, ..) =>
                                unwrapped.hir_id == call.hir_id
                                    && !(matches!(fn_def_id(cx, parent).opt_diag_name(cx), Some(sym::option_unwrap | sym::option_expect)) && is_inside_always_const_context(cx.tcx, call.hir_id)),
                            _ => fn_def_id(cx, parent).is_lang_item(cx, LangItem::TryTraitBranch),
                        }),
            }
            .then(|| (span.to(call.span.shrink_to_hi()), discard, cx.tcx.item_name(called), error, call))
        };
        let found = match expr.kind {
            ExprKind::Match(scrutinee, [Arm { pat: Pat { kind: PatKind::TupleStruct(..), .. }, .. }, ..], MatchSource::Normal)
                if let Some(call) = matching_root_macro_call(cx, expr.span, sym::matches_macro)
                    && !expanded_externally(cx, call.span)
                    && let Some(error) = self.failure(cx, scrutinee, expr) =>
                Some((call.span, Discard::View, Symbol::intern("matches!"), error, expr)),
            _ if expanded_externally(cx, expr.span) || is_from_proc_macro(cx, expr) => None,
            ExprKind::MethodCall(..) | ExprKind::Call(..)
                if let Some(found @ (.., error, _)) = discarded(None, expr)
                    && let Some((_, receiver, _)) = receiver_and_arguments(expr)
                    && saturates(expr) != Some(true) =>
                match (fn_def_id(cx, expr).is_diag_item(cx, sym::result_ok_method), singular(cx, error)) {
                    (true, singleton) if singleton || failure_cause(cx, receiver).is_some() || matches!(receiver.kind, ExprKind::Call(function, ..) if failure_cause(cx, function).is_some()) => cx
                        .tcx
                        .hir_parent_iter(expr.hir_id)
                        .try_fold(expr, |relayed, (_, node)| match node {
                            Node::Expr(parent @ Expr { kind: ExprKind::MethodCall(_, held, ..), .. })
                                if held.hir_id == relayed.hir_id
                                    && fn_def_id(cx, parent).is_some_and(|method| self.methods.contains_key(&method) || method.opt_parent(cx).opt_impl_ty(cx).is_diag_item(cx, sym::Option)) =>
                                match discarded(Some(error), parent) {
                                    None if typeck.expr_ty(parent).is_diag_item(cx, sym::Option) => ControlFlow::Continue(parent),
                                    None => ControlFlow::Break((!translated(typeck.expr_ty(parent))).then_some(found)),
                                    replaced @ Some(_) => ControlFlow::Break(replaced),
                                },
                            Node::Expr(branch @ Expr { kind: ExprKind::Call(..), .. })
                                if !singleton
                                    && fn_def_id(cx, branch).is_lang_item(cx, LangItem::TryTraitBranch)
                                    && !matches!(get_parent_expr(cx, branch), Some(Expr { kind: ExprKind::Match(_, _, MatchSource::TryDesugar(called)), .. }) if *called == branch.hir_id) =>
                                ControlFlow::Break(Some(found)),
                            _ => ControlFlow::Break(None),
                        })
                        .break_value()
                        .flatten(),
                    _ => Some(found),
                },
            ExprKind::Path(_)
                if fn_item_value(cx, expr).is_diag_item(cx, sym::result_ok_method)
                    && let Some((_, error)) = typeck.expr_ty(expr).fn_sig(cx.tcx).skip_binder().inputs().first().and_then(|&held| result_parts(cx, held))
                    && self.failing(cx, error)
                    && !singular(cx, error) =>
                Some((expr.span, Discard::Absence, Symbol::intern("Result::ok"), error, expr)),
            ExprKind::MethodCall(segment, viewed, [], _)
                if let ExprKind::MethodCall(view, source, [], _) = viewed.kind
                    && view.ident.name == sym::err
                    && fn_def_id(cx, viewed).opt_parent(cx).opt_impl_ty(cx).is_diag_item(cx, sym::Result)
                    && let Some(label) = match segment.ident.name {
                        sym::is_none => Some("err().is_none"),
                        sym::is_some => Some("err().is_some"),
                        _ => None,
                    }
                    && let Some(error) = self.failure(cx, source, expr) =>
                Some((viewed.span.with_lo(source.span.hi()).to(expr.span.shrink_to_hi()), Discard::View, Symbol::intern(label), error, expr)),
            ExprKind::MethodCall(segment, items, [], _)
                if segment.ident.name == sym::flatten
                    && fn_def_id(cx, expr).and_then(|method| associated_trait(cx.tcx, method)).is_diag_item(cx, sym::Iterator)
                    && let Some(item) = get_iterator_item_ty(cx, typeck.expr_ty_adjusted(items))
                    && let Some((_, error)) = result_parts(cx, item).filter(|&(_, error)| self.failing(cx, error)) =>
                Some((segment.ident.span.to(expr.span.shrink_to_hi()), Discard::Flattened, segment.ident.name, error, expr)),
            ExprKind::Call(_, [dropped])
                if fn_def_id(cx, expr).is_diag_item(cx, sym::mem_drop)
                    && !self.settled(cx, dropped)
                    && !is_copy(cx, typeck.expr_ty(dropped))
                    && let Some(error) = self.failure(cx, dropped, expr) =>
                Some((expr.span, Discard::Statement, sym::drop, error, expr)),
            ExprKind::If(condition, then, otherwise) => for_each_expr_without_closures(condition, |part| match part.kind {
                ExprKind::Let(tested)
                    if let Some(error) = self.failure(cx, tested.init, expr)
                        && let Some(discard) = match (tested.pat.kind, otherwise) {
                            (PatKind::TupleStruct(qpath, ..), _) if cx.qpath_res(&qpath, tested.pat.hir_id).ctor_parent(cx).is_lang_item(cx, LangItem::ResultOk) =>
                                otherwise.map_or(Some(Discard::Unmatched), |otherwise| fallback(otherwise).then_some(Discard::Fallback)),
                            (_, None) => (skipped(cx, tested.pat, Discard::Statement) && idle(then)).then_some(Discard::Statement),
                            (_, Some(_)) => None,
                        } =>
                    ControlFlow::Break((tested.span, discard, Symbol::intern("if let"), error, expr)),
                _ => ControlFlow::Continue(()),
            }),
            ExprKind::Match(scrutinee, arms, MatchSource::Normal) if let Some(error) = self.failure(cx, scrutinee, expr) =>
                arms.iter().filter(|arm| arm.guard.is_none() && skipped(cx, arm.pat, Discard::Statement)).find_map(|arm| {
                    idle(arm.body)
                        .then_some(Discard::Statement)
                        .or_else(|| fallback(arm.body).then_some(Discard::Fallback))
                        .map(|discard| (arm.span, discard, Symbol::intern("Err(_) =>"), error, expr))
                }),
            _ => None,
        };
        if let Some((span, discard, label, error, site)) = found
            && match discard {
                Discard::View => !body_output(cx, cx.tcx.hir_enclosing_body_owner(site.hir_id)).is_some_and(Ty::is_bool),
                Discard::Absence => true,
                Discard::Fallback | Discard::Success | Discard::Unmatched | Discard::Iterated | Discard::Flattened | Discard::Statement | Discard::Unnamed =>
                    self.exit_code.is_none_or(|exit_code| typeck.expr_ty(site).opt_def_id() != Some(exit_code)),
            }
        {
            report(cx, site.hir_id, span, discard, label.as_str(), error);
        }
    }

    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if let Some(init) = local.init
            && !expanded_externally(cx, local.span.source_callsite())
            && let Some((discard, label, error)) = match (self.failure(cx, init, init), local.pat.kind, local.els) {
                (Some(error), PatKind::Wild, None) if matches!(local.source, LocalSource::AssignDesugar) => Some((Discard::Statement, Cow::Borrowed("_ ="), error)),
                (Some(error), PatKind::Binding(_, binding, ident, None), None) if get_enclosing_block(cx, local.hir_id).is_some_and(|block| !is_local_used(cx, block, binding)) =>
                    Some((Discard::Statement, Cow::Owned(format!("let {ident}")), error)),
                (Some(error), PatKind::TupleStruct(qpath, ..), Some(_)) if cx.qpath_res(&qpath, local.pat.hir_id).ctor_parent(cx).is_lang_item(cx, LangItem::ResultOk) =>
                    Some((Discard::Unmatched, Cow::Borrowed("let Ok(..) else"), error)),
                (failure, PatKind::Or(_), None) => match failure {
                    Some(error) => Some((Discard::Statement, error)),
                    None => result_parts(cx, cx.typeck_results().expr_ty(init)).filter(|&(_, error)| error.is_adt() && !self.query_result(cx, error)).map(|(_, error)| (Discard::Unnamed, error)),
                }
                .filter(|&(discard, _)| skipped(cx, local.pat, discard))
                .map(|(discard, error)| (discard, Cow::Borrowed("let (.. | Err(_))"), error)),
                _ => None,
            }
            && !(matches!(discard, Discard::Statement) && self.settled(cx, init))
        {
            report(cx, local.hir_id, local.span.source_callsite(), discard, &label, error);
        }
    }
}
