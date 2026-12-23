use std::collections::hash_map::Entry;

use clippy_utils::mir::{LocalUsage, PossibleBorrowerMap, local_assignments, visit_local_usage};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::visitors::local_used_once;
use clippy_utils::{fn_def_id, fn_has_unsatisfiable_clauses, get_parent_expr, sym};
use itertools::Itertools as _;
use rustc_abi::FieldIdx;
use rustc_attr_ir::LangItem;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap};
use rustc_errors::Applicability;
use rustc_hir::def_id::LocalDefId;
use rustc_hir::{Body, CaptureBy, ClosureKind, CoroutineDesugaring, CoroutineKind, CoroutineSource, Expr, ExprKind, Node};
use rustc_index::IndexSlice;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::mir::{self, AggregateKind, Local, Location, Operand, Rvalue};
use rustc_middle::ty::{self, BorrowKind, InstanceKind, UpvarCapture};

use crate::bodies::parameter_of;
use crate::origins::expanded_externally;
use crate::report::{emit, suggest};
use crate::types::called_once;

// --- [TYPES] ---------------------------------------------------------------------------

struct Construction<'tcx> {
    location: Location,
    target: Local,
    operands: &'tcx IndexSlice<FieldIdx, Operand<'tcx>>,
}

impl Construction<'_> {
    fn captured_local(&self, mir: &mir::Body<'_>, index: FieldIdx) -> Option<(Local, Local)> {
        let reference = match self.operands.get(index) {
            Some(Operand::Move(reference)) => reference.as_local(),
            _ => None,
        }?;
        let source = local_assignments(mir, reference)
            .into_iter()
            .map(|assigned| match mir.stmt_at(assigned).left().and_then(|statement| statement.kind.as_assign()) {
                Some((_, Rvalue::Ref(_, mir::BorrowKind::Shared, source))) => source.as_local(),
                _ => None,
            })
            .all_equal_value()
            .ok()??;
        Some((reference, source))
    }
}

struct Captures<'tcx> {
    mir: &'tcx mir::Body<'tcx>,
    borrowers: PossibleBorrowerMap<'tcx, 'tcx>,
    constructions: FxHashMap<LocalDefId, Vec<Construction<'tcx>>>,
}

impl<'tcx> Captures<'tcx> {
    fn new(cx: &LateContext<'tcx>, parent: LocalDefId) -> Self {
        let mir = cx.tcx.instance_mir(InstanceKind::Item(parent.to_def_id()));
        let constructions = mir
            .basic_blocks
            .iter_enumerated()
            .flat_map(|(block, data)| {
                data.statements.iter().enumerate().filter_map(move |(statement_index, statement)| match statement.kind.as_assign()? {
                    (target, Rvalue::Aggregate(AggregateKind::Closure(built, _) | AggregateKind::Coroutine(built, _), operands)) =>
                        Some((built.as_local()?, Construction { location: Location { block, statement_index }, target: target.as_local()?, operands })),
                    _ => None,
                })
            })
            .into_group_map_with_hasher(FxBuildHasher);
        Self { mir, borrowers: PossibleBorrowerMap::new(cx, mir), constructions }
    }

    fn can_move(&mut self, closure: LocalDefId, index: FieldIdx) -> bool {
        self.constructions.get(&closure).is_some_and(|sites| {
            sites.iter().all(|site| {
                site.captured_local(self.mir, index).is_some_and(|(reference, source)| {
                    self.borrowers.bounded_borrowers(&[], &[reference, site.target], source, site.location)
                        && matches!(visit_local_usage([source], self.mir, site.location), Some([LocalUsage { local_use_locs: [], .. }]))
                })
            })
        })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, _| Pass<'tcx> {
    bodies: FxHashMap<LocalDefId, Captures<'tcx>>,
}; REDUNDANT_CLONE_IN_CLOSURE: "clones of a captured variable inside an `FnOnce` closure or async block with no later read");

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
                        _ => false,
                    } =>
                Some(closure),
            _ => None,
        };

        closure
            .into_iter()
            .filter_map(|closure| {
                let parent = tcx.hir_enclosing_body_owner(expr.hir_id);
                tcx.coroutine_kind(parent).is_none().then_some((closure, parent))
            })
            .flat_map(|(closure, parent)| tcx.closure_captures(closure.def_id).iter().enumerate().map(move |(index, captured)| (closure, parent, index, captured)))
            .filter_map(|(closure, parent, index, captured)| {
                let variable = captured.get_root_variable();
                let used = match captured.info.capture_kind {
                    UpvarCapture::ByRef(BorrowKind::Immutable) if captured.place.projections.is_empty() && captured.place.base_ty.is_lang_item(tcx, LangItem::String) =>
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
                (method.is_lang_item(cx, LangItem::CloneFn) || matches!(method.opt_diag_name(cx), Some(sym::to_owned_method | sym::to_string_method))).then_some(())?;
                let bodies = match self.bodies.entry(parent) {
                    Entry::Occupied(body) => Some(body.into_mut()),
                    Entry::Vacant(body) => (!fn_has_unsatisfiable_clauses(cx, parent.to_def_id())).then(|| body.insert(Captures::new(cx, parent))),
                }?;
                bodies.can_move(closure.def_id, FieldIdx::from_usize(index)).then(|| (closure, tcx.hir_name(variable), used, call))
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

    fn check_body_post(&mut self, cx: &LateContext<'tcx>, body: &Body<'tcx>) { self.bodies.remove(&cx.tcx.hir_body_owner_def_id(body.id())); }
}
