use core::cell::LazyCell;

use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{FieldDef, HirId, ItemKind, OwnerNode, Path, UseKind, UseTree};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;
use rustc_span::def_id::LOCAL_CRATE;
use rustc_span::{Ident, kw};

use crate::{emit, expanded_externally, exported};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(
    NEEDLESS_IMPORT_RENAME: "named aliases in imports and re-exports",
    REEXPORTED_DEPENDENCY: "exported `use` items naming a dependency's module, glob, value, or macro, or a dependency type or trait no exported signature names"
);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn signature_items(cx: &LateContext<'_>) -> FxHashSet<DefId> {
    struct Signatures<'tcx> {
        tcx: TyCtxt<'tcx>,
        named: FxHashSet<DefId>,
    }
    impl<'tcx> Visitor<'tcx> for Signatures<'tcx> {
        fn visit_field_def(&mut self, s: &'tcx FieldDef<'tcx>) {
            if self.tcx.visibility(s.def_id).is_public() {
                intravisit::walk_field_def(self, s);
            }
        }

        fn visit_path(&mut self, path: &Path<'tcx>, _: HirId) {
            for res in path.segments.iter().map(|segment| segment.res).chain([path.res]) {
                match res {
                    Res::Def(kind, named)
                        if self.named.insert(named)
                            && kind == DefKind::TyAlias
                            && let Some(alias) = named.as_local() =>
                        self.visit_item(self.tcx.hir_expect_item(alias)),
                    _ => (),
                }
            }
            intravisit::walk_path(self, path);
        }
    }
    let tcx = cx.tcx;
    let mut signatures = Signatures { tcx, named: FxHashSet::default() };
    let reached = |item: LocalDefId| cx.effective_visibilities.is_exported(item);
    let signed = tcx.hir_crate_items(()).owners().filter(|&owner| match tcx.def_kind(owner) {
        DefKind::Impl { of_trait: true } => tcx.type_of(owner).instantiate_identity().skip_normalization().peel_refs().ty_adt_def().and_then(|adt| adt.did().as_local()).is_some_and(reached),
        DefKind::Impl { of_trait: false } | DefKind::Use => false,
        _ => reached(owner.def_id),
    });
    for owner in signed {
        match tcx.hir_owner_node(owner) {
            OwnerNode::Item(node) => signatures.visit_item(node),
            OwnerNode::ImplItem(node) => signatures.visit_impl_item(node),
            OwnerNode::TraitItem(node) => signatures.visit_trait_item(node),
            _ => (),
        }
    }
    signatures.named
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_crate(&mut self, cx: &LateContext<'tcx>) {
        gen fn leaves<'hir>(root: UseTree<'hir>, root_node: HirId) -> (UseTree<'hir>, HirId, Option<Ident>) {
            let named = |tree: UseTree<'hir>, parent| tree.prefix.segments.iter().rev().map(|segment| segment.ident).find(|ident| ident.name != kw::SelfLower).or(parent);
            let root_name = named(root, None);
            let UseKind::Nested { items: children } = root.kind else {
                yield (root, root_node, root_name);
                return;
            };
            let mut pending = children.iter().rev().map(|&(nested, node, _)| (nested, node, root_name)).collect::<Vec<_>>();
            while let Some((tree, at, parent)) = pending.pop() {
                let original = named(tree, parent);
                match tree.kind {
                    UseKind::Nested { items } => pending.extend(items.iter().rev().map(|&(nested, node, _)| (nested, node, original))),
                    UseKind::Single(_) | UseKind::Glob => yield (tree, at, original),
                }
            }
        }

        let tcx = cx.tcx;
        let signatures = LazyCell::new(|| signature_items(cx));
        let authored = tcx.hir_free_items().map(|id| tcx.hir_item(id)).filter(|item| matches!(item.kind, ItemKind::Use(_) | ItemKind::ExternCrate(Some(_), _)) && !expanded_externally(cx, item.span));
        for item in authored {
            match item.kind {
                ItemKind::ExternCrate(Some(original), alias) if alias.name != kw::Underscore && (original != kw::SelfLower || alias.name != tcx.crate_name(LOCAL_CRATE)) => {
                    emit(cx, NEEDLESS_IMPORT_RENAME, item.hir_id(), alias.span, format!("`{original}` is imported as `{alias}`"), |diag| {
                        diag.help("name the crate directly at each use and remove its alias");
                    });
                }
                ItemKind::Use(root) => {
                    let public = tcx.visibility(item.owner_id).is_public() && exported(cx, tcx.parent_module_from_def_id(item.owner_id.def_id).to_local_def_id());
                    for (tree, node, original) in leaves(root, item.hir_id()) {
                        let dependency = public.then(|| tree.prefix.res.present_items().find_map(|res| res.opt_def_id().filter(|imported| !imported.is_local()))).flatten();
                        let exposed = dependency.and_then(|imported| match (tree.kind, tree.prefix.res.type_ns) {
                            (UseKind::Glob, _) | (_, Some(Res::Def(DefKind::Mod, _))) => Some((imported, " whole")),
                            (_, Some(Res::Def(kind @ (DefKind::Struct | DefKind::Enum | DefKind::Union | DefKind::ForeignTy | DefKind::Trait | DefKind::TraitAlias | DefKind::TyAlias), declared)))
                                if signatures.contains(&declared)
                                    || kind == DefKind::TyAlias
                                        && tcx.type_of(declared).instantiate_identity().skip_normalization().ty_adt_def().is_some_and(|adt| signatures.contains(&adt.did())) =>
                                None,
                            _ => Some((imported, ", which no exported signature takes or returns")),
                        });
                        match (exposed, tree.kind, original) {
                            (Some((imported, reach)), _, _) => {
                                let path = tcx.def_path_str(imported);
                                emit(cx, REEXPORTED_DEPENDENCY, node, tree.prefix.span, format!("`pub use` exports `{path}`{reach}"), |diag| {
                                    diag.help(format!("delete the re-export and import `{path}` in each consumer"));
                                });
                            }
                            (None, UseKind::Single(alias), Some(original)) if ![kw::SelfLower, kw::Underscore].contains(&alias.name) && original.span != alias.span => {
                                emit(cx, NEEDLESS_IMPORT_RENAME, node, alias.span, format!("`{original}` is imported as `{alias}`"), |diag| {
                                    diag.help(match (public, tree.prefix.res.present_items().filter_map(|res| res.opt_def_id()).all(DefId::is_local)) {
                                        (true, true) => "rename the item at its declaration and export it under that name",
                                        (true, false) => "use the dependency's own name at the boundary and update each consumer",
                                        (false, _) => "remove the alias and qualify conflicting names with their owning modules",
                                    });
                                });
                            }
                            _ => (),
                        }
                    }
                }
                _ => (),
            }
        }
    }
}
