use core::mem;
use std::sync::Arc;

use clippy_utils::macros::{FormatArgsStorage, MacroCall, find_format_arg_expr, macro_backtrace};
use clippy_utils::paths::PathNS;
use clippy_utils::{fn_def_id, peel_hir_expr_refs};
use rustc_ast::{Crate, FormatArgs, FormatArgsPiece, FormatOptions, FormatTrait};
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_data_structures::sync::Lock;
use rustc_hir::def_id::{DefId, LocalDefId, LocalDefIdMap};
use rustc_hir::{Expr, ExprKind, HirId, HirIdSet};
use rustc_lint::{EarlyContext, EarlyLintPass, LateContext, LintPass, LintStore, LintVec};
use rustc_middle::ty::{self, TyCtxt};
use rustc_span::{MacroKind, Span};

use crate::{Shared, paths};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct FormatArgsCollector {
    pub(crate) format_args: FxHashMap<Span, FormatArgs>,
    pub(crate) storage: FormatArgsStorage,
}

pub(crate) struct Recorded {
    pub(crate) value: FxHashSet<DefId>,
    record: FxHashSet<DefId>,
    wrappers: FxHashSet<DefId>,
}

impl Recorded {
    pub(crate) fn new(tcx: TyCtxt<'_>) -> Self {
        Self {
            value: paths(tcx, PathNS::Type, &["tracing_core::field::Value"]),
            record: paths(tcx, PathNS::Value, &["tracing::span::Span::record"]),
            wrappers: paths(tcx, PathNS::Value, &["tracing_core::field::display", "tracing_core::field::debug"]),
        }
    }

    pub(crate) fn field<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(&'tcx Expr<'tcx>, Span, bool)> {
        let typeck = cx.typeck_results();
        let recorded = match expr.kind {
            ExprKind::Cast(recorded, _)
                if let ty::Ref(_, object, _) = typeck.expr_ty(expr).kind()
                    && let ty::Dynamic(predicates, ..) = object.kind()
                    && predicates.principal_def_id().is_some_and(|principal| self.value.contains(&principal)) =>
                Some(recorded),
            ExprKind::Call(_, [_, _, recorded]) | ExprKind::MethodCall(_, _, [_, recorded], _) if fn_def_id(cx, expr).is_some_and(|method| self.record.contains(&method)) => Some(recorded),
            _ => None,
        }?;
        let call = expr.span.source_callsite();
        (!call.from_expansion() && !macro_backtrace(expr.span).any(|expansion| matches!(expansion.kind, MacroKind::Attr | MacroKind::Derive))).then(|| {
            let value = peel_hir_expr_refs(recorded).0;
            match value.kind {
                ExprKind::Call(_, [shown]) if fn_def_id(cx, value).is_some_and(|wrapper| self.wrappers.contains(&wrapper)) => (peel_hir_expr_refs(shown).0, call, true),
                _ => (value, call, false),
            }
        })
    }
}

#[derive(Clone, Default)]
pub(crate) struct Renderings(Arc<Lock<LocalDefIdMap<HirIdSet>>>);

impl Renderings {
    pub(crate) fn record(&self, cx: &LateContext<'_>, source: HirId) { _ = self.0.lock().entry(cx.tcx.typeck_root_def_id_local(cx.tcx.hir_enclosing_body_owner(source))).or_default().insert(source); }

    pub(crate) fn take(&self, owner: LocalDefId) -> HirIdSet { self.0.lock().remove(&owner).unwrap_or_default() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn displayed<'tcx>(cx: &LateContext<'tcx>, format_args: &FormatArgsStorage, expr: &'tcx Expr<'tcx>, call: &MacroCall) -> Option<&'tcx Expr<'tcx>> {
    let args = format_args.get(cx, expr, call.expn)?;
    match (args.arguments.all_args(), &args.template) {
        ([argument], [FormatArgsPiece::Placeholder(placeholder)]) if placeholder.format_trait == FormatTrait::Display && placeholder.format_options == FormatOptions::default() =>
            find_format_arg_expr(expr, argument),
        _ => None,
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl LintPass for FormatArgsCollector {
    fn name(&self) -> &'static str { "FormatArgsCollector" }
    fn get_lints(&self) -> LintVec { LintVec::new() }
}

impl EarlyLintPass for FormatArgsCollector {
    fn check_expr(&mut self, _: &EarlyContext<'_>, expr: &rustc_ast::Expr) {
        if let rustc_ast::ExprKind::FormatArgs(args) = &expr.kind {
            self.format_args.insert(expr.span.with_parent(None), (**args).clone());
        }
    }

    fn check_crate_post(&mut self, _: &EarlyContext<'_>, _: &Crate) { self.storage.set(mem::take(&mut self.format_args)); }
}

pub(crate) fn register(store: &mut LintStore, shared: &Shared) {
    let storage = shared.format_args.clone();
    store.register_early_lint_pass(Box::new(move || Box::new(FormatArgsCollector { format_args: FxHashMap::default(), storage: storage.clone() })));
}
