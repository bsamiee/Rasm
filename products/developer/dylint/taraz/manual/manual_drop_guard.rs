use clippy_utils::higher::IfLet;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::{fn_def_id, peel_blocks_with_stmt, sym};
use rustc_attr_ir::RustcVersion;
use rustc_attr_ir::lang_items::LangItem;
use rustc_hir::def_id::LocalDefId;
use rustc_hir::intravisit::FnKind;
use rustc_hir::{Body, Expr, ExprKind, FnDecl, Pat, PatKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};
use rustc_span::Span;

use crate::{Gate, emit, expanded_externally, exported, impl_owner, parameter};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    gate: Gate,
}

lint!(Pass; MANUAL_DROP_GUARD: "private one-field guards whose destructor only calls the closure they own");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>) -> Self { Self { gate: Gate::item(tcx, msrv, tcx.get_diagnostic_item(sym::DropGuard)) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, _: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        let held = |value: &Expr<'_>| matches!(value.peel_borrows().kind, ExprKind::Field(receiver, _) if parameter(body, receiver) == Some(0));
        if self.gate.open()
            && let Some(implementation) = tcx.trait_impl_of_assoc(function.to_def_id())
            && tcx.impl_trait_id(implementation).is_lang_item(cx, LangItem::Drop)
            && let Some(target) = impl_owner(tcx, function.to_def_id())
            && let &ty::Adt(guard, arguments) = target.kind()
            && guard.is_struct()
            && let [field] = &guard.non_enum_variant().fields.raw
            && let Some(owner) = guard.did().as_local()
            && !exported(cx, owner)
            && !expanded_externally(cx, span)
            && let stored = field.ty(tcx, arguments).skip_normalization()
            && match peel_blocks_with_stmt(body.value).kind {
                ExprKind::Call(callee, []) => matches!(stored.kind(), ty::Param(_)) && held(callee),
                _ => IfLet::hir(cx, peel_blocks_with_stmt(body.value)).is_some_and(|branch| {
                    matches!(stored.kind(), ty::Adt(option, inner) if option.is_diag_item(cx, sym::Option) && matches!(inner.type_at(0).kind(), ty::Param(_)))
                        && branch.if_else.is_none()
                        && matches!(
                            (branch.let_pat.kind, branch.let_expr.kind, peel_blocks_with_stmt(branch.if_then).kind),
                            (PatKind::TupleStruct(path, [Pat { kind: PatKind::Binding(_, local, _, None), .. }], _),
                             ExprKind::MethodCall(_, value, [], _) | ExprKind::Call(_, [value]),
                             ExprKind::Call(callee, []))
                                if cx.qpath_res(&path, branch.let_pat.hir_id).ctor_parent(cx).is_lang_item(cx, LangItem::OptionSome)
                                    && held(value)
                                    && fn_def_id(cx, branch.let_expr).is_some_and(|method| tcx.item_name(method) == sym::take && impl_owner(tcx, method).is_diag_item(cx, sym::Option))
                                    && callee.res_local_id() == Some(*local)
                        )
                }),
            }
        {
            let name = tcx.item_name(owner.to_def_id());
            emit(cx, MANUAL_DROP_GUARD, body.value.hir_id, tcx.def_span(owner), format!("`Drop` for `{name}` only runs its stored closure"), |diag| {
                diag.help(format!("replace `{name}` with `core::mem::DropGuard::new`{} using the callback as its value. `DropGuard::dismiss` returns that value without running it", self.gate));
            });
        }
    }
}
