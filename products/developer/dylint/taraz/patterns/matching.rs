use core::iter;
use core::ops::ControlFlow;

use clippy_utils::macros::{FormatArgsStorage, PanicCall, find_assert_args, matching_root_macro_call, root_macro_call_first_node};
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::{snippet, snippet_opt, snippet_with_context, walk_span_to_context};
use clippy_utils::ty::{has_debug_impl, is_copy};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{eq_expr_value, fn_def_id, get_parent_expr, sym};
use itertools::{Either, Itertools as _};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashMap;
use rustc_errors::Applicability;
use rustc_hir::def::Res;
use rustc_hir::def_id::DefId;
use rustc_hir::{Arm, BinOp, BinOpKind, ByRef, Expr, ExprKind, Item, ItemKind, Node, Pat, PatKind, Path, QPath, StmtKind, UnOp, UseKind, UseTree};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_middle::ty::adjustment::{Adjust, DerefAdjustKind};
use rustc_span::Symbol;

use crate::bodies::receiver_and_arguments;
use crate::definitions::path;
use crate::gate::Gate;
use crate::origins::{expanded_externally, in_test};
use crate::places::has_temporary_drop;
use crate::report::{emit, suggest};

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    format_args: FormatArgsStorage = shared.format_args.clone(),
    assertions: FxHashMap<DefId, (DefId, Gate)> = [(sym::assert_macro, "core::assert_matches"), (sym::debug_assert_macro, "core::debug_assert_matches")]
        .into_iter()
        .filter_map(|(original, replacement)| {
            let original = tcx.get_diagnostic_item(original)?;
            let replacement = path(tcx, PathNS::Macro, replacement)?;
            let gate = Gate::item(tcx, shared.msrv, Some(replacement));
            gate.open().then_some((original, (replacement, gate)))
        })
        .collect(),
};
    ASSERT_MATCHES: "asserting a pattern through a boolean when the subject supports native pattern assertion",
    CHAINED_MATCHES: "repeated native pattern tests over the same stable subject",
    REDUNDANT_FIELD_WILDCARD: "struct patterns naming a field as `_` beside the `..` that already skips it",
);

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let matched = |test: &'tcx Expr<'tcx>| match test.peel_drop_temps() {
            &Expr { kind: ExprKind::Match(value, [accepted, _], _), span, .. } if matching_root_macro_call(cx, span, sym::matches_macro).is_some() => Some((value.peel_drop_temps(), accepted)),
            _ => None,
        };

        let shadowed = |variant: Symbol| {
            fn declares(kind: ItemKind<'_>, name: Symbol) -> bool {
                match kind {
                    ItemKind::Use(UseTree { kind: UseKind::Nested { items }, .. }) => items.iter().any(|&(nested, ..)| declares(ItemKind::Use(nested), name)),
                    kind => kind.ident().is_some_and(|ident| ident.name == name),
                }
            }

            cx.tcx
                .hir_parent_iter(expr.hir_id)
                .flat_map(|(_, scope)| match scope {
                    Node::Block(block) => block.stmts,
                    _ => &[],
                })
                .filter_map(|statement| match statement.kind {
                    StmtKind::Item(id) => Some(id),
                    _ => None,
                })
                .chain(
                    cx.tcx
                        .hir_parent_iter(expr.hir_id)
                        .flat_map(|(_, scope)| match scope {
                            Node::Item(&Item { kind: ItemKind::Mod(_, module), .. }) | Node::Crate(module) => module.item_ids,
                            _ => &[],
                        })
                        .copied(),
                )
                .any(|id| declares(cx.tcx.hir_item(id).kind, variant))
        };
        let assertion = || {
            let call = root_macro_call_first_node(cx, expr)?;
            let &(replacement, gate) = self.assertions.get(&call.def_id)?;
            (!expanded_externally(cx, call.span) && in_test(cx.tcx, expr.hir_id) && !cx.tcx.hir_is_inside_const_context(expr.hir_id)).then_some(())?;
            let (condition, message) = find_assert_args(cx, expr, call.expn)?;
            (match message {
                PanicCall::DefaultMessage => true,
                PanicCall::Format(message) => self.format_args.get(cx, message, call.expn).is_some_and(|arguments| arguments.arguments.all_args().is_empty()),
                PanicCall::Str2015(message) => matches!(message.kind, ExprKind::Lit(literal) if literal.node.is_str()),
                PanicCall::Display(_) => false,
            })
            .then_some(())?;
            let (value, pattern) = matched(condition).map(|(value, arm)| (value, Either::Left(arm))).or_else(|| {
                let (_, receiver, _) = receiver_and_arguments(condition)?;
                let method = fn_def_id(cx, condition)?;
                let pattern = match cx.tcx.item_name(method) {
                    sym::is_some => Some((sym::Some, "(_)")),
                    sym::is_none => Some((sym::None, "")),
                    _ => None,
                }?;
                (cx.tcx.inherent_impl_of_assoc(method).opt_impl_ty(cx).is_lang_item(cx, LangItem::Option) && typeck.expr_ty(receiver).peel_refs().is_lang_item(cx.tcx, LangItem::Option))
                    .then_some((receiver, Either::Right(pattern)))
            })?;
            (has_debug_impl(cx, typeck.expr_ty(value))
                && for_each_expr_without_closures(value, |part| match &part.kind {
                    ExprKind::Field(receiver, _)
                        if let ty::Adt(owner, _) = typeck.expr_ty_adjusted(receiver).peel_refs().kind()
                            && owner.repr().packed() =>
                        ControlFlow::Break(()),
                    ExprKind::Path(path)
                        if let Some(item) = cx.qpath_res(path, part.hir_id).opt_def_id()
                            && cx.tcx.is_mutable_static(item) =>
                        ControlFlow::Break(()),
                    _ => ControlFlow::Continue(()),
                })
                .is_none()
                && !has_temporary_drop(cx, condition))
            .then_some((call, condition, value, replacement, gate, pattern))
        };
        assertion().into_iter().for_each(|(call, condition, value, replacement, gate, pattern)| {
            let pattern = match pattern {
                Either::Left(Arm { pat, guard: None, .. }) => snippet(cx, pat.span, "pattern"),
                Either::Left(Arm { pat, guard: Some(guard), .. }) => format!("{} if {}", snippet(cx, pat.span, "pattern"), snippet(cx, guard.span, "condition")).into(),
                Either::Right((variant, fields)) => format!("{}{variant}{fields}", if shadowed(variant) { "::core::option::Option::" } else { "" }).into(),
            };
            emit(cx, ASSERT_MATCHES, expr.hir_id, call.span, "assertion tests a pattern through a boolean", |diag| {
                let name = cx.tcx.item_name(replacement);
                let help = format!("assert `{pattern}` through `core::{name}!`{gate}, retaining custom messages");
                let mut applicability = gate.applicability();
                let (value, _) = snippet_with_context(cx, value.span, call.span.ctxt(), "..", &mut applicability);
                let tested = walk_span_to_context(condition.span, call.span.ctxt()).filter(|&tested| call.span.contains(tested));
                match tested.and_then(|tested| Some((tested, snippet_opt(cx, call.span.with_hi(tested.lo()))?.split_once('!')?.1.to_owned(), snippet_opt(cx, call.span.with_lo(tested.hi()))?))) {
                    Some((_, opening, closing)) => suggest(cx, expr.hir_id, diag, call.span, help, format!("::core::{name}!{opening}{value}, {pattern}{closing}"), applicability),
                    None => _ = diag.help(help),
                }
            });
        });

        let operators = match expr.kind {
            ExprKind::Binary(BinOp { node: BinOpKind::Or | BinOpKind::BitOr, .. }, ..) => Some([BinOpKind::Or, BinOpKind::BitOr]),
            ExprKind::Binary(BinOp { node: BinOpKind::And | BinOpKind::BitAnd, .. }, ..) => Some([BinOpKind::And, BinOpKind::BitAnd]),
            _ => None,
        };
        let negated = operators.is_some_and(|operators| operators.contains(&BinOpKind::And));
        let split = |node: &'tcx Expr<'tcx>| match node.kind {
            ExprKind::Binary(operation, rest, operand) if operators.is_some_and(|operators| operators.contains(&operation.node)) => (Some(rest), operand),
            _ => (None, node),
        };
        let tested = |operand: &'tcx Expr<'tcx>| {
            let positive = match (negated, operand.peel_drop_temps().kind) {
                (false, _) => Some(operand),
                (true, ExprKind::Unary(UnOp::Not, inner)) => Some(inner),
                (true, _) => None,
            };
            let (subject, pat) = match matched(positive?)? {
                (subject, &Arm { pat, guard: None, .. }) => Some((subject, pat)),
                _ => None,
            }?;
            let mut bindings = FxHashMap::default();
            pat.each_binding_or_first(&mut |_, id, span, name| _ = bindings.insert(name.name, (typeck.extract_binding_mode(cx.tcx.sess, id, span), typeck.node_type(id))));
            (pat.walk_short(|part| !matches!(part.kind, PatKind::Deref(_) | PatKind::Guard(..)))
                && bindings.values().all(|&(mode, held)| mode.0 != ByRef::No || is_copy(cx, held))
                && for_each_expr_without_closures(subject, |part| {
                    let builtin = typeck.expr_adjustments(part).iter().all(|adjustment| matches!(adjustment.kind, Adjust::Deref(DerefAdjustKind::Builtin)));
                    match part.kind {
                        ExprKind::Unary(UnOp::Deref, inner) if !typeck.expr_ty(inner).is_ref() => ControlFlow::Break(()),
                        ExprKind::Path(QPath::Resolved(_, &Path { res: Res::Local(_), .. })) | ExprKind::Field(..) | ExprKind::Index(..) | ExprKind::Lit(_) | ExprKind::Unary(UnOp::Deref, _)
                            if typeck.type_dependent_def_id(part.hir_id).is_none() && builtin =>
                            ControlFlow::Continue(()),
                        _ => ControlFlow::Break(()),
                    }
                })
                .is_none())
            .then_some((subject, pat, bindings))
        };
        let chained = || {
            let (rest, last) = split(expr);
            let (value, pattern, expected) = tested((operators.is_some() && !expanded_externally(cx, expr.span)).then_some(last)?)?;
            let same = |operand| tested(operand).and_then(|(subject, pat, bindings)| (bindings == expected && eq_expr_value(cx, expr.span.ctxt(), value, subject)).then_some(pat));
            get_parent_expr(cx, expr).and_then(|parent| same(split(parent).1)).is_none().then_some(())?;
            let patterns = iter::successors(rest.map(split), |&(rest, _)| rest.map(split)).map(|(_, operand)| same(operand)).collect::<Option<Vec<_>>>()?;
            Some((value, pattern, patterns))
        };
        chained().into_iter().for_each(|(value, pattern, patterns)| {
            emit(cx, CHAINED_MATCHES, expr.hir_id, expr.span, "native pattern tests repeat the same stable subject", |diag| {
                let patterns = patterns.into_iter().rev().chain([pattern]).map(|pattern| snippet(cx, pattern.span, "pattern")).format(" | ");
                let mut applicability = Applicability::MachineApplicable;
                let (value, _) = snippet_with_context(cx, value.span, expr.span.ctxt(), "..", &mut applicability);
                let (polarity, negation) = if negated { ("negated ", "!") } else { ("", "") };
                suggest(cx, expr.hir_id, diag, expr.span, format!("test every pattern in one {polarity}`matches!` invocation"), format!("{negation}matches!({value}, {patterns})"), applicability);
            });
        });
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        let skipped = match pat.kind {
            PatKind::Struct(_, fields, Some(rest)) if !expanded_externally(cx, pat.span) => Either::Left(iter::zip(fields, fields.iter().skip(1).map(|field| field.span).chain([rest]))),
            _ => Either::Right(iter::empty()),
        };
        skipped.filter(|(field, _)| !field.is_shorthand && matches!(field.pat.kind, PatKind::Wild)).for_each(|(field, next)| {
            emit(cx, REDUNDANT_FIELD_WILDCARD, field.hir_id, field.span, format!("`{}: _` restates what `..` skips", field.ident), |diag| {
                suggest(cx, field.hir_id, diag, field.span.until(next), format!("delete `{}: _`", field.ident), "", Applicability::MachineApplicable);
            });
        });
    }
}
