use core::iter;
use core::ops::ControlFlow;

use clippy_utils::consts::ConstEvalCtxt;
use clippy_utils::eager_or_lazy::switch_to_eager_eval;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{fn_def_id, get_async_fn_body, get_parent_expr, sym};
use itertools::{Either, Itertools as _};
use rustc_attr_ir::lang_items::LangItem;
use rustc_hir::def::{CtorKind, DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Arm, Body, BodyId, Closure, ClosureKind, CoroutineKind, CoroutineSource, Expr, ExprKind, HirId, HirIdMap, LetStmt, LoopSource, MatchSource, Node, Pat, PatExpr, PatKind, UnOp};
use rustc_lint::LateContext;
use rustc_middle::ty::{self, FieldDef, Ty, TyCtxt, TypeckResults, TypingEnv, VariantDef};
use rustc_span::Span;

use crate::{associated_trait, signature};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const NESTING_LIMIT: usize = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn levels(tcx: TyCtxt<'_>, root: HirId, node: HirId) -> Option<usize> {
    let path = iter::once(node).chain(tcx.hir_parent_id_iter(node)).take_while_inclusive(|&held| held != root).collect::<Vec<_>>();
    (path.last() == Some(&root)).then_some(
        path.into_iter()
            .tuple_windows()
            .filter(|&(child, parent)| match tcx.hir_node(parent) {
                Node::Expr(&Expr { kind: ExprKind::If(_, then, otherwise), span, .. }) =>
                    !span.from_expansion() && (then.hir_id == child || matches!(otherwise, Some(branch) if branch.hir_id == child && !matches!(branch.kind, ExprKind::If(..)))),
                Node::Expr(&Expr { kind: ExprKind::Loop(_, _, LoopSource::Loop, _), span, .. }) => !span.from_expansion(),
                Node::Expr(&Expr { kind: ExprKind::Loop(..), span, .. }) =>
                    iter::successors(Some(span), |held| held.desugaring_kind().and(held.parent_callsite())).last().is_some_and(|written| !written.from_expansion()),
                Node::Expr(&Expr { kind: ExprKind::Closure(&Closure { kind, .. }), span, .. }) =>
                    !span.from_expansion() && !matches!(kind, ClosureKind::Coroutine(CoroutineKind::Desugared(_, CoroutineSource::Closure | CoroutineSource::Fn))),
                Node::Arm(&Arm { body, .. }) =>
                    body.hir_id == child
                        && !body.span.from_expansion()
                        && matches!(tcx.parent_hir_node(parent), Node::Expr(Expr { kind: ExprKind::Match(_, _, MatchSource::Normal | MatchSource::Postfix), .. })),
                Node::LetStmt(&LetStmt { els: Some(otherwise), span, .. }) => otherwise.hir_id == child && !span.from_expansion(),
                _ => false,
            })
            .count(),
    )
}

pub(crate) fn deepest(tcx: TyCtxt<'_>, function: LocalDefId) -> Option<(usize, Span)> {
    let body = tcx.hir_maybe_body_owned_by(function)?;
    let root = get_async_fn_body(tcx, body).unwrap_or(body.value).hir_id;
    tcx.opt_hir_owner_nodes(function)?
        .nodes
        .iter()
        .filter_map(|parented| match parented.node {
            Node::Expr(expr) => Some(expr),
            _ => None,
        })
        .filter_map(|expr| Some((levels(tcx, root, expr.hir_id)?, expr.span)))
        .max_by_key(|&(levels, _)| levels)
}

pub(crate) fn constructed<'tcx>(typeck: &TypeckResults<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(&'tcx VariantDef, impl ExactSizeIterator<Item = (&'tcx FieldDef, &'tcx Expr<'tcx>)> + Clone)> {
    let (variant, fields) = match expr.kind {
        ExprKind::Struct(qpath, fields, _) => {
            let variant = typeck.expr_ty(expr).ty_adt_def()?.variant_of_res(typeck.qpath_res(qpath, expr.hir_id));
            Some((variant, Either::Left(fields)))
        }
        ExprKind::Call(&Expr { kind: ExprKind::Path(qpath), hir_id, .. }, arguments) if let ctor @ (Res::Def(DefKind::Ctor(..), _) | Res::SelfCtor(_)) = typeck.qpath_res(&qpath, hir_id) => {
            let variant = typeck.expr_ty(expr).ty_adt_def()?.variant_of_res(ctor);
            Some((variant, Either::Right(arguments)))
        }
        ExprKind::Path(qpath)
            if let ctor @ (Res::Def(DefKind::Ctor(_, CtorKind::Const), _) | Res::SelfCtor(_)) = typeck.qpath_res(&qpath, expr.hir_id)
                && let ty::Adt(adt, _) = typeck.expr_ty(expr).kind() =>
            Some((adt.variant_of_res(ctor), Either::Right(&[][..]))),
        _ => None,
    }?;
    Some((variant, fields.map_either(|fields| fields.iter().map(move |field| (&variant.fields[typeck.field_index(field.hir_id)], field.expr)), |arguments| iter::zip(&variant.fields, arguments))))
}

