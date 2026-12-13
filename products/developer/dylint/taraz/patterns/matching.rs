use core::iter;
use core::ops::ControlFlow;

use clippy_utils::macros::{FormatArgsStorage, PanicCall, find_assert_args, matching_root_macro_call, root_macro_call_first_node};
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::ty::{has_debug_impl, is_copy};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{eq_expr_value, fn_def_id, get_parent_expr, sym};
use itertools::{Either, Itertools as _};
use rustc_attr_ir::RustcVersion;
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashMap;
use rustc_hir::def::Res;
use rustc_hir::def_id::DefId;
use rustc_hir::{Arm, BinOp, BinOpKind, ByRef, Expr, ExprKind, PatKind, Path, QPath, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::adjustment::{Adjust, DerefAdjustKind};

use crate::macros::has_temporary_drop;
use crate::{Gate, emit, expanded_externally, in_test, path};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    format_args: FormatArgsStorage,
    assertions: FxHashMap<DefId, (DefId, Gate)>,
}

lint! {
    Pass;
    ASSERT_MATCHES: "asserting a pattern through a boolean when the subject supports native pattern assertion",
    CHAINED_MATCHES: "repeated native pattern tests over the same stable subject",
}

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, format_args: FormatArgsStorage, msrv: Option<RustcVersion>) -> Self {
        Self {
            format_args,
            assertions: [(sym::assert_macro, "core::assert_matches"), (sym::debug_assert_macro, "core::debug_assert_matches")]
                .into_iter()
                .filter_map(|(original, replacement)| {
                    let original = tcx.get_diagnostic_item(original)?;
                    let replacement = path(tcx, PathNS::Macro, replacement)?;
                    let gate = Gate::item(tcx, msrv, Some(replacement));
                    gate.open().then_some((original, (replacement, gate)))
                })
                .collect(),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let matched = |test: &'tcx Expr<'tcx>| match test.peel_drop_temps() {
            &Expr { kind: ExprKind::Match(value, [accepted, _], _), span, .. } if matching_root_macro_call(cx, span, sym::matches_macro).is_some() => Some((value.peel_drop_temps(), accepted)),
            _ => None,
        };

        if let Some(call) = root_macro_call_first_node(cx, expr)
            && let Some(&(replacement, gate)) = self.assertions.get(&call.def_id)
            && !expanded_externally(cx, call.span)
            && in_test(cx.tcx, expr.hir_id)
            && !cx.tcx.hir_is_inside_const_context(expr.hir_id)
            && let Some((condition, message)) = find_assert_args(cx, expr, call.expn)
            && match message {
                PanicCall::DefaultMessage => true,
                PanicCall::Format(message) => self.format_args.get(cx, message, call.expn).is_some_and(|arguments| arguments.arguments.all_args().is_empty()),
                PanicCall::Str2015(message) => {
                    matches!(message.kind, ExprKind::Lit(literal) if literal.node.is_str())
                }
                PanicCall::Display(_) => false,
            }
            && let Some((value, pattern)) = matched(condition).map(|(value, arm)| (value, Either::Left(arm))).or_else(|| {
                let (ExprKind::MethodCall(_, receiver, [], _) | ExprKind::Call(_, [receiver])) = condition.kind else {
                    return None;
                };
                let method = fn_def_id(cx, condition)?;
                let pattern = match cx.tcx.item_name(method) {
                    sym::is_some => "core::option::Option::Some(_)",
                    sym::is_none => "core::option::Option::None",
                    _ => return None,
                };
                (cx.tcx.inherent_impl_of_assoc(method).opt_impl_ty(cx).is_lang_item(cx, LangItem::Option) && typeck.expr_ty(receiver).peel_refs().is_lang_item(cx, LangItem::Option))
                    .then_some((receiver, Either::Right(pattern)))
            })
            && has_debug_impl(cx, typeck.expr_ty(value))
            && for_each_expr_without_closures(value, |part| match &part.kind {
                ExprKind::Field(receiver, _) if typeck.expr_ty_adjusted(receiver).peel_refs().ty_adt_def().is_some_and(|owner| owner.repr().packed()) => ControlFlow::Break(()),
                ExprKind::Path(path) if cx.qpath_res(path, part.hir_id).opt_def_id().is_some_and(|item| cx.tcx.is_mutable_static(item)) => ControlFlow::Break(()),
                _ => ControlFlow::Continue(()),
            })
            .is_none()
            && !has_temporary_drop(cx, condition)
        {
            emit(cx, ASSERT_MATCHES, expr.hir_id, call.span, "assertion tests a pattern through a boolean", |diag| {
                let pattern = match pattern {
                    Either::Left(Arm { pat, guard: None, .. }) => snippet(cx, pat.span, "pattern"),
                    Either::Left(Arm { pat, guard: Some(guard), .. }) => format!("{} if {}", snippet(cx, pat.span, "pattern"), snippet(cx, guard.span, "condition")).into(),
                    Either::Right(variant) => variant.into(),
                };
                diag.help(format!("assert `{pattern}` through `core::{}!`{gate}, retaining custom messages", cx.tcx.item_name(replacement)));
            });
        }

        let (operators, polarity, positive): (_, _, fn(_) -> _) = match expr.kind {
            ExprKind::Binary(BinOp { node: BinOpKind::Or | BinOpKind::BitOr, .. }, ..) => ([BinOpKind::Or, BinOpKind::BitOr], "", Some),
            ExprKind::Binary(BinOp { node: BinOpKind::And | BinOpKind::BitAnd, .. }, ..) =>
                ([BinOpKind::And, BinOpKind::BitAnd], "negated ", |operand: &'tcx Expr<'tcx>| match operand.peel_drop_temps().kind {
                    ExprKind::Unary(UnOp::Not, inner) => Some(inner),
                    _ => None,
                }),
            _ => return,
        };
        let split = |node: &'tcx Expr<'tcx>| match node.kind {
            ExprKind::Binary(operation, rest, operand) if operators.contains(&operation.node) => (Some(rest), operand),
            _ => (None, node),
        };
        let tested = |operand| {
            let Some((subject, &Arm { pat, guard: None, .. })) = matched(positive(operand)?) else {
                return None;
            };
            let mut bindings = FxHashMap::default();
            pat.each_binding_or_first(&mut |_, id, span, name| _ = bindings.insert(name.name, (typeck.extract_binding_mode(cx.tcx.sess, id, span), typeck.node_type(id))));
            (pat.walk_short(|part| !matches!(part.kind, PatKind::Deref(_) | PatKind::Guard(..)))
                && bindings.values().all(|&(mode, held)| mode.0 != ByRef::No || is_copy(cx, held))
                && for_each_expr_without_closures(subject, |part| match part.kind {
                    ExprKind::Unary(UnOp::Deref, inner) if !typeck.expr_ty(inner).is_ref() => ControlFlow::Break(()),
                    ExprKind::Path(QPath::Resolved(_, &Path { res: Res::Local(_), .. })) | ExprKind::Field(..) | ExprKind::Index(..) | ExprKind::Lit(_) | ExprKind::Unary(UnOp::Deref, _)
                        if typeck.type_dependent_def_id(part.hir_id).is_none()
                            && typeck.expr_adjustments(part).iter().all(|adjustment| matches!(adjustment.kind, Adjust::Deref(DerefAdjustKind::Builtin))) =>
                        ControlFlow::Continue(()),
                    _ => ControlFlow::Break(()),
                })
                .is_none())
            .then_some((subject, pat, bindings))
        };
        let (rest, last) = split(expr);
        let Some((value, pattern, expected)) = (!expanded_externally(cx, expr.span)).then_some(last).and_then(tested) else {
            return;
        };
        let same = |operand| tested(operand).and_then(|(subject, pat, bindings)| (bindings == expected && eq_expr_value(cx, expr.span.ctxt(), value, subject)).then_some(pat));
        if get_parent_expr(cx, expr).and_then(|parent| same(split(parent).1)).is_none()
            && let Some(patterns) = iter::successors(rest.map(split), |&(rest, _)| rest.map(split)).map(|(_, operand)| same(operand)).collect::<Option<Vec<_>>>()
        {
            emit(cx, CHAINED_MATCHES, expr.hir_id, expr.span, "native pattern tests repeat the same stable subject", |diag| {
                let patterns = patterns.into_iter().rev().chain([pattern]).map(|pattern| snippet(cx, pattern.span, "pattern")).format(" | ");
                diag.help(format!("test `{patterns}` in one {polarity}`matches!` invocation"));
            });
        }
    }
}
