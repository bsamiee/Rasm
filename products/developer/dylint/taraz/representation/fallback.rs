use core::iter;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::paths::PathNS;
use clippy_utils::{DefinedTy, fn_def_id, get_expr_use_site, get_parent_expr, is_default_equivalent, is_default_equivalent_call, peel_blocks, sym};
use itertools::Itertools as _;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::DefId;
use rustc_hir::{BinOpKind, Expr, ExprKind, Mutability, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{self, Ty};
use rustc_span::{STDLIB_STABLE_CRATES, Span, Symbol};

use crate::bodies::receiver_and_arguments;
use crate::definitions::{impl_owner, paths};
use crate::origins::expanded_externally;
use crate::report::emit;
use crate::types::{is_text, pointee};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Fallback {
    Value,
    Producer,
    Default,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn default_test<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, held: Ty<'tcx>) -> Option<Span> {
    let (used, outer) = iter::successors(Some(expr), |child| get_parent_expr(cx, child)).tuple_windows().find(|(_, parent)| !matches!(parent.kind, ExprKind::DropTemps(_)))?;
    match outer.kind {
        ExprKind::Binary(operator, left, right) if matches!(operator.node, BinOpKind::Eq | BinOpKind::Ne) => {
            let other = if left.hir_id == used.hir_id { right } else { left };
            cx.typeck_results().expr_ty_adjusted(other) == held && is_default_equivalent(cx, other)
        }
        ExprKind::Binary(operator, ..) => held.is_bool() && operator.node.is_lazy(),
        ExprKind::If(condition, ..) | ExprKind::Unary(UnOp::Not, condition) => held.is_bool() && condition.hir_id == used.hir_id,
        ExprKind::MethodCall(segment, receiver, [], _) if receiver.hir_id == used.hir_id && segment.ident.name == sym::is_empty =>
            fn_def_id(cx, outer).and_then(|callee| impl_owner(cx.tcx, callee)).is_some_and(Ty::is_slice),
        ExprKind::Match(scrutinee, arms, _) if scrutinee.hir_id == used.hir_id => arms.iter().any(|arm| match arm.pat.kind {
            PatKind::Slice([], None, []) => true,
            PatKind::Expr(pattern) => matches!(
                ConstEvalCtxt::new(cx).eval_pat_expr(pattern),
                Some(Constant::Int(0) | Constant::Bool(false) | Constant::Char('\0') | Constant::F16(0) | Constant::F128(0) | Constant::F32(0.0) | Constant::F64(0.0))
            ),
            _ => false,
        }),
        _ => false,
    }
    .then_some(outer.span)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    methods: FxHashMap<DefId, (Symbol, Fallback)> = shared.option_result_methods(tcx, |owner, name| {
            let fallback = match name {
                sym::unwrap_or | sym::map_or => Some(Fallback::Value),
                sym::unwrap_or_else | sym::map_or_else => Some(Fallback::Producer),
                sym::unwrap_or_default => Some(Fallback::Default),
                _ => (name.as_str() == "map_or_default").then_some(Fallback::Default),
            }?;
            Some((owner, fallback))
        })
        .collect(),
    paths: FxHashSet<DefId> = [sym::OsStr, sym::OsString, sym::Path, sym::PathBuf]
        .into_iter()
        .filter_map(|name| tcx.get_diagnostic_item(name))
        .chain(paths(tcx, PathNS::Type, &["camino::Utf8Path", "camino::Utf8PathBuf"]))
        .collect(),
};
    EMPTY_STRING_DEFAULT: "`Option` and `Result` fallbacks producing an empty string, path, or OS string outside an argument or field of an external non-standard crate",
    SENTINEL_DEFAULT: "`Option` fallbacks producing a native number, flag, character, or borrowed slice default tested immediately",
);

impl Pass {
    fn empty<'tcx>(&self, cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> bool {
        let value = peel_blocks(value);
        match value.kind {
            ExprKind::Tup(items) => items.iter().any(|item| self.textual(cx, cx.typeck_results().expr_ty(item)) && self.empty(cx, item)),
            _ => is_default_equivalent(cx, value),
        }
    }

    fn textual<'tcx>(&self, cx: &LateContext<'tcx>, held: Ty<'tcx>) -> bool {
        match held.peel_refs().kind() {
            ty::Tuple(items) => items.iter().any(|item| self.textual(cx, item)),
            _ => is_text(cx, held) || pointee(cx, held).ty_adt_def().is_some_and(|adt| self.paths.contains(&adt.did())),
        }
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let Some((span, _, arguments)) = receiver_and_arguments(expr)
            && let Some(method) = fn_def_id(cx, expr)
            && let Some(&(container, fallback)) = self.methods.get(&method)
            && !expanded_externally(cx, expr.span)
            && let held = cx.typeck_results().expr_ty(expr)
            && let textual = self.textual(cx, held)
            && (textual || container == sym::Option && (held.is_numeric() || held.is_bool() || held.is_char() || matches!(held.kind(), ty::Ref(_, content, Mutability::Not) if content.is_slice())))
            && match (fallback, arguments.first()) {
                (Fallback::Default, _) => true,
                (Fallback::Value, Some(value)) => self.empty(cx, value),
                (Fallback::Producer, Some(Expr { kind: ExprKind::Closure(closure), .. })) => self.empty(cx, cx.tcx.hir_body(closure.body).value),
                (Fallback::Producer, Some(producer)) => is_default_equivalent_call(cx, producer, None),
                (Fallback::Value | Fallback::Producer, None) => false,
            }
        {
            let span = span.to(expr.span.shrink_to_hi());
            let method = cx.tcx.item_name(method);
            let foreign = |owner: DefId| !owner.is_local() && !STDLIB_STABLE_CRATES.contains(&cx.tcx.crate_name(owner.krate));
            if textual
                && let site = get_expr_use_site(cx.tcx, cx.typeck_results(), expr.span.ctxt(), expr).use_node(cx)
                && (site.is_recv() || !matches!(site.defined_ty(cx), Some(DefinedTy::Mir { def_site_def_id: Some(owner), .. }) if foreign(owner)))
            {
                let absent = if container == sym::Option { "None" } else { "Err" };
                emit(cx, EMPTY_STRING_DEFAULT, expr.hir_id, span, with_forced_trimmed_paths!(format!("`{method}` stands an empty `{held}` in for `{absent}`")), |diag| {
                    diag.help(format!("keep the `{container}` through to its reader, or match on it to choose the foreign call"));
                });
            } else if !textual && let Some(test) = default_test(cx, expr, held) {
                emit(cx, SENTINEL_DEFAULT, expr.hir_id, span, with_forced_trimmed_paths!(format!("`{method}` replaces `None` with a `{held}` default tested immediately")), |diag| {
                    diag.span_note(test, "tested here");
                    diag.help("test the `Option` with `is_none_or`, `is_some_and`, or a `match`, so a `Some` holding the default stays distinct from `None`");
                });
            }
        }
    }
}
