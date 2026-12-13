use clippy_utils::fn_def_id;
use clippy_utils::paths::PathNS;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, MatchSource};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;

use crate::{emit, expanded_externally, fn_item_value, item_path, paths};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    serializers: FxHashMap<DefId, DefId>,
    bytes: FxHashSet<DefId>,
    mapping: FxHashSet<DefId>,
}

lint!(Pass; MANUAL_SERIALIZATION: "JSON serializers producing a string only to extract its bytes");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>) -> Self {
        let serializers = [("serde_json::to_string", "serde_json::to_vec"), ("serde_json::to_string_pretty", "serde_json::to_vec_pretty")]
            .into_iter()
            .flat_map(|(text, bytes)| {
                let alternatives = paths(tcx, PathNS::Value, &[bytes]);
                paths(tcx, PathNS::Value, &[text]).into_iter().filter_map(move |used| Some((used, *alternatives.iter().find(|method| method.krate == used.krate)?)))
            })
            .collect();
        Self {
            serializers,
            bytes: paths(tcx, PathNS::Value, &["alloc::string::String::into_bytes"]),
            mapping: paths(tcx, PathNS::Value, &["core::result::Result::map"]),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if self.serializers.is_empty() {
            return;
        }
        let (receiver, arguments) = match expr.kind {
            ExprKind::MethodCall(_, receiver, arguments, _) | ExprKind::Call(_, [receiver, arguments @ ..]) => (receiver, arguments),
            _ => return,
        };
        let Some(method) = fn_def_id(cx, expr) else { return };
        let serialized = match (receiver.kind, arguments) {
            (ExprKind::Match(branch, _, MatchSource::TryDesugar(_)), []) if self.bytes.contains(&method) && let ExprKind::Call(_, [serialized]) = branch.kind => serialized,
            (_, [formatter]) if self.mapping.contains(&method) && fn_item_value(cx, formatter).is_some_and(|formatter| self.bytes.contains(&formatter)) => receiver,
            _ => return,
        };
        if let Some(direct) = fn_def_id(cx, serialized).and_then(|serializer| self.serializers.get(&serializer))
            && !expanded_externally(cx, expr.span)
        {
            emit(cx, MANUAL_SERIALIZATION, expr.hir_id, expr.span, "JSON serialization builds a string only to take its bytes", |diag| {
                diag.help(format!("serialize directly to bytes with `{}`", item_path(cx, *direct)));
            });
        }
    }
}
