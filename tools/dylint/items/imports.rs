use core::cell::LazyCell;
use core::iter;

use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::paths::{PathNS, lookup_path};
use itertools::{Either, Itertools as _};
use rustc_attr_ir::find_attr;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxHashSet};
use rustc_hir::def::{DefKind, Namespace, PerNS, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{FieldDef, HirId, Item, ItemKind, Node, OwnerNode, Pat, PatKind, Path, PrimTy, StmtKind, UseKind, UseTree};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::middle::region::{Scope, ScopeData};
use rustc_middle::middle::resolve::ModChild;
use rustc_middle::ty::TyCtxt;
use rustc_span::def_id::LOCAL_CRATE;
use rustc_span::{Ident, Span, Symbol, kw};

use crate::{expanded_externally, exported};

// --- [MODELS] --------------------------------------------------------------------------

struct Rename {
    node: HirId,
    span: Span,
    original: Ident,
    alias: Ident,
    imported: PerNS<Option<Res>>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Pass {
    renames: Vec<(Rename, HirId)>,
    bindings: FxHashMap<Symbol, Vec<HirId>>,
    references: FxHashMap<(Symbol, Res), Vec<HirId>>,
}

lint!(default Pass;
    NEEDLESS_IMPORT_RENAME: "`use .. as` renames of imports with a name that collides with no other item in scope",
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
    // --- [IMPORTS]

    fn check_crate(&mut self, cx: &LateContext<'tcx>) {
        fn scope(tcx: TyCtxt<'_>, bindings: impl IntoIterator<Item = (Symbol, Res)>) -> FxHashMap<Symbol, Vec<Res>> {
            bindings
                .into_iter()
                .flat_map(|(name, res)| iter::chain([name], res.opt_def_id().and_then(|declared| tcx.opt_item_name(declared))).dedup().map(move |name| (name, res)))
                .into_grouping_map_with_hasher(FxBuildHasher)
                .collect()
        }

        gen fn leaves<'hir>(root: UseTree<'hir>, root_node: HirId) -> (UseTree<'hir>, Option<Ident>, HirId, Option<Ident>) {
            let mut pending = vec![(root, root_node, None)];
            while let Some((tree, node, outer)) = pending.pop() {
                let named = tree.prefix.segments.iter().rev().map(|segment| segment.ident).find(|ident| ident.name != kw::SelfLower).or(outer);
                match tree.kind {
                    UseKind::Nested { items } => pending.extend(items.iter().rev().map(|&(nested, nested_node, _)| (nested, nested_node, named))),
                    UseKind::Single(alias) => yield (tree, Some(alias), node, named),
                    UseKind::Glob => yield (tree, None, node, named),
                }
            }
        }

        let tcx = cx.tcx;
        let binding = |child: &ModChild| (child.ident.name, child.res.map_id(|never| never));
        let uses = || {
            tcx.hir_free_items().map(move |id| tcx.hir_item(id)).filter_map(move |item| match item.kind {
                ItemKind::Use(root) if !expanded_externally(cx, item.span) => Some((item, root)),
                _ => None,
            })
        };
        let named = LazyCell::new(|| signature_items(cx));
        let reexports = uses()
            .filter(|(item, _)| tcx.visibility(item.owner_id).is_public() && exported(cx, tcx.parent_module_from_def_id(item.owner_id.def_id).to_local_def_id()))
            .flat_map(|(item, root)| leaves(root, item.hir_id()).map(move |(tree, alias, ..)| (item.hir_id(), tree.prefix, alias)))
            .filter_map(|(node, prefix, alias)| {
                let imported = prefix.res.present_items().find_map(|res| res.opt_def_id().filter(|imported| !imported.is_local()))?;
                let reach = match (alias, prefix.res.type_ns) {
                    (None, _) | (_, Some(Res::Def(DefKind::Mod, _))) => " whole",
                    (_, Some(Res::Def(kind @ (DefKind::Struct | DefKind::Enum | DefKind::Union | DefKind::ForeignTy | DefKind::Trait | DefKind::TraitAlias | DefKind::TyAlias), declared)))
                        if named.contains(&declared)
                            || kind == DefKind::TyAlias && tcx.type_of(declared).instantiate_identity().skip_normalization().ty_adt_def().is_some_and(|adt| named.contains(&adt.did())) =>
                        return None,
                    _ => ", which no exported signature takes or returns",
                };
                Some((node, prefix.span, tcx.def_path_str(imported), reach))
            });
        for (node, span, path, reach) in reexports {
            span_lint_hir_and_then(cx, REEXPORTED_DEPENDENCY, node, span, format!("`pub use` exports `{path}`{reach}"), |diag| {
                diag.help(format!("delete the re-export and import `{path}` in each consumer"));
            });
        }
        let prelude = LazyCell::new(|| {
            let standard = tcx
                .hir_root_module()
                .item_ids
                .iter()
                .map(|&id| tcx.hir_item(id))
                .filter_map(|item| match item.kind {
                    ItemKind::Use(tree) if find_attr!(tcx, item.hir_id(), PreludeImport) =>
                        Some(tree.prefix.segments.iter().map(|segment| segment.ident.name).filter(|&name| name != kw::PathRoot).collect::<Vec<_>>()),
                    _ => None,
                })
                .flat_map(|path| lookup_path(tcx, PathNS::Type, &path))
                .flat_map(|module| {
                    let macros = tcx.module_children(module.krate.as_def_id()).iter().filter(|child| child.res.ns() == Some(Namespace::MacroNS));
                    iter::chain(tcx.module_children(module), macros)
                });
            let dependencies = tcx.crates(()).iter().filter(|&&krate| tcx.extern_crate(krate).is_some_and(|source| source.dependency_of == LOCAL_CRATE));
            let bindings = standard
                .map(binding)
                .chain(dependencies.map(|&krate| (tcx.crate_name(krate), Res::Def(DefKind::Mod, krate.as_def_id()))))
                .chain(PrimTy::ALL.into_iter().map(|primitive| (primitive.name(), Res::PrimTy(primitive))));
            scope(tcx, bindings)
        });
        let free = |bindings: &FxHashMap<Symbol, Vec<Res>>, rename: &Rename| {
            bindings.get(&rename.original.name).into_iter().flatten().all(|res| res.ns().is_some_and(|namespace| rename.imported[namespace].is_none_or(|imported| imported == *res)))
        };
        let mut scopes = FxHashMap::default();
        let renames = uses()
            .filter(|(item, _)| !exported(cx, item.owner_id.def_id) && !find_attr!(tcx, item.hir_id(), CfgTrace(..)))
            .flat_map(|(item, root)| leaves(root, item.hir_id()))
            .filter_map(|(tree, alias, node, original)| {
                let (alias, original) = alias.zip(original).filter(|(alias, original)| ![original.name, kw::SelfLower, kw::Underscore].contains(&alias.name))?;
                Some(Rename { node, span: tree.prefix.span.to(alias.span), original, alias, imported: tree.prefix.res })
            })
            .filter(|rename| free(&prelude, rename))
            .filter_map(|rename| {
                let declared = tcx
                    .hir_parent_iter(rename.node)
                    .filter(|(_, found)| matches!(found, Node::Block(_) | Node::Crate(_) | Node::Item(Item { kind: ItemKind::Mod(..), .. })))
                    .take_while_inclusive(|(_, found)| matches!(found, Node::Block(_)))
                    .try_fold(None, |declared, (node, found)| {
                        let bindings = scopes.entry(node).or_insert_with(|| match found {
                            Node::Block(block) => scope(
                                tcx,
                                block
                                    .stmts
                                    .iter()
                                    .filter_map(|stmt| match stmt.kind {
                                        StmtKind::Item(id) => Some(tcx.hir_item(id)),
                                        _ => None,
                                    })
                                    .flat_map(|item| match item.kind {
                                        ItemKind::Use(root) => Either::Left(leaves(root, item.hir_id()).flat_map(move |(tree, alias, ..)| match alias {
                                            Some(ident) => Either::Left(tree.prefix.res.present_items().map(move |res| (ident.name, res))),
                                            None => Either::Right(tree.prefix.res.present_items().filter_map(|res| res.opt_def_id()).flat_map(move |target| tcx.module_children(target)).map(binding)),
                                        })),
                                        _ => Either::Right(item.kind.ident().map(|ident| (ident.name, Res::Def(tcx.def_kind(item.owner_id), item.owner_id.to_def_id()))).into_iter()),
                                    }),
                            ),
                            _ => scope(tcx, tcx.module_children_local(node.owner.def_id).iter().map(binding)),
                        });
                        free(bindings, &rename).then(|| declared.or(Some(node)))
                    })??;
                Some((rename, declared))
            });
        for (rename, declared) in renames {
            self.bindings.insert(rename.original.name, Vec::new());
            self.references.extend(rename.imported.present_items().map(|res| ((rename.alias.name, res), Vec::new())));
            self.renames.push((rename, declared));
        }
    }

    // --- [REFERENCES]

    fn check_pat(&mut self, _: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        if let PatKind::Binding(_, binding, ident, _) = pat.kind
            && let Some(bindings) = self.bindings.get_mut(&ident.name)
        {
            bindings.push(binding);
        }
    }

    fn check_path(&mut self, _: &LateContext<'tcx>, path: &Path<'tcx>, node: HirId) {
        if let Some(first) = path.segments.first()
            && let Some(references) = self.references.get_mut(&(first.ident.name, first.res))
        {
            references.push(node);
        }
    }

    // --- [DIAGNOSTICS]

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let tcx = cx.tcx;
        let shadowed = |name: Symbol, namespace: Namespace, node: HirId| {
            let position = Scope { local_id: node.local_id, data: ScopeData::Node };
            iter::once(node.owner).chain(tcx.hir_parent_owner_iter(node).map(|(owner, _)| owner)).dedup().take_while(|&owner| tcx.def_kind(owner) != DefKind::Mod).any(|owner| {
                let tree = tcx.region_scope_tree(owner.def_id);
                let enclosing = owner != node.owner || tree.opt_encl_scope(position).is_none();
                tcx.generics_of(owner).own_params.iter().any(|param| param.name == name && tcx.def_kind(param.def_id).ns() == Some(namespace))
                    || namespace == Namespace::ValueNS
                        && self
                            .bindings
                            .get(&name)
                            .into_iter()
                            .flatten()
                            .filter(|binding| binding.owner == owner)
                            .any(|binding| enclosing || tree.var_scope(binding.local_id).is_some_and(|scope| tree.is_subscope_of(position, scope)))
            })
        };
        let needless = self.renames.iter().filter(|(rename, declared)| {
            let module = tcx.parent_module_from_def_id(rename.node.owner.def_id);
            let within = |node: &HirId| tcx.parent_module_from_def_id(node.owner.def_id) == module && tcx.hir_parent_id_iter(*node).contains(declared);
            !rename.imported.present_items().filter_map(|res| Some((res, res.ns()?))).any(|(res, namespace)| {
                let references = self.references.get(&(rename.alias.name, res)).into_iter().flatten().filter(|reference| within(reference));
                iter::once(declared).chain(references).any(|&node| shadowed(rename.original.name, namespace, node))
                    || namespace == Namespace::ValueNS && !matches!(res, Res::Def(DefKind::Fn | DefKind::AssocFn, _)) && self.bindings.get(&rename.original.name).into_iter().flatten().any(within)
            })
        });
        for &(Rename { node, span, original, alias, .. }, _) in needless {
            span_lint_hir_and_then(cx, NEEDLESS_IMPORT_RENAME, node, span, format!("`{original}` renamed to `{alias}` with no other `{original}` in scope"), |diag| {
                diag.help(format!("remove `as {alias}` and name `{original}` at each use"));
            });
        }
    }
}
