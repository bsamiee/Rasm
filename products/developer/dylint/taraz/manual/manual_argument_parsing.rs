use clippy_utils::higher::ForLoop;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeResPath as _};
use clippy_utils::{expr_or_init, fn_def_id, peel_hir_expr_while, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Node};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;

use crate::{associated_trait, emit, expanded_externally, item_path, paths, receiver_and_arguments};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    readers: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["std::env::args", "std::env::args_os"]),
    adapters: FxHashSet<DefId> = paths(tcx, PathNS::Value, &[
        "core::iter::Iterator::skip", "core::iter::Iterator::take", "core::iter::Iterator::rev", "core::iter::Iterator::enumerate",
        "core::iter::Iterator::by_ref", "core::iter::Iterator::peekable", "core::iter::Iterator::collect", "core::iter::Iterator::fuse",
        "core::iter::IntoIterator::into_iter", "core::iter::Iterator::chain", "core::iter::Iterator::step_by", "slice::iter", "alloc::vec::Vec::as_slice",
    ]),
    selections: FxHashSet<DefId> = paths(tcx, PathNS::Value, &[
        "core::iter::Iterator::next", "core::iter::Iterator::nth", "core::iter::Iterator::last", "core::iter::Iterator::next_chunk",
        "core::iter::DoubleEndedIterator::next_back", "core::iter::DoubleEndedIterator::nth_back", "core::iter::Iterator::eq", "core::iter::Iterator::cmp",
        "slice::first", "slice::last", "slice::get", "slice::split_first", "slice::split_last", "slice::contains", "core::iter::Peekable::peek", "alloc::vec::Vec::pop",
    ]),
}; MANUAL_ARGUMENT_PARSING: "manual reads of individual process arguments");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let source = match expr.kind {
            ExprKind::Index(base, index, _) if cx.typeck_results().expr_ty(index).is_integral() => Some(base),
            ExprKind::DropTemps(_) => ForLoop::hir(expr).map(|looped| looped.arg),
            ExprKind::Call(..) | ExprKind::MethodCall(..)
                if let Some(method) = fn_def_id(cx, expr)
                    && let Some((_, receiver, arguments)) = receiver_and_arguments(expr)
                    && (self.selections.contains(&method)
                        || matches!(associated_trait(cx.tcx, method).opt_diag_name(cx), Some(sym::Iterator | sym::DoubleEndedIterator))
                            && arguments.iter().any(|arg| matches!(cx.typeck_results().expr_ty(arg).kind(), ty::Closure(..) | ty::FnDef(..) | ty::FnPtr(..)))) =>
                Some(receiver),
            _ => None,
        };
        if let Some(source) = source
            && !expanded_externally(cx, expr.span)
            && let origin = peel_hir_expr_while(source, |part| match part.kind {
                ExprKind::AddrOf(_, _, value) => Some(value),
                ExprKind::Path(_)
                    if let Some(binding) = part.res_local_id()
                        && let Node::LetStmt(local) = cx.tcx.parent_hir_node(binding) =>
                    local.init,
                _ if fn_def_id(cx, part).is_some_and(|method| self.adapters.contains(&method)) => receiver_and_arguments(part).map(|(_, receiver, _)| receiver),
                _ => None,
            })
            && let ExprKind::Call(callee, []) = origin.kind
            && !expanded_externally(cx, origin.span)
            && let Some(reader) = expr_or_init(cx, callee).res(cx).opt_def_id().filter(|named| self.readers.contains(named))
        {
            emit(cx, MANUAL_ARGUMENT_PARSING, expr.hir_id, expr.span, format!("`{}` reads process arguments by hand", item_path(cx, reader)), |diag| {
                diag.help("derive `clap::Parser` on the argument record and read it through `Parser::parse` in `main`");
            });
        }
    }
}