pub(crate) const fn receiver_and_arguments<'hir>(call: &'hir Expr<'hir>) -> Option<(Span, &'hir Expr<'hir>, &'hir [Expr<'hir>])> {
    match call.kind {
        ExprKind::MethodCall(segment, receiver, arguments, _) => Some((segment.ident.span, receiver, arguments)),
        ExprKind::Call(callee, [receiver, arguments @ ..]) => Some((callee.span, receiver, arguments)),
        _ => None,
    }
}

pub(crate) fn literal_or_const(typeck: &TypeckResults<'_>, expr: &Expr<'_>) -> bool {
    matches!(expr.kind, ExprKind::Lit(_))
        || matches!(expr.kind, ExprKind::Unary(UnOp::Neg, operand) if matches!(operand.kind, ExprKind::Lit(_)))
        || matches!(expr.kind, ExprKind::Path(qpath) if matches!(typeck.qpath_res(&qpath, expr.hir_id), Res::Def(DefKind::Const | DefKind::AssocConst | DefKind::Ctor(_, CtorKind::Const), _)))
}

pub(crate) fn fn_item_value(cx: &LateContext<'_>, expr: &Expr<'_>) -> Option<DefId> {
    match &expr.kind {
        ExprKind::Path(qpath)
            if let Res::Def(DefKind::Fn | DefKind::AssocFn, function) = cx.qpath_res(qpath, expr.hir_id)
                && !get_parent_expr(cx, expr).is_some_and(|call| matches!(call.kind, ExprKind::Call(callee, _) if callee.hir_id == expr.hir_id)) =>
            Some(function),
        _ => None,
    }
}

pub(crate) fn parameter(body: &Body<'_>, expr: &Expr<'_>) -> Option<usize> {
    let local = expr.res_local_id()?;
    body.params.iter().position(|parameter| parameter.pat.hir_id == local)
}

pub(crate) fn parameter_of<'tcx>(cx: &LateContext<'tcx>, call: &Expr<'_>, argument: &Expr<'_>) -> Option<(DefId, Ty<'tcx>)> {
    let arguments = match call.kind {
        ExprKind::Call(_, arguments) | ExprKind::MethodCall(_, _, arguments, _) => Some(arguments),
        _ => None,
    }?;
    let position = arguments.iter().position(|candidate| candidate.hir_id == argument.hir_id)?;
    let callee = fn_def_id(cx, call)?;
    let inputs = signature(cx.tcx, callee).inputs();
    Some((callee, *inputs.get(inputs.len().checked_sub(arguments.len())?..)?.get(position)?))
}

