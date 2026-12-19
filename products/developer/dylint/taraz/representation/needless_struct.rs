use core::cell::LazyCell;
use core::iter;

use clippy_utils::res::MaybeDef as _;
use clippy_utils::sym;
use rustc_data_structures::fx::FxIndexMap;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::LocalDefId;
use rustc_hir::{AmbigArg, Expr, ExprKind, Item, ItemKind, Pat, PatKind, QPath, StructTailExpr, TyKind, VariantData};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::Ty;
use rustc_middle::ty::print::with_forced_trimmed_paths;

use crate::origins::{expanded_externally, exported, generated};
use crate::report::emit;

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|_, _| Pass {
    structs: FxIndexMap<LocalDefId, bool>,
}; NEEDLESS_STRUCT: "crate-private one-field records that every use builds or destructures whole");

impl Pass {
    fn disqualify(&mut self, held: Ty<'_>, generated: impl FnOnce() -> bool) {
        held.peel_refs()
            .ty_adt_def()
            .filter(|adt| adt.is_struct() && !adt.has_ctor() && adt.non_enum_variant().fields.len() == 1)
            .and_then(|adt| adt.did().as_local())
            .filter(|structure| self.structs.get(structure) != Some(&false))
            .filter(|_| !generated())
            .into_iter()
            .for_each(|structure| _ = self.structs.insert(structure, false));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        let candidate = || {
            let adt = cx.tcx.adt_def(item.owner_id);
            let representation = adt.repr();
            representation.rust() && !representation.packed() && representation.align.is_none() && !adt.non_enum_variant().is_field_list_non_exhaustive()
        };
        match item.kind {
            ItemKind::Struct(_, _, VariantData::Struct { fields: [_], .. }) if !expanded_externally(cx, item.span) && !exported(cx, item.owner_id.def_id) && candidate() => {
                self.structs.entry(item.owner_id.def_id).or_insert(true);
            }
            ItemKind::Impl(implementation)
                if !(cx.tcx.is_builtin_derived(item.owner_id.to_def_id()) && implementation.of_trait.is_some_and(|declared| declared.trait_ref.trait_def_id().is_diag_item(cx, sym::Debug))) =>
            {
                self.disqualify(cx.tcx.type_of(item.owner_id).instantiate_identity().skip_normalization(), || false);
            }
            _ => {}
        }
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let (receiver, arguments) = match expr.kind {
            ExprKind::MethodCall(_, receiver, arguments, _) => (Some(receiver), arguments),
            ExprKind::Call(_, arguments) => (None, arguments),
            ExprKind::Field(receiver, _) => (Some(receiver), &[][..]),
            ExprKind::Struct(_, _, StructTailExpr::Base(_) | StructTailExpr::DefaultFields(_) | StructTailExpr::NoneWithError(_)) => (Some(expr), &[][..]),
            _ => (None, &[][..]),
        };
        let generated = LazyCell::new(|| generated(cx, expr.hir_id));
        iter::chain(receiver, arguments).flat_map(|used| [typeck.expr_ty(used), typeck.expr_ty_adjusted(used)]).for_each(|held| self.disqualify(held, || *generated));
    }

    fn check_ty(&mut self, cx: &LateContext<'tcx>, declared: &'tcx rustc_hir::Ty<'tcx, AmbigArg>) {
        if let TyKind::Path(QPath::Resolved(_, path)) = declared.kind
            && let Res::Def(DefKind::Struct, item) = path.res
            && item.is_local()
        {
            self.disqualify(cx.tcx.type_of(item).instantiate_identity().skip_normalization(), || generated(cx, declared.hir_id));
        }
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        if let PatKind::Struct(_, _, Some(_)) = pat.kind {
            self.disqualify(cx.typeck_results().pat_ty(pat), || false);
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        self.structs.iter().filter(|&(_, &needless)| needless).for_each(|(&structure, _)| {
            let name = cx.tcx.item_name(structure);
            let held = with_forced_trimmed_paths!(cx.tcx.type_of(cx.tcx.adt_def(structure).non_enum_variant().single_field().did).instantiate_identity().skip_normalization().to_string());
            emit(
                cx,
                NEEDLESS_STRUCT,
                cx.tcx.local_def_id_to_hir_id(structure),
                cx.tcx.def_span(structure),
                format!("`{name}` has no impl beyond `Debug`, and every use builds or destructures it whole"),
                |diag| {
                    diag.help(format!("replace `{name}` with its field type `{held}`"));
                },
            );
        });
    }
}
