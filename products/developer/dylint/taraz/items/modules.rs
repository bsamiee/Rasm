use core::cell::LazyCell;
use core::iter;
use std::rc::Rc;

use cargo_metadata::Metadata;
use clippy_utils::res::MaybeQPath as _;
use itertools::{Either, Itertools as _};
use rustc_attr_ir::find_attr;
use rustc_data_structures::fx::{FxHashSet, FxIndexMap};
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
    metadata: Rc<LazyCell<cargo_metadata::Result<Metadata>>> = shared.metadata.clone(),

    sites: FxIndexMap<LocalDefId, Option<(LocalDefId, HirId)>>,
    forwards: FxHashSet<HirId>,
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
            .filter(|target| self.sites.get(target).is_none_or(Option::is_some))
            .map(|target| (target, tcx.hir_enclosing_body_owner(node)))
            .map(|(target, owner)| match tcx.def_kind(owner) {
                DefKind::AnonConst => (
                    target,
                    tcx.hir_parent_iter(tcx.local_def_id_to_hir_id(owner))
                        .find(|(_, found)| matches!(found, Node::Expr(_)) || found.associated_body().is_some())
                        .filter(|(_, found)| matches!(found, Node::Expr(_)))
                        .map(|(parent, _)| tcx.hir_enclosing_body_owner(parent))
                        .filter(|&reader| tcx.def_kind(reader) != DefKind::AnonConst),
                ),
                _ => (target, Some(owner)),
            })
            .map(|(target, reader)| {
                let site = reader.map(|reader| tcx.typeck_root_def_id_local(reader)).filter(|_| !expanded_externally(cx, tcx.hir_span(node)) && !generated(cx, node) && !self.forwards.contains(&node));
                (target, site)
            })
            .filter(|&(target, site)| site != Some(target))
            .into_iter()
            .for_each(|(target, reader)| {
                let site = reader.map(|reader| (reader, node));
                self.sites.entry(target).and_modify(|prior| *prior = prior.filter(|&seen| Some(seen) == site)).or_insert(site);
            });
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        let forwarded = ((self.readers || self.forwarding) && !matches!(kind, FnKind::Closure)).then(|| forwarded(cx, body, function)).flatten();
        self.forwards.extend(forwarded.filter(|_| self.readers).map(|(call, _)| match call.kind {
            ExprKind::Call(path, _) => path.hir_id,
            _ => call.hir_id,
        }));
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
        let symbols = self.sites.iter().filter_map(|(&target, site)| site.map(|_| tcx.item_name(target))).collect::<FxHashSet<_>>();
        let names = symbols.iter().map(|name| (name.as_str(), *name)).collect();
        let sources = (self.orphan || !symbols.is_empty()).then(|| Sources::read(cx, &self.metadata, &names)).flatten();

        sources.iter().filter(|_| self.orphan).flat_map(Sources::undeclared).for_each(|(span, found)| {
            let message =
                found.map_or_else(|error| error.to_string(), |module| format!("`{}` sits in this module's folder with no module declaring it, declare it here or delete it", module.display()));
            emit(cx, ORPHAN_MODULE, CRATE_HIR_ID, span, message, |_| ());
        });

        sources
            .iter()
            .flat_map(|files| iter::repeat(files).zip(&self.sites))
            .filter_map(|(files, (&target, &site))| {
                let (caller, read) = site?;
                let (name, module) = (tcx.item_name(target), tcx.parent_module_from_def_id(caller));
                let owner = tcx.hir_enclosing_body_owner(read);
                let listed =
                    matches!(tcx.def_kind(owner), DefKind::Const | DefKind::AssocConst | DefKind::Static { .. }) && matches!(tcx.hir_node(read), Node::Expr(expr) if fn_item_value(cx, expr).is_some());
                (!listed
                    && !entry(cx, caller)
                    && !tcx.def_span(target).from_expansion()
                    && !exported(cx, target)
                    && !entry(cx, target)
                    && !find_attr!(tcx, target, Used { .. })
                    && !files.references(tcx, target, name))
                .then_some((target, caller, name, read, module, module == tcx.parent_module_from_def_id(target)))
            })
            .filter(|&(target, caller, _, read, module, co_located)| (co_located || !dispatched(cx, read) && Reach::movable(tcx, target, module.to_def_id())) && movable(cx, target, caller, read))
            .for_each(|(target, caller, name, read, ..)| {
                let caller_name = tcx.item_name(caller);
                emit(cx, SINGLE_READER, tcx.local_def_id_to_hir_id(target), tcx.def_span(target), format!("`{name}` has one reader, `{caller_name}`"), |diag| {
                    diag.span_note(tcx.hir_span(read), "read here").help(format!("move `{name}` into `{caller_name}` and remove the separate declaration"));
                });
            });
    }
}
