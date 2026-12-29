use core::iter;
use core::ops::ControlFlow;

use clippy_utils::consts::ConstEvalCtxt;
use clippy_utils::eager_or_lazy::switch_to_eager_eval;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{fn_def_id, get_async_fn_body, get_parent_expr, over, sym};
use itertools::{Either, Itertools as _};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::smallvec::SmallVec;
use rustc_hir::def::{CtorKind, DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{
    Arm, Body, BodyId, Closure, ClosureKind, CoroutineKind, CoroutineSource, Expr, ExprKind, HirId, HirIdMap, ItemLocalId, LetStmt, LoopSource, MatchSource, Node, Pat, PatExpr, PatExprKind, PatKind,
    UnOp,
};
use rustc_index::IndexVec;
use rustc_lint::LateContext;
use rustc_middle::ty::{self, FieldDef, Ty, TyCtxt, TypeckResults, TypingEnv, VariantDef};
use rustc_span::{DesugaringKind, Span};

use crate::definitions::associated_trait;
use crate::types::{is_text, signature};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const NESTING_LIMIT: usize = 3;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) enum Nesting {
    Traversal,
    Decision,
    Callback,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NESTING]

pub(crate) fn deepest(tcx: TyCtxt<'_>, function: LocalDefId) -> Option<(usize, &Expr<'_>)> {
    let body = tcx.hir_maybe_body_owned_by(function)?;
    let HirId { owner, local_id: root } = get_async_fn_body(tcx, body).unwrap_or(body.value).hir_id;
    let nodes = &tcx.hir_owner_nodes(owner).nodes;
    let mut depths = IndexVec::from_elem(None, nodes);
    depths[ItemLocalId::ZERO] = Some(None);
    depths[root] = Some(Some(0));
    let mut pending = SmallVec::<[_; 16]>::new();

    nodes
        .iter()
        .filter_map(|parented| match parented.node {
            Node::Expr(expr) => Some(expr),
            _ => None,
        })
        .filter_map(|expr| {
            let node = iter::successors(Some(expr.hir_id.local_id), |&child| Some(nodes[child].parent)).find(|&node| match depths[node] {
                Some(_) => true,
                None => {
                    pending.push(node);
                    false
                }
            })?;
            let depth = pending.drain(..).rev().fold(depths[node].flatten(), |depth, child| {
                let parent = nodes[child].parent;
                let depth = depth.map(|depth| depth + usize::from(nesting(tcx, HirId { owner, local_id: child }, HirId { owner, local_id: parent }).is_some()));
                depths[child] = Some(depth);
                depth
            });
            Some((depth?, expr))
        })
        .max_by_key(|&(levels, expr)| (levels, !expr.span.from_expansion()))
}

pub(crate) fn levels(tcx: TyCtxt<'_>, root: HirId, node: HirId) -> Option<usize> {
    let path = iter::once(node).chain(tcx.hir_parent_id_iter(node)).tuple_windows();
    (node == root).then_some(0).or_else(|| {
        path.scan(0, |depth, (child, parent)| {
            *depth += usize::from(nesting(tcx, child, parent).is_some());
            Some((parent, *depth))
        })
        .find_map(|(parent, depth)| (parent == root).then_some(depth))
    })
}

pub(crate) fn nesting(tcx: TyCtxt<'_>, child: HirId, parent: HirId) -> Option<Nesting> {
    match tcx.hir_node(parent) {
        Node::Expr(&Expr { kind: ExprKind::If(_, then, _), span, .. }) if span.is_desugaring(DesugaringKind::WhileLoop) =>
            (then.hir_id == child && span.parent_callsite().is_some_and(|written| !written.from_expansion())).then_some(Nesting::Traversal),
        Node::Expr(&Expr { kind: ExprKind::If(_, then, otherwise), span, .. }) =>
            (!span.from_expansion() && (then.hir_id == child || matches!(otherwise, Some(branch) if branch.hir_id == child && !matches!(branch.kind, ExprKind::If(..))))).then_some(Nesting::Decision),
        Node::Expr(&Expr { kind: ExprKind::Loop(_, _, LoopSource::While, _), .. }) => None,
        Node::Expr(&Expr { kind: ExprKind::Loop(_, _, LoopSource::Loop, _), span, .. }) => (!span.from_expansion()).then_some(Nesting::Traversal),
        Node::Expr(&Expr { kind: ExprKind::Loop(..), span, .. }) =>
            iter::successors(Some(span), |held| held.desugaring_kind().and(held.parent_callsite())).last().filter(|written| !written.from_expansion()).map(|_| Nesting::Traversal),
        Node::Expr(&Expr { kind: ExprKind::Closure(&Closure { kind, .. }), span, .. }) =>
            (!span.from_expansion() && !matches!(kind, ClosureKind::Coroutine(CoroutineKind::Desugared(_, CoroutineSource::Closure | CoroutineSource::Fn)))).then_some(Nesting::Callback),
        Node::Arm(&Arm { body, .. }) => (body.hir_id == child
            && !body.span.from_expansion()
            && matches!(tcx.parent_hir_node(parent), Node::Expr(Expr { kind: ExprKind::Match(_, _, MatchSource::Normal | MatchSource::Postfix), .. })))
        .then_some(Nesting::Decision),
        Node::LetStmt(&LetStmt { els: Some(otherwise), span, .. }) => (otherwise.hir_id == child && !span.from_expansion()).then_some(Nesting::Decision),
        _ => None,
    }
}

