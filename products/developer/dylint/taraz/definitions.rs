use clippy_utils::paths::{PathNS, lookup_path_str};
use clippy_utils::res::MaybeDef as _;
use rustc_ast::tokenstream::TokenStream;
use rustc_attr_ir::{AttrArgs, Attribute, HasAttrs as _};
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::DefId;
use rustc_lint::LateContext;
use rustc_middle::ty::{Ty, TyCtxt};
use rustc_span::{Span, Symbol};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn item_path(cx: &LateContext<'_>, item: DefId) -> String {
    let tcx = cx.tcx;
    let implementation = tcx.impl_of_assoc(item);
    match implementation.map(|implementation| (tcx.type_of(implementation).instantiate_identity().skip_normalization(), tcx.impl_opt_trait_id(implementation))) {
        Some((owner, None)) => format!("{}::{}", owner.opt_def_id().map_or_else(|| format!("<{owner}>"), |owner| tcx.def_path_str(owner)), tcx.item_name(item)),
        Some((owner, Some(declared))) if let Some(owner) = owner.opt_def_id() => {
            let path = tcx.def_path_str(declared);
            let owner = if declared.krate == item.krate && owner.krate != item.krate { path } else { format!("<{} as {path}>", tcx.def_path_str(owner)) };
            format!("{owner}::{}", tcx.item_name(item))
        }
        _ => tcx.def_path_str(item),
    }
}

pub(crate) fn path(tcx: TyCtxt<'_>, namespace: PathNS, named: &str) -> Option<DefId> { lookup_path_str(tcx, namespace, named).into_iter().next() }

pub(crate) fn paths(tcx: TyCtxt<'_>, namespace: PathNS, listed: &[&str]) -> FxHashSet<DefId> { listed.iter().flat_map(|listed| lookup_path_str(tcx, namespace, listed)).collect() }

pub(crate) fn resolve<T>(tcx: TyCtxt<'_>, namespace: PathNS, table: &[(&str, T)]) -> FxHashMap<DefId, T>
where T: Copy {
    table.iter().flat_map(|&(path, value)| lookup_path_str(tcx, namespace, path).into_iter().map(move |resolved| (resolved, value))).collect()
}

pub(crate) fn associated_trait(tcx: TyCtxt<'_>, item: DefId) -> Option<DefId> { tcx.trait_of_assoc(tcx.opt_associated_item(item)?.trait_item_or_self().ok()?) }

pub(crate) fn inherent_methods<T>(tcx: TyCtxt<'_>, owners: impl IntoIterator<Item = (DefId, T)>) -> impl Iterator<Item = (DefId, T)>
where T: Copy {
    owners.into_iter().flat_map(move |(owner, value)| {
        tcx.inherent_impls(owner)
            .iter()
            .flat_map(move |&implementation| tcx.associated_items(implementation).in_definition_order())
            .filter(|item| item.is_method())
            .map(move |item| (item.def_id, value))
    })
}

pub(crate) fn impl_owner(tcx: TyCtxt<'_>, item: DefId) -> Option<Ty<'_>> { tcx.impl_of_assoc(item).map(|implementation| tcx.type_of(implementation).instantiate_identity().skip_normalization()) }

pub(crate) fn helper_arguments(tcx: TyCtxt<'_>, item: DefId, name: Symbol) -> impl Iterator<Item = (Span, &TokenStream)> {
    item.get_attrs(&tcx).iter().filter_map(move |attribute| match attribute {
        Attribute::DeriveHelper(helper)
            if *helper.path.segments == [name]
                && let AttrArgs::Delimited(arguments) = &helper.args =>
            Some((helper.span, &arguments.tokens)),
        Attribute::DeriveHelper(_) | Attribute::Tool { .. } | Attribute::Parsed(_) => None,
    })
}
