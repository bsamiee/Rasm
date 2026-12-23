use core::fmt;

use clippy_utils::comparisons::{Rel, normalize_comparison};
use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::eager_or_lazy::switch_to_eager_eval;
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::{binop_traits, fn_def_id, is_inside_always_const_context, sym};
use rustc_attr_ir::LangItem;
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_span::Symbol;

use crate::definitions::{associated_trait, impl_owner, path};
use crate::origins::expanded_externally;
use crate::report::{emit, suggest};

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, _| Pass {
    get: Option<DefId> = path(tcx, PathNS::Value, "core::num::NonZero::get"),
    new: Option<DefId> = path(tcx, PathNS::Value, "core::num::NonZero::new"),
};
    ABSURD_NONZERO_COMPARISON: "comparisons of a `NonZero` value with `0` or `1` that the type decides",
    RUNTIME_NONZERO_LITERAL: "`NonZero::new` over a nonzero constant outside a `const` context, refusing at run time a value the compiler checks",
    WRAPPING_ARITHMETIC: "`wrapping_*` and `overflowing_*` integer methods and arithmetic operators on `Wrapping`",
);

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let kind = (!expanded_externally(cx, expr.span)).then_some(expr.kind);
        let typeck = cx.typeck_results();

        let read = |operand: &'tcx Expr<'tcx>| match operand.kind {
            ExprKind::MethodCall(_, receiver, [], _) | ExprKind::Call(_, [receiver])
                if fn_def_id(cx, operand).is_some_and(|called| Some(called) == self.get || matches!(associated_trait(cx.tcx, called).opt_diag_name(cx), Some(sym::From | sym::Into)))
                    && typeck.expr_ty(receiver).peel_refs().is_diag_item(cx, sym::NonZero)
                    && typeck.expr_ty(operand).is_integral() =>
                Some(receiver),
            _ => None,
        };
        let converted = kind.and_then(|kind| match kind {
            ExprKind::Binary(operator, left, right) => normalize_comparison(operator.node, left, right),
            _ => None,
        });
        converted
            .and_then(|(relation, lower, upper)| read(lower).map(|receiver| (relation, receiver, upper, true)).or_else(|| read(upper).map(|receiver| (relation, receiver, lower, false))))
            .and_then(|(relation, receiver, bound, below)| match (relation, ConstEvalCtxt::new(cx).eval(bound), below, matches!(typeck.expr_ty(bound).kind(), ty::Uint(_))) {
                (Rel::Ne, Some(Constant::Int(0)), ..) | (Rel::Lt, Some(Constant::Int(0)), false, true) | (Rel::Le, Some(Constant::Int(1)), false, true) => Some((receiver, true)),
                (Rel::Eq, Some(Constant::Int(0)), ..) | (Rel::Lt, Some(Constant::Int(1)), true, true) | (Rel::Le, Some(Constant::Int(0)), true, true) => Some((receiver, false)),
                _ => None,
            })
            .into_iter()
            .for_each(|(receiver, fixed)| {
                let nonzero = typeck.expr_ty_adjusted(receiver).peel_refs();
                emit(cx, ABSURD_NONZERO_COMPARISON, expr.hir_id, expr.span, format!("`{}` is always `{fixed}`, `{nonzero}` holds no zero", snippet(cx, expr.span, "..")), |diag| {
                    if switch_to_eager_eval(cx, receiver) {
                        suggest(cx, expr.hir_id, diag, expr.span, format!("replace the comparison with `{fixed}`"), fixed.to_string(), Applicability::MachineApplicable);
                    } else {
                        diag.help(format!("retain operand evaluation and replace comparison with `{fixed}`"));
                    }
                });
            });

        let constructor = match kind {
            Some(ExprKind::Call(_, [value]))
                if fn_def_id(cx, expr).is_some_and(|called| Some(called) == self.new)
                    && !is_inside_always_const_context(cx.tcx, expr.hir_id)
                    && let Some(Constant::Int(held)) = ConstEvalCtxt::new(cx).eval(value)
                    && held != 0 =>
                Some((value, held)),
            _ => None,
        };
        constructor.into_iter().for_each(|(value, held)| {
            let call = snippet(cx, expr.span, "..");
            let primitive = typeck.expr_ty(value);
            emit(cx, RUNTIME_NONZERO_LITERAL, expr.hir_id, expr.span, format!("`{call}` refuses at run time a constant the compiler checks"), |diag| {
                diag.help(match held {
                    1 if matches!(primitive.kind(), ty::Uint(_)) => format!("read `NonZero::<{primitive}>::MIN`"),
                    _ => format!("build it in a `const` block, `const {{ {call}.unwrap() }}`"),
                });
            });
        });

        let arithmetic = |operation| binop_traits(operation).filter(|(item, _)| !matches!(item, LangItem::BitAnd | LangItem::BitOr | LangItem::BitXor)).map(|(item, _)| item.name());
        let operated = match kind {
            Some(ExprKind::Binary(operation, operand, _)) => arithmetic(operation.node).map(|name| (operand, operation.node.as_str(), name)),
            Some(ExprKind::AssignOp(operation, operand, _)) => arithmetic(operation.node.into()).map(|name| (operand, operation.node.as_str(), name)),
            Some(ExprKind::Unary(UnOp::Neg, operand)) => Some((operand, "-", sym::neg)),
            _ => None,
        };
        let found = match kind {
            Some(ExprKind::Call(..) | ExprKind::MethodCall(..))
                if let Some(method) = fn_def_id(cx, expr)
                    && let name = cx.tcx.item_name(method)
                    && let Some(operation) = ["wrapping_", "overflowing_"].iter().find_map(|prefix| name.as_str().strip_prefix(prefix))
                    && let Some(integer) = impl_owner(cx.tcx, method).filter(|integer| integer.is_integral()) =>
            {
                let span = match expr.kind {
                    ExprKind::MethodCall(segment, ..) => segment.ident.span.to(expr.span.shrink_to_hi()),
                    _ => expr.span,
                };
                Some((span, format!("`{integer}::{name}` wraps on overflow"), integer, Symbol::intern(operation), None))
            }
            _ if let Some((operand, symbol, operation)) = operated
                && let wrapped = typeck.expr_ty(operand).peel_refs()
                && let ty::Adt(wrapping, arguments) = wrapped.kind()
                && wrapping.is_diag_item(cx, sym::Wrapping) =>
            {
                let (integer, wrapped) = (arguments.type_at(0), with_forced_trimmed_paths!(wrapped.to_string()));
                Some((expr.span, format!("`{symbol}` on `{wrapped}` wraps on overflow"), integer, operation, Some(wrapped)))
            }
            _ => None,
        };
        found.into_iter().for_each(|(span, message, integer, operation, unwrapped)| {
            let saturating = format!("saturating_{operation}");
            let clamped = path(cx.tcx, PathNS::Value, &format!("{integer}::{saturating}")).map(|_| saturating);
            let help = fmt::from_fn(|out| {
                unwrapped.iter().try_for_each(|wrapped| write!(out, "hold `{integer}` in place of `{wrapped}`, "))?;
                write!(out, "call `checked_{operation}` and return its `None` as an error")?;
                clamped.iter().try_for_each(|method| write!(out, ", or `{method}` to clamp at the `{integer}` bounds"))
            });
            emit(cx, WRAPPING_ARITHMETIC, expr.hir_id, span, message, |diag| {
                diag.help(help.to_string());
            });
        });
    }
}