// --- [CALLS_AND_PARAMETERS]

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

pub(crate) fn parameters_match(tcx: TyCtxt<'_>, locals: &mut HirIdMap<HirId>, left_id: BodyId, right_id: BodyId) -> bool {
    let [left, right] = [left_id, right_id].map(|body| tcx.hir_body(body).params);
    let [left_eval, right_eval] = [left_id, right_id].map(|body| {
        let typeck = tcx.typeck_body(body);
        ConstEvalCtxt::with_env(tcx, TypingEnv::non_body_analysis(tcx, typeck.hir_owner.def_id), typeck)
    });
    over(left, right, |left, right| {
        let mut parts = SmallVec::<[_; 4]>::new();
        left.pat.walk_always(|part| parts.push(part.hir_id));
        let mut parts = parts.into_iter();
        right.pat.walk_short(|part| parts.next().is_some_and(|id| pattern_matches(locals, [&left_eval, &right_eval], tcx.hir_node(id).expect_pat(), part))) && parts.next().is_none()
    })
}

pub(crate) fn pattern_matches(locals: &mut HirIdMap<HirId>, [left_eval, right_eval]: [&ConstEvalCtxt<'_>; 2], first: &Pat<'_>, second: &Pat<'_>) -> bool {
    let [left_typeck, right_typeck] = [left_eval, right_eval].map(|eval| eval.typeck);
    let equal_constant = |left: Option<&PatExpr<'_>>, right: Option<&PatExpr<'_>>| match (left, right) {
        (None, None) => true,
        (Some(left), Some(right)) =>
            pattern_path(left_typeck, left).is_some_and(|path| Some(path) == pattern_path(right_typeck, right))
                || left_eval.eval_pat_expr(left).zip(right_eval.eval_pat_expr(right)).is_some_and(|(left_value, right_value)| left_value == right_value),
        (Some(_), None) | (None, Some(_)) => false,
    };
    match (first.kind, second.kind) {
        (PatKind::Wild, PatKind::Wild) | (PatKind::Never, PatKind::Never) | (PatKind::Deref(_), PatKind::Deref(_)) => true,
        (PatKind::Binding(left_mode, left_binding, _, left_inner), PatKind::Binding(right_mode, right_binding, _, right_inner)) =>
            left_mode == right_mode && left_inner.is_some() == right_inner.is_some() && locals.insert(left_binding, right_binding).is_none_or(|mapped| mapped == right_binding),
        (PatKind::Tuple(left_items, left_rest), PatKind::Tuple(right_items, right_rest)) => left_rest == right_rest && left_items.len() == right_items.len(),
        (PatKind::TupleStruct(left_path, left_items, left_rest), PatKind::TupleStruct(right_path, right_items, right_rest)) =>
            left_rest == right_rest && left_items.len() == right_items.len() && left_typeck.qpath_res(&left_path, first.hir_id) == right_typeck.qpath_res(&right_path, second.hir_id),
        (PatKind::Struct(left_path, left_fields, _), PatKind::Struct(right_path, right_fields, _)) =>
            left_typeck.qpath_res(&left_path, first.hir_id) == right_typeck.qpath_res(&right_path, second.hir_id)
                && over(left_fields, right_fields, |left, right| left_typeck.field_index(left.hir_id) == right_typeck.field_index(right.hir_id)),
        (PatKind::Or(left_items), PatKind::Or(right_items)) => left_items.len() == right_items.len(),
        (PatKind::Ref(_, left_pinned, left_mutability), PatKind::Ref(_, right_pinned, right_mutability)) => left_pinned == right_pinned && left_mutability == right_mutability,
        (PatKind::Expr(left_expr), PatKind::Expr(right_expr)) => equal_constant(Some(left_expr), Some(right_expr)),
        (PatKind::Guard(_, left_guard), PatKind::Guard(_, right_guard)) =>
            left_eval.eval(left_guard).zip(right_eval.eval(right_guard)).is_some_and(|(left_value, right_value)| left_value == right_value),
        (PatKind::Range(left_start, left_end, left_inclusive), PatKind::Range(right_start, right_end, right_inclusive)) =>
            left_inclusive == right_inclusive && equal_constant(left_start, right_start) && equal_constant(left_end, right_end),
        (PatKind::Slice(left_start, left_middle, left_end), PatKind::Slice(right_start, right_middle, right_end)) =>
            left_start.len() == right_start.len() && left_end.len() == right_end.len() && left_middle.is_some() == right_middle.is_some(),
        _ => false,
    }
}

fn pattern_path<'tcx>(typeck: &TypeckResults<'tcx>, expr: &PatExpr<'_>) -> Option<(Res, ty::GenericArgs<'tcx>)> {
    match expr.kind {
        PatExprKind::Path(path) => Some((typeck.qpath_res(&path, expr.hir_id), typeck.node_args(expr.hir_id))),
        PatExprKind::Lit { .. } => None,
    }
}

