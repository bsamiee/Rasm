use core::cell::LazyCell;

use clippy_utils::mir::{LocalUsage, PossibleBorrowerMap, local_assignments, visit_local_usage};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::visitors::local_used_once;
use clippy_utils::{fn_def_id, fn_has_unsatisfiable_clauses, get_parent_expr, sym};
use itertools::Itertools as _;
use rustc_attr_ir::LangItem;
use rustc_data_structures::fx::FxHashMap;
use rustc_errors::Applicability;
use rustc_hir::def_id::LocalDefId;
use rustc_hir::{Body, CaptureBy, ClosureKind, CoroutineDesugaring, CoroutineKind, CoroutineSource, Expr, ExprKind, Node};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::mir::{self, AggregateKind, Location, Operand, Rvalue};
use rustc_middle::ty::{self, BorrowKind, InstanceKind, UpvarCapture};

use crate::{called_once, emit, expanded_externally, parameter_of, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|_, _| Pass<'tcx> {
    borrowers: FxHashMap<LocalDefId, PossibleBorrowerMap<'tcx, 'tcx>>,
}; REDUNDANT_CLONE_IN_CLOSURE: "clones of a captured variable inside an `FnOnce` closure or async block with no later read");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass<'tcx> {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let tcx = cx.tcx;
        let closure = match expr.kind {
            ExprKind::Closure(closure)
                if closure.capture_clause == CaptureBy::Ref
                    && !expanded_externally(cx, expr.span)
                    && match closure.kind {
                        ClosureKind::Coroutine(CoroutineKind::Desugared(CoroutineDesugaring::Async, CoroutineSource::Block)) => true,
                        ClosureKind::Closure
                            if let Some(call) = get_parent_expr(cx, expr)
                                && let Some((callee, parameter)) = parameter_of(cx, call, expr)
                                && let ty::Param(_) = parameter.kind() =>
                            called_once(tcx, callee, parameter),
                        ClosureKind::Closure | ClosureKind::Coroutine(_) | ClosureKind::CoroutineClosure(_) => false,
                    } =>
                Some((closure, tcx.hir_enclosing_body_owner(expr.hir_id))),
            _ => None,
        }
        .filter(|&(_, parent)| tcx.coroutine_kind(parent).is_none());
        let mir = LazyCell::new(|| closure.filter(|&(_, parent)| !fn_has_unsatisfiable_clauses(cx, parent.to_def_id())).map(|(_, parent)| tcx.instance_mir(InstanceKind::Item(parent.to_def_id()))));
        let aggregates = LazyCell::new(|| {
            let built_closure = closure.map(|(closure, _)| closure.def_id);
            (*mir)
                .into_iter()
                .flat_map(|mir| mir.basic_blocks.iter_enumerated())
                .flat_map(|(block, data)| data.statements.iter().enumerate().map(move |(statement_index, statement)| (Location { block, statement_index }, statement)))
                .filter_map(|(location, statement)| match statement.kind.as_assign()? {
                    (target, Rvalue::Aggregate(AggregateKind::Closure(built, _) | AggregateKind::Coroutine(built, _), operands)) if built.as_local() == built_closure =>
                        Some((location, target.as_local()?, operands)),
                    _ => None,
                })
                .collect::<Vec<_>>()
        });
        let shared = |body: &mir::Body<'tcx>, reference: mir::Local| {
            local_assignments(body, reference)
                .into_iter()
                .map(|assigned| match body.stmt_at(assigned).left().and_then(|statement| statement.kind.as_assign()) {
                    Some((_, Rvalue::Ref(_, mir::BorrowKind::Shared, source))) => source.as_local(),
                    _ => None,
                })
                .all_equal_value()
        };
        closure
            .into_iter()
            .flat_map(|(closure, parent)| tcx.closure_captures(closure.def_id).iter().enumerate().map(move |(index, captured)| (closure, parent, index, captured)))
            .filter_map(|(closure, parent, index, captured)| {
                let variable = captured.get_root_variable();
                let used = match captured.info.capture_kind {
                    UpvarCapture::ByRef(BorrowKind::Immutable) if captured.place.projections.is_empty() && captured.place.base_ty.is_lang_item(cx, LangItem::String) =>
                        local_used_once(cx, tcx.hir_body(closure.body).value, variable),
                    _ => None,
                }?;
                let reader = get_parent_expr(cx, used)?;
                let call = match reader.kind {
                    ExprKind::MethodCall(_, _, [], _) => Some(reader),
                    ExprKind::AddrOf(..) => get_parent_expr(cx, reader).filter(|call| matches!(call.kind, ExprKind::Call(_, [_]))),
                    _ => None,
                }?;
                let method = tcx.opt_associated_item(fn_def_id(cx, call)?)?.trait_item_or_self().ok()?;
                let copies = method.is_lang_item(cx, LangItem::CloneFn) || matches!(method.opt_diag_name(cx), Some(sym::to_owned_method | sym::to_string_method));
                let mir = copies.then(|| *mir).flatten()?;
                let borrowers = self.borrowers.entry(parent).or_insert_with(|| PossibleBorrowerMap::new(cx, mir));
                aggregates
                    .iter()
                    .map(|&(location, target, operands)| match operands.raw.get(index) {
                        Some(Operand::Move(reference))
                            if let Some(reference) = reference.as_local()
                                && let Ok(Some(source)) = shared(mir, reference) =>
                            borrowers.bounded_borrowers(&[], &[reference, target], source, location)
                                && matches!(visit_local_usage([source], mir, location), Some([LocalUsage { local_use_locs: [], .. }])),
                        _ => false,
                    })
                    .all_equal_value()
                    .ok()?
                    .then(|| (closure, tcx.hir_name(variable), used, call))
            })
            .for_each(|(closure, name, used, call)| {
                let capturing = tcx.def_descr(closure.def_id.to_def_id());
                let replaced = match tcx.parent_hir_node(call.hir_id) {
                    Node::ExprField(field) if field.ident.name == name => field.span,
                    _ => call.span,
                };
                emit(cx, REDUNDANT_CLONE_IN_CLOSURE, call.hir_id, call.span, format!("{capturing} clones `{name}` with no later read"), |diag| {
                    suggest(cx, call.hir_id, diag, replaced, format!("move `{name}` into the {capturing}"), snippet(cx, used.span, ".."), Applicability::MachineApplicable);
                });
            });
    }

    fn check_body_post(&mut self, cx: &LateContext<'tcx>, body: &Body<'tcx>) { self.borrowers.remove(&cx.tcx.hir_body_owner_def_id(body.id())); }
}
