use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeTypeckRes as _};
use clippy_utils::sugg::Sugg;
use clippy_utils::sym;
use clippy_utils::ty::{implements_trait, option_arg_ty};
use rustc_data_structures::fx::FxHashSet;
use rustc_errors::Applicability;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{BorrowKind, Expr, ExprKind, LetStmt, MatchSource, Mutability, Pat, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{Ty, TypeckResults};

use crate::definitions::path;
use crate::gate::Gate;
use crate::origins::expanded_externally;
use crate::places::pattern_fields;
use crate::report::{emit, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    views: FxHashSet<DefId> = [sym::string_as_str, sym::vec_as_slice]
        .into_iter()
        .filter_map(|view| tcx.get_diagnostic_item(view))
        .chain(path(tcx, PathNS::Value, "core::option::Option::as_deref"))
        .collect(),
    gate: Gate = Gate::language(tcx, shared.msrv, sym::deref_patterns),
}; MANUAL_DEREF_PATTERN: "`as_str`, `as_slice`, `as_deref`, or `&*` scrutinees that deref a value for its patterns");

impl Pass {
    fn scrutinee<'tcx>(&self, cx: &LateContext<'tcx>, scrutinee: &'tcx Expr<'tcx>, patterns: impl IntoIterator<Item = &'tcx Pat<'tcx>>) {
        fn preserves_view<'tcx>(typeck: &TypeckResults<'tcx>, optional: bool, pat: &'tcx Pat<'tcx>) -> bool {
            match pat.kind {
                PatKind::Expr(_) => !matches!(pat.res(typeck), Res::Def(DefKind::Const | DefKind::AssocConst, _)),
                PatKind::Binding(..) | PatKind::Ref(..) | PatKind::Deref(_) => false,
                PatKind::Or(alternatives) => alternatives.iter().all(|alternative| preserves_view(typeck, optional, alternative)),
                PatKind::Guard(inner, _) => preserves_view(typeck, optional, inner),
                PatKind::Struct(..) | PatKind::TupleStruct(..) if optional => pattern_fields(typeck, pat).all(|(_, field)| preserves_view(typeck, false, field)),
                _ => true,
            }
        }

        let viewed = || {
            (self.gate.open() && !expanded_externally(cx, scrutinee.span)).then_some(())?;
            let derefs_purely = |owned: Ty<'tcx>| cx.tcx.lang_items().deref_pure_trait().is_some_and(|pure| implements_trait(cx, owned, pure, &[]));
            let typeck = cx.typeck_results();
            let (receiver, method) = match scrutinee.kind {
                ExprKind::MethodCall(view, receiver, [], _)
                    if cx.ty_based_def(scrutinee).opt_def_id().is_some_and(|resolved| self.views.contains(&resolved))
                        && let received = typeck.expr_ty(receiver).peel_refs()
                        && derefs_purely(option_arg_ty(cx, received).unwrap_or(received)) =>
                    Some((receiver, Some(view.ident))),
                ExprKind::AddrOf(BorrowKind::Ref, Mutability::Not, &Expr { kind: ExprKind::Unary(UnOp::Deref, owner), .. })
                    if let owned = typeck.expr_ty(owner)
                        && !owned.is_ref()
                        && derefs_purely(owned) =>
                    Some((
                        match owner.kind {
                            ExprKind::Unary(UnOp::Deref, referenced) if typeck.expr_ty(referenced).is_ref() => referenced,
                            _ => owner,
                        },
                        None,
                    )),
                _ => None,
            }?;
            let original = typeck.expr_ty(receiver);
            let optional = method.is_some_and(|_| option_arg_ty(cx, original.peel_refs()).is_some());
            patterns.into_iter().all(|pat| preserves_view(typeck, optional, pat)).then_some((receiver, method, original))
        };
        viewed().into_iter().for_each(|(receiver, method, original)| {
            let mut applicability = Applicability::MaybeIncorrect;
            let receiver = Sugg::hir_with_context(cx, receiver, scrutinee.span.ctxt(), "..", &mut applicability);
            let view = method.map_or_else(|| "`&*`".into(), |view| format!("`{view}`"));
            let message = format!("{view} derefs `{receiver}` for its patterns");
            let matched = if original.is_ref() { receiver } else { receiver.addr() };
            emit(cx, MANUAL_DEREF_PATTERN, scrutinee.hir_id, scrutinee.span, message, |diag| {
                suggest(cx, scrutinee.hir_id, diag, scrutinee.span, format!("match `{matched}`{}", self.gate), matched, applicability);
            });
        });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if let (Some(init), Some(_)) = (local.init, local.els) {
            self.scrutinee(cx, init, [local.pat]);
        }
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        match expr.kind {
            ExprKind::Match(scrutinee, arms, MatchSource::Normal) => self.scrutinee(cx, scrutinee, arms.iter().map(|arm| arm.pat)),
            ExprKind::Let(binding) => self.scrutinee(cx, binding.init, [binding.pat]),
            _ => {}
        }
    }
}