pub(crate) const fn receiver_and_arguments<'hir>(call: &'hir Expr<'hir>) -> Option<(Span, &'hir Expr<'hir>, &'hir [Expr<'hir>])> {
    match call.kind {
        ExprKind::MethodCall(segment, receiver, arguments, _) => Some((segment.ident.span, receiver, arguments)),
        ExprKind::Call(callee, [receiver, arguments @ ..]) => Some((callee.span, receiver, arguments)),
        _ => None,
    }
}

// --- [EXPRESSION_VALUES]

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

pub(crate) fn literal_or_const(typeck: &TypeckResults<'_>, expr: &Expr<'_>) -> bool {
    matches!(expr.kind, ExprKind::Lit(_))
        || matches!(expr.kind, ExprKind::Unary(UnOp::Neg, operand) if matches!(operand.kind, ExprKind::Lit(_)))
        || matches!(expr.kind, ExprKind::Path(qpath) if matches!(typeck.qpath_res(&qpath, expr.hir_id), Res::Def(DefKind::Const | DefKind::AssocConst | DefKind::Ctor(_, CtorKind::Const), _)))
}

pub(crate) fn repeatable<'tcx>(cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> bool {
    for_each_expr_without_closures(value, |expression| match expression.kind {
        ExprKind::MethodCall(_, receiver, ..) | ExprKind::Call(_, [receiver, ..])
            if let held = cx.typeck_results().expr_ty(receiver).peel_refs()
                && (fn_def_id(cx, expression).and_then(|called| associated_trait(cx.tcx, called)).is_some()
                    || !(matches!(held.kind(), ty::Str | ty::Slice(_) | ty::Array(..))
                        || held.is_diag_item(cx, sym::Vec)
                        || held.is_diag_item(cx, sym::VecDeque)
                        || held.is_lang_item(cx.tcx, LangItem::String))) =>
            ControlFlow::Break(()),
        ExprKind::Call(_, []) => ControlFlow::Break(()),
        _ => ControlFlow::Continue(()),
    })
    .is_none()
        && switch_to_eager_eval(cx, value)
}

pub(crate) fn text_view<'tcx>(cx: &LateContext<'tcx>, inner: &'tcx Expr<'tcx>) -> Option<&'tcx Expr<'tcx>> {
    let typeck = cx.typeck_results();
    match inner.kind {
        ExprKind::AddrOf(_, _, operand) => Some(operand),
        ExprKind::Unary(UnOp::Deref, operand) if is_text(cx, typeck.expr_ty(operand)) => Some(operand),
        ExprKind::MethodCall(_, receiver, [], _)
            if is_text(cx, typeck.expr_ty(receiver))
                && is_text(cx, typeck.expr_ty(inner))
                && let Some(method) = fn_def_id(cx, inner)
                && (cx.tcx.is_diagnostic_item(sym::string_as_str, method)
                    || matches!(associated_trait(cx.tcx, method).opt_diag_name(cx), Some(sym::AsRef | sym::Borrow | sym::Deref | sym::ToOwned | sym::ToString | sym::From | sym::Into))) =>
            Some(receiver),
        ExprKind::Call(_, [argument])
            if is_text(cx, typeck.expr_ty(argument)) && matches!(fn_def_id(cx, inner).and_then(|method| associated_trait(cx.tcx, method)).opt_diag_name(cx), Some(sym::From | sym::Into)) =>
            Some(argument),
        _ => None,
    }
}