pub(crate) fn parameters_match<'tcx>(tcx: TyCtxt<'tcx>, locals: &mut HirIdMap<HirId>, left_id: BodyId, right_id: BodyId) -> bool {
    let [left_body, right_body] = [left_id, right_id].map(|body| tcx.hir_body(body));
    let [left_typeck, right_typeck] = [left_id, right_id].map(|body| tcx.typeck_body(body));
    let [left_eval, right_eval] =
        [(left_id, left_typeck), (right_id, right_typeck)].map(|(body, typeck)| ConstEvalCtxt::with_env(tcx, TypingEnv::non_body_analysis(tcx, tcx.hir_body_owner_def_id(body)), typeck));
    let equal_constant = |left: Option<&'tcx PatExpr<'tcx>>, right: Option<&'tcx PatExpr<'tcx>>| match (left, right) {
        (None, None) => true,
        (Some(left), Some(right)) => left_eval.eval_pat_expr(left).zip(right_eval.eval_pat_expr(right)).is_some_and(|(left_value, right_value)| left_value == right_value),
        (Some(_), None) | (None, Some(_)) => false,
    };
    let variant = |typeck: &TypeckResults<'tcx>, pat: &'tcx Pat<'tcx>| match pat.kind {
        PatKind::TupleStruct(path, ..) | PatKind::Struct(path, ..) => Some(typeck.qpath_res(&path, pat.hir_id)),
        _ => None,
    };
    let mut children = |left: &'tcx Pat<'tcx>, right: &'tcx Pat<'tcx>| match (left.kind, right.kind) {
        (PatKind::Wild, PatKind::Wild) | (PatKind::Never, PatKind::Never) => Some(Vec::new()),
        (PatKind::Binding(left_mode, left_binding, _, left_inner), PatKind::Binding(right_mode, right_binding, _, right_inner))
            if left_mode == right_mode && left_inner.is_some() == right_inner.is_some() && locals.insert(left_binding, right_binding).is_none_or(|mapped| mapped == right_binding) =>
            Some(left_inner.zip(right_inner).into_iter().collect()),
        (PatKind::Tuple(left_items, left_rest), PatKind::Tuple(right_items, right_rest)) | (PatKind::TupleStruct(_, left_items, left_rest), PatKind::TupleStruct(_, right_items, right_rest))
            if left_rest == right_rest && left_items.len() == right_items.len() && variant(left_typeck, left) == variant(right_typeck, right) =>
            Some(iter::zip(left_items, right_items).collect()),
        (PatKind::Struct(_, left_fields, _), PatKind::Struct(_, right_fields, _))
            if left_fields.len() == right_fields.len()
                && variant(left_typeck, left) == variant(right_typeck, right)
                && iter::zip(left_fields, right_fields).all(|(left_field, right_field)| left_typeck.field_index(left_field.hir_id) == right_typeck.field_index(right_field.hir_id)) =>
            Some(iter::zip(left_fields, right_fields).map(|(left_field, right_field)| (left_field.pat, right_field.pat)).collect()),
        (PatKind::Or(left_items), PatKind::Or(right_items)) if left_items.len() == right_items.len() => Some(iter::zip(left_items, right_items).collect()),
        (PatKind::Deref(left_inner), PatKind::Deref(right_inner)) => Some(vec![(left_inner, right_inner)]),
        (PatKind::Ref(left_inner, left_pinned, left_mutability), PatKind::Ref(right_inner, right_pinned, right_mutability)) if left_pinned == right_pinned && left_mutability == right_mutability =>
            Some(vec![(left_inner, right_inner)]),
        (PatKind::Expr(left_expr), PatKind::Expr(right_expr)) if equal_constant(Some(left_expr), Some(right_expr)) => Some(Vec::new()),
        (PatKind::Guard(left_inner, left_guard), PatKind::Guard(right_inner, right_guard))
            if left_eval.eval(left_guard).zip(right_eval.eval(right_guard)).is_some_and(|(left_value, right_value)| left_value == right_value) =>
            Some(vec![(left_inner, right_inner)]),
        (PatKind::Range(left_start, left_end, left_inclusive), PatKind::Range(right_start, right_end, right_inclusive))
            if left_inclusive == right_inclusive && equal_constant(left_start, right_start) && equal_constant(left_end, right_end) =>
            Some(Vec::new()),
        (PatKind::Slice(left_start, left_middle, left_end), PatKind::Slice(right_start, right_middle, right_end))
            if left_start.len() == right_start.len() && left_end.len() == right_end.len() && left_middle.is_some() == right_middle.is_some() =>
            Some(iter::zip(left_start, right_start).chain(left_middle.zip(right_middle)).chain(iter::zip(left_end, right_end)).collect()),
        _ => None,
    };
    left_body.params.len() == right_body.params.len()
        && iter::repeat(())
            .try_fold(iter::zip(left_body.params, right_body.params).map(|(left, right)| (left.pat, right.pat)).collect::<Vec<_>>(), |mut pending, ()| {
                let (left, right) = pending.pop().map_or(ControlFlow::Break(true), ControlFlow::Continue)?;
                pending.extend(children(left, right).map_or(ControlFlow::Break(false), ControlFlow::Continue)?);
                ControlFlow::Continue(pending)
            })
            .break_value()
            == Some(true)
}

pub(crate) fn repeatable<'tcx>(cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> bool {
    for_each_expr_without_closures(value, |expression| match expression.kind {
        ExprKind::MethodCall(_, receiver, ..) | ExprKind::Call(_, [receiver, ..])
            if let held = cx.typeck_results().expr_ty(receiver).peel_refs()
                && (fn_def_id(cx, expression).and_then(|called| associated_trait(cx.tcx, called)).is_some()
                    || !(matches!(held.kind(), ty::Str | ty::Slice(_) | ty::Array(..))
                        || held.is_diag_item(cx, sym::Vec)
                        || held.is_diag_item(cx, sym::VecDeque)
                        || held.is_lang_item(cx, LangItem::String))) =>
            ControlFlow::Break(()),
        ExprKind::Call(_, []) => ControlFlow::Break(()),
        _ => ControlFlow::Continue(()),
    })
    .is_none()
        && switch_to_eager_eval(cx, value)
}
