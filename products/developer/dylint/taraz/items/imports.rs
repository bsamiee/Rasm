use core::cell::LazyCell;

use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{FieldDef, HirId, ItemKind, OwnerNode, Path, UseKind, UseTree};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{AdtDef, TyCtxt};
use rustc_span::def_id::LOCAL_CRATE;
use rustc_span::{Ident, kw};

use crate::{emit, expanded_externally, exported};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(
    NEEDLESS_IMPORT_RENAME: "named aliases in imports, re-exports, and explicit crate imports",
    REEXPORTED_DEPENDENCY: "exported `use` items naming a dependency's module, glob, value, or macro, or a dependency type or trait no exported signature names"
);

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_crate(&mut self, cx: &LateContext<'tcx>) {
        fn leaves(tree: UseTree<'_>, at: HirId, parent: Option<Ident>) -> Vec<(UseTree<'_>, HirId, Option<Ident>)> {
            let original = tree.prefix.segments.iter().rev().map(|segment| segment.ident).find(|ident| ident.name != kw::SelfLower).or(parent);
            match tree.kind {
                UseKind::Nested { items } => items.iter().flat_map(|&(nested, node, _)| leaves(nested, node, original)).collect(),
                UseKind::Single(_) | UseKind::Glob => vec![(tree, at, original)],
            }
        }

        let tcx = cx.tcx;
        let signatures = LazyCell::new(|| {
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
                    let aliases = path
                        .segments
                        .iter()
                        .map(|segment| segment.res)
                        .chain([path.res])
                        .filter_map(|res| match res {
                            Res::Def(kind, named) if self.named.insert(named) && kind == DefKind::TyAlias => named.as_local(),
                            _ => None,
                        })
                        .collect::<Vec<_>>();
                    aliases.into_iter().for_each(|alias| self.visit_item(self.tcx.hir_expect_item(alias)));
                    intravisit::walk_path(self, path);
                }
            }
            let mut signatures = Signatures { tcx, named: FxHashSet::default() };
            let reached = |item: LocalDefId| cx.effective_visibilities.is_exported(item);
            let signed = tcx.hir_crate_items(()).owners().filter(|&owner| match tcx.def_kind(owner) {
                DefKind::Impl { of_trait: true } =>
                    tcx.type_of(owner).instantiate_identity().skip_normalization().peel_refs().ty_adt_def().map(AdtDef::did).and_then(DefId::as_local).is_some_and(reached),
                DefKind::Impl { of_trait: false } | DefKind::Use => false,
                _ => reached(owner.def_id),
            });
            signed.for_each(|owner| match tcx.hir_owner_node(owner) {
                OwnerNode::Item(node) => signatures.visit_item(node),
                OwnerNode::ImplItem(node) => signatures.visit_impl_item(node),
                OwnerNode::TraitItem(node) => signatures.visit_trait_item(node),
                _ => (),
            });
            signatures.named
        });
        let authored = tcx.hir_free_items().map(|id| tcx.hir_item(id)).filter(|item| !expanded_externally(cx, item.span)).collect::<Vec<_>>();
        authored
            .iter()
            .filter_map(|&item| match item.kind {
                ItemKind::ExternCrate(Some(original), alias) if alias.name != kw::Underscore && (original != kw::SelfLower || alias.name != tcx.crate_name(LOCAL_CRATE)) =>
                    Some((item, original, alias)),
                _ => None,
            })
            .for_each(|(item, original, alias)| {
                emit(cx, NEEDLESS_IMPORT_RENAME, item.hir_id(), alias.span, format!("`{original}` is imported as `{alias}`"), |diag| {
                    diag.help("name the crate directly at each use and remove its alias");
                });
            });
        authored
            .into_iter()
            .filter_map(|item| match item.kind {
                ItemKind::Use(root) => Some((item, root)),
                _ => None,
            })
            .flat_map(|(item, root)| {
                let public = tcx.visibility(item.owner_id).is_public() && exported(cx, tcx.parent_module_from_def_id(item.owner_id.def_id).to_local_def_id());
                leaves(root, item.hir_id(), None).into_iter().map(move |(tree, node, original)| (public, tree, node, original))
            })
            .map(|(public, tree, node, original)| {
                let dependency = tree.prefix.res.present_items().filter_map(|res| res.opt_def_id()).find(|imported| public && !imported.is_local());
                let exposed = match (dependency, tree.kind, tree.prefix.res.type_ns) {
                    (None, ..) => None,
                    (Some(imported), UseKind::Glob, _) | (Some(imported), _, Some(Res::Def(DefKind::Mod, _))) => Some((imported, " whole")),
                    (
                        Some(_),
                        _,
                        Some(Res::Def(kind @ (DefKind::Struct | DefKind::Enum | DefKind::Union | DefKind::ForeignTy | DefKind::Trait | DefKind::TraitAlias | DefKind::TyAlias), declared)),
                    ) if signatures.contains(&declared)
                        || kind == DefKind::TyAlias && tcx.type_of(declared).instantiate_identity().skip_normalization().ty_adt_def().is_some_and(|adt| signatures.contains(&adt.did())) =>
                        None,
                    (Some(imported), ..) => Some((imported, ", which no exported signature takes or returns")),
                };
                (public, tree, node, original, exposed)
            })
            .for_each(|(public, tree, node, original, exposed)| match (exposed, tree.kind, original) {
                (Some((imported, reach)), ..) => {
                    let path = tcx.def_path_str(imported);
                    emit(cx, REEXPORTED_DEPENDENCY, node, tree.prefix.span, format!("`pub use` exports `{path}`{reach}"), |diag| {
                        diag.help(format!("delete the re-export and import `{path}` in each consumer"));
                    });
                }
                (None, UseKind::Single(alias), Some(original)) if ![kw::SelfLower, kw::Underscore].contains(&alias.name) && original.span != alias.span => {
                    let help = match (public, tree.prefix.res.present_items().filter_map(|res| res.opt_def_id()).all(DefId::is_local)) {
                        (true, true) => "rename the item at its declaration and export it under that name",
                        (true, false) => "use the dependency's own name at the boundary and update each consumer",
                        (false, _) => "remove the alias and qualify conflicting names with their owning modules",
                    };
                    emit(cx, NEEDLESS_IMPORT_RENAME, node, alias.span, format!("`{original}` is imported as `{alias}`"), |diag| {
                        diag.help(help);
                    });
                }
                _ => (),
            });
    }
}
