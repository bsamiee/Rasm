use core::iter;

use clippy_utils::res::MaybeQPath as _;
use itertools::{Either, Itertools as _};
use rustc_attr_ir::find_attr;
use rustc_data_structures::fx::FxIndexMap;
use rustc_hir::def::DefKind;
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::FnKind;
use rustc_hir::{Body, CRATE_HIR_ID, Expr, ExprKind, FnDecl, HirId, LetStmt, MatchSource, Node, Pat, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_span::Span;

use self::files::Sources;
use self::forwarding::forwarded;
use self::inlining::movable;
use self::visibility::Reach;
use crate::bodies::fn_item_value;
use crate::definitions::item_path;
use crate::origins::{entry, expanded_externally, exported, generated, in_test, workspace_def};
use crate::places::pattern_variant;
use crate::report::emit;

// --- [MODULES] -------------------------------------------------------------------------

mod files;
mod forwarding;
mod inlining;
mod visibility;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn dispatched(cx: &LateContext<'_>, read: HirId) -> bool {
    let tcx = cx.tcx;
    let conditional = |statement| match statement {
        StmtKind::Let(&LetStmt { els: Some(_), pat, .. }) => Some(pat),
        _ => None,
    };
    iter::once(read)
        .chain(tcx.hir_parent_id_iter(read))
        .tuple_windows()
        .map(|(child, parent)| (child, parent, tcx.hir_node(parent)))
        .take_while(|&(.., node)| !matches!(node, Node::Item(_) | Node::ImplItem(_) | Node::TraitItem(_)))
        .flat_map(|(child, parent, node)| match node {
            Node::Arm(arm) if matches!(tcx.parent_hir_node(parent), Node::Expr(Expr { kind: ExprKind::Match(_, _, MatchSource::Normal | MatchSource::Postfix), .. })) =>
                Either::Left(Some(arm.pat).into_iter()),
            Node::LetStmt(bound) => Either::Left(bound.els.filter(|otherwise| otherwise.hir_id == child).map(|_| bound.pat).into_iter()),
            Node::Block(block) => Either::Right(block.stmts.iter().take_while(move |stmt| stmt.hir_id != child).filter_map(|stmt| conditional(stmt.kind))),
            _ => Either::Left(None.into_iter()),
        })
        .any(|pattern| {
            let typeck = tcx.typeck(tcx.hir_enclosing_body_owner(pattern.hir_id));
            !pattern.walk_short(|part| pattern_variant(tcx, typeck, part).is_none_or(|variant| tcx.def_kind(variant) != DefKind::Variant || !workspace_def(cx, tcx.parent(variant))))
        })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, shared| Pass {
    orphan: bool = shared.active(ORPHAN_MODULE),
    readers: bool = shared.active(SINGLE_READER),
    forwarding: bool = shared.active(FORWARDING_FUNCTION),

    sites: FxIndexMap<LocalDefId, Option<HirId>>,
};
    ORPHAN_MODULE: "source files and `mod.rs` folders in a module's folder that no module of the package declares and no Cargo target names",
    SINGLE_READER: "private items whose single expression can move to their only reader",
    FORWARDING_FUNCTION: "a function or inherent method that calls another operation with each unchanged argument and returns the same result",
);

impl Pass {
    fn reference(&mut self, cx: &LateContext<'_>, target: Option<DefId>, node: HirId) {
        let tcx = cx.tcx;
        target
            .and_then(DefId::as_local)
            .filter(|&target| match tcx.def_kind(target) {
                DefKind::Fn | DefKind::Const | DefKind::Static { nested: false, .. } => tcx.def_kind(tcx.local_parent(target)) == DefKind::Mod,
                DefKind::AssocFn => tcx.inherent_impl_of_assoc(target.to_def_id()).is_some(),
                _ => false,
            })
            .into_iter()
            .for_each(|target| {
                self.sites.entry(target).and_modify(|site| *site = site.filter(|&seen| seen == node)).or_insert(Some(node));
            });
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        let forwarded = ((self.readers || self.forwarding) && !matches!(kind, FnKind::Closure)).then(|| forwarded(cx, body, function)).flatten();
        self.sites.extend(forwarded.filter(|_| self.readers).and_then(|(_, callee)| callee.as_local()).map(|target| (target, None)));
        let node = tcx.local_def_id_to_hir_id(function);
        forwarded
            .filter(|_| {
                self.forwarding
                    && !span.from_expansion()
                    && tcx.trait_impl_of_assoc(function.to_def_id()).is_none()
                    && tcx.trait_of_assoc(function.to_def_id()).is_none()
                    && !entry(cx, function)
                    && !tcx.codegen_fn_attrs(function).contains_extern_indicator()
                    && !generated(cx, node)
                    && !in_test(tcx, node)
            })
            .into_iter()
            .for_each(|(call, callee)| {
                let (name, target) = (item_path(cx, function.to_def_id()), item_path(cx, callee));
                emit(cx, FORWARDING_FUNCTION, node, tcx.def_span(function), format!("`{name}` passes its parameters unchanged to `{target}`"), |diag| {
                    diag.span_note(call.span, "forwarded here");
                    diag.help(format!("call `{target}` at each call site of `{name}` and delete `{name}`"));
                });
            });
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        match expr.kind {
            ExprKind::Path(qpath) if self.readers => self.reference(cx, cx.qpath_res(&qpath, expr.hir_id).opt_def_id(), expr.hir_id),
            ExprKind::MethodCall(..) if self.readers => self.reference(cx, cx.typeck_results().type_dependent_def_id(expr.hir_id), expr.hir_id),
            _ => {}
        }
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        _ = pat.opt_qpath().filter(|_| self.readers).map(|(path, id)| self.reference(cx, cx.qpath_res(path, id).opt_def_id(), pat.hir_id));
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let tcx = cx.tcx;
        let candidates = self
            .sites
            .iter()
            .filter_map(|(&target, &site)| {
                let read = site?;
                let owner = tcx.hir_enclosing_body_owner(read);
                let reader = match tcx.def_kind(owner) {
                    DefKind::AnonConst => tcx
                        .hir_parent_iter(tcx.local_def_id_to_hir_id(owner))
                        .find(|(_, found)| matches!(found, Node::Expr(_)) || found.associated_body().is_some())
                        .filter(|(_, found)| matches!(found, Node::Expr(_)))
                        .map(|(parent, _)| tcx.hir_enclosing_body_owner(parent))
                        .filter(|&reader| tcx.def_kind(reader) != DefKind::AnonConst),
                    DefKind::Const | DefKind::AssocConst | DefKind::Static { .. } if matches!(tcx.hir_node(read), Node::Expr(expr) if fn_item_value(cx, expr).is_some()) => None,
                    _ => Some(owner),
                }?;
                let caller = tcx.typeck_root_def_id_local(reader);
                (caller != target
                    && !entry(cx, caller)
                    && !entry(cx, target)
                    && !exported(cx, target)
                    && !tcx.def_span(target).from_expansion()
                    && !expanded_externally(cx, tcx.hir_span(read))
                    && !generated(cx, read)
                    && !find_attr!(tcx, target, Used { .. }))
                .then(|| (target, caller, tcx.item_name(target), read))
            })
            .collect::<Vec<_>>();
        let names = candidates.iter().map(|(_, _, name, _)| (name.as_str(), *name)).collect();
        let sources = (self.orphan || !candidates.is_empty()).then(|| Sources::read(cx, &names)).flatten();

        sources.iter().filter(|_| self.orphan).flat_map(Sources::undeclared).for_each(|(span, found)| {
            let message =
                found.map_or_else(|error| error.to_string(), |module| format!("`{}` sits in this module's folder with no module declaring it, declare it here or delete it", module.display()));
            emit(cx, ORPHAN_MODULE, CRATE_HIR_ID, span, message, |_| ());
        });

        sources
            .iter()
            .flat_map(|files| candidates.iter().copied().filter(move |&(target, _, name, _)| !files.references(tcx, target, name)))
            .filter(|&(target, caller, _, read)| {
                let module = tcx.parent_module_from_def_id(caller);
                (module == tcx.parent_module_from_def_id(target) || !dispatched(cx, read) && Reach::movable(tcx, target, module.to_def_id())) && movable(cx, target, caller, read)
            })
            .for_each(|(target, caller, name, read)| {
                let caller_name = tcx.opt_item_name(caller).map_or_else(|| tcx.def_path_str(caller.to_def_id()), |symbol| symbol.to_string());
                emit(cx, SINGLE_READER, tcx.local_def_id_to_hir_id(target), tcx.def_span(target), format!("`{name}` has one reader, `{caller_name}`"), |diag| {
                    diag.span_note(tcx.hir_span(read), "read here").help(format!("move `{name}` into `{caller_name}` and remove the separate declaration"));
                });
            });
    }
}
