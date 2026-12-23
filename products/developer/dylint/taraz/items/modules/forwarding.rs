use core::iter;

use clippy_utils::res::MaybeResPath as _;
use clippy_utils::{desugar_await, fn_def_id_with_node_args, get_async_fn_body, peel_blocks_with_stmt, peel_hir_expr_refs};
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def::DefKind;
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Body, Expr, ExprKind, LocalSource, StmtKind};
use rustc_lint::LateContext;
use rustc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
use rustc_middle::ty::{self, GenericArg, GenericArgKind, Ty, TypingEnv};

use crate::origins::exported;
use crate::types::{awaited_output, signature};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn forwarded<'tcx>(cx: &LateContext<'tcx>, body: &'tcx Body<'tcx>, function: LocalDefId) -> Option<(&'tcx Expr<'tcx>, DefId)> {
    let tcx = cx.tcx;
    let typeck = cx.typeck_results();
    let inner = get_async_fn_body(tcx, body);
    let result = peel_blocks_with_stmt(inner.unwrap_or(body.value));
    let call = match inner {
        Some(_) => desugar_await(result)?,
        None => result,
    };
    let (callee, generics) = fn_def_id_with_node_args(cx, call)?;
    (!call.span.from_expansion() && matches!(tcx.def_kind(callee), DefKind::Fn | DefKind::AssocFn) && callee != function.to_def_id()).then_some(())?;
    let (receiver, arguments) = match call.kind {
        ExprKind::MethodCall(_, receiver, arguments, _) => (Some(receiver), arguments),
        ExprKind::Call(_, arguments) => (None, arguments),
        _ => (None, &[][..]),
    };
    (arguments.len() + usize::from(receiver.is_some()) == body.params.len()).then_some(())?;

    let moved = match body.value.kind {
        ExprKind::Closure(closure)
            if inner.is_some()
                && let ExprKind::Block(block, _) = tcx.hir_body(closure.body).value.kind =>
            block.stmts,
        _ => &[],
    }
    .iter()
    .filter_map(|stmt| match stmt.kind {
        StmtKind::Let(binding) if matches!(binding.source, LocalSource::AsyncFn) => Some((binding.pat.hir_id, binding.init?.res_local_id()?)),
        _ => None,
    })
    .collect::<FxHashMap<_, _>>();
    let unchanged = |held| {
        let input = TypingEnv::post_analysis_invalidating_rigid_aliases(tcx, function, held);
        tcx.normalize_erasing_regions(input.typing_env, input.value)
    };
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
        Some(match part.kind() {
            GenericArgKind::Type(held) if let ty::Param(parameter) = held.kind() => Some(parameter.index),
            GenericArgKind::Const(held) if let ty::ConstKind::Param(parameter) = held.kind() => Some(parameter.index),
            _ if part.as_term().and_then(ty::Term::to_alias_term).is_some() => {
                parts.skip_current_subtree();
                None
            }
            GenericArgKind::Type(_) | GenericArgKind::Const(_) | GenericArgKind::Lifetime(_) => None,
        })
    })
    .flatten()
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
    .then_some((call, callee))
}
