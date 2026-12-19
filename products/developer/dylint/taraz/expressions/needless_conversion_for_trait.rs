use core::iter;
use core::ops::ControlFlow;

use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet_with_applicability;
use clippy_utils::ty::is_copy;
use clippy_utils::{get_parent_expr, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{BorrowKind, Expr, ExprKind, Mutability};
use rustc_infer::infer::TyCtxtInferExt as _;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::adjustment::{Adjust, AutoBorrow};
use rustc_middle::ty::{self, CallerBoundsIterator as _, Clause, ClauseKind, EarlyBinder, FnSig, GenericArg, GenericArgs, ParamTy, ProjectionClause, Ty, Unnormalized};
use rustc_trait_selection::traits::query::evaluate_obligation::InferCtxtExt as _;
use rustc_trait_selection::traits::{Obligation, ObligationCause};

use crate::definitions::{item_path, path, paths};
use crate::origins::expanded_externally;
use crate::report::{emit, suggest};

// --- [MODELS] --------------------------------------------------------------------------

struct Slot<'tcx> {
    signature: FnSig<'tcx>,
    arguments: GenericArgs<'tcx>,
    position: usize,
    parameter: ParamTy,
    projections: Vec<ProjectionClause<'tcx>>,
    clauses: Vec<Clause<'tcx>>,
}

struct Stripped<'tcx> {
    inner: &'tcx Expr<'tcx>,
    borrows: Vec<Mutability>,
    prefix: String,
    conversion: Option<DefId>,
}

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    conversions: FxHashSet<DefId> = paths(tcx, PathNS::Value, &[
        "core::borrow::Borrow::borrow",
        "core::borrow::BorrowMut::borrow_mut",
        "core::convert::AsMut::as_mut",
        "core::convert::AsRef::as_ref",
        "core::ops::Deref::deref",
        "core::ops::DerefMut::deref_mut",
        "slice::as_mut_slice",
        "slice::as_slice",
        "slice::into_vec",
        "slice::iter",
        "slice::iter_mut",
        "str::as_bytes",
        "str::as_str",
        "str::into_boxed_bytes",
        "str::into_string",
        "alloc::string::String::as_bytes",
        "alloc::string::String::as_mut_str",
        "alloc::string::String::as_str",
        "alloc::string::String::into_boxed_str",
        "alloc::string::String::into_bytes",
        "alloc::vec::Vec::as_mut_slice",
        "alloc::vec::Vec::as_slice",
        "alloc::vec::Vec::into_boxed_slice",
        "std::ffi::OsStr::as_encoded_bytes",
        "std::ffi::OsStr::as_os_str",
        "std::ffi::OsStr::into_os_string",
        "std::ffi::OsStr::new",
        "std::ffi::OsString::as_os_str",
        "std::ffi::OsString::into_boxed_os_str",
        "std::ffi::OsString::into_encoded_bytes",
        "std::path::Path::as_mut_os_str",
        "std::path::Path::as_os_str",
        "std::path::Path::into_path_buf",
        "std::path::Path::iter",
        "std::path::Path::new",
        "std::path::PathBuf::as_mut_os_string",
        "std::path::PathBuf::as_path",
        "std::path::PathBuf::into_boxed_path",
        "std::path::PathBuf::into_os_string",
        "tempfile::NamedTempFile::path",
        "tempfile::TempDir::path",
    ]),
    boxed: Option<DefId> = path(tcx, PathNS::Value, "core::intrinsics::write_box_via_move"),
}; NEEDLESS_CONVERSION_FOR_TRAIT: "conversions passed to a generic parameter whose bounds their input already satisfies");

// --- [OPERATIONS] ----------------------------------------------------------------------

fn called<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(DefId, GenericArgs<'tcx>, Vec<&'tcx Expr<'tcx>>)> {
    let typeck = cx.typeck_results();
    match expr.kind {
        ExprKind::Call(callee, arguments) if let ty::FnDef(called, _) = *typeck.expr_ty(callee).kind() => Some((called, typeck.node_args(callee.hir_id), arguments.iter().collect())),
        ExprKind::MethodCall(_, receiver, arguments, _) => Some((typeck.type_dependent_def_id(expr.hir_id)?, typeck.node_args(expr.hir_id), iter::once(receiver).chain(arguments).collect())),
        _ => None,
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn substituted<'tcx>(
            cx: &LateContext<'tcx>,
            slot: &Slot<'tcx>,
            replaced: FxHashSet<u32>,
            arguments: Vec<GenericArg<'tcx>>,
            (parameter, replacement): (ParamTy, Ty<'tcx>),
        ) -> Option<Vec<GenericArg<'tcx>>> {
            let tcx = cx.tcx;
            let held = parameter.to_ty(tcx);
            slot.signature.inputs_and_output.iter().enumerate().all(|(index, input)| (replaced.is_empty() && index == slot.position) || !input.contains(held)).then_some(())?;
            let arguments = arguments.into_iter().enumerate().map(|(index, argument)| if index == parameter.index as usize { GenericArg::from(replacement) } else { argument }).collect::<Vec<_>>();
            let pending = if replaced.contains(&parameter.index) { &[][..] } else { &*slot.projections };
            let replaced = replaced.into_iter().chain([parameter.index]).collect::<FxHashSet<_>>();
            pending
                .iter()
                .filter_map(|projection| match projection.term.as_type()?.kind() {
                    &ty::Param(projected) if projection.projection_term.self_ty() == held => tcx
                        .try_normalize_erasing_regions(cx.typing_env(), Unnormalized::new(projection.projection_term.with_replaced_self_ty(tcx, replacement).expect_ty().to_ty(tcx, ty::IsRigid::No)))
                        .ok()
                        .map(|normalized| (projected, normalized)),
                    _ => None,
                })
                .try_fold((replaced, arguments), |(replaced, arguments), (projected, normalized)| {
                    if arguments[projected.index as usize] == GenericArg::from(normalized) {
                        Some((replaced, arguments))
                    } else {
                        substituted(cx, slot, replaced.clone(), arguments, (projected, normalized)).map(|arguments| (replaced, arguments))
                    }
                })
                .map(|(_, arguments)| arguments)
        }

        fn stripped<'tcx>(pass: &Pass, cx: &LateContext<'tcx>, slot: &Slot<'tcx>, held: Stripped<'tcx>) -> Stripped<'tcx> {
            let tcx = cx.tcx;
            let typeck = cx.typeck_results();
            let next: Option<Stripped<'tcx>> = try {
                let (conversion, _, arguments) = called(cx, held.inner)?;
                let argument = match arguments[..] {
                    [argument] if pass.conversions.contains(&conversion) || conversion.is_diag_item(cx, sym::box_assume_init_into_vec_unsafe) => Some(argument),
                    _ => None,
                }?;
                let inner = match argument.kind {
                    ExprKind::Call(callee, [_, array @ Expr { kind: ExprKind::Array(_), .. }])
                        if let ty::FnDef(called, _) = *typeck.expr_ty(callee).kind()
                            && pass.boxed == Some(called) =>
                        array,
                    _ => argument,
                };
                let borrows = typeck
                    .expr_adjustments(inner)
                    .iter()
                    .map_while(|adjustment| match adjustment.kind {
                        Adjust::Borrow(AutoBorrow::Ref(mutability)) => Some(mutability.into()),
                        _ => None,
                    })
                    .chain(held.borrows.iter().copied())
                    .collect::<Vec<Mutability>>();
                let wrapped = borrows.iter().try_fold((typeck.expr_ty(inner), String::new()), |(wrapped, prefix), &mutability| {
                    if is_copy(cx, wrapped) {
                        ControlFlow::Break((wrapped, prefix))
                    } else {
                        ControlFlow::Continue((Ty::new_ref(tcx, tcx.lifetimes.re_erased, wrapped, mutability), format!("&{}{prefix}", mutability.prefix_str())))
                    }
                });
                let (ControlFlow::Break((replacement, prefix)) | ControlFlow::Continue((replacement, prefix))) = wrapped;
                let substitution = substituted(cx, slot, FxHashSet::default(), slot.arguments.as_slice().to_vec(), (slot.parameter, replacement))?;
                slot.clauses
                    .iter()
                    .all(|&clause| {
                        tcx.infer_ctxt().build(cx.typing_mode()).predicate_must_hold_modulo_regions(&Obligation::new(
                            tcx,
                            ObligationCause::dummy(),
                            cx.param_env,
                            EarlyBinder::bind(tcx, clause).instantiate(tcx, &*substitution).skip_normalization(),
                        ))
                    })
                    .then_some(())?;
                Stripped { inner, borrows, prefix, conversion: held.conversion.or(Some(conversion)) }
            };
            next.map_or(held, |next| stripped(pass, cx, slot, next))
        }

        let tcx = cx.tcx;
        let chain = iter::successors(Some(expr), |held| get_parent_expr(cx, held).filter(|parent| matches!(parent.kind, ExprKind::AddrOf(BorrowKind::Ref, ..)))).collect::<Vec<_>>();
        let written = chain.last().copied().unwrap_or(expr);
        let borrows = chain
            .iter()
            .skip(1)
            .filter_map(|parent| match parent.kind {
                ExprKind::AddrOf(_, mutability, _) => Some(mutability),
                _ => None,
            })
            .collect();
        if let Some(call) = get_parent_expr(cx, written)
            && !expanded_externally(cx, call.span)
            && let Some((callee, arguments, passed)) = called(cx, call)
            && let Some(position) = passed.iter().position(|argument| argument.hir_id == written.hir_id)
            && let signature = tcx.fn_sig(callee).instantiate_identity().skip_normalization().skip_binder()
            && let Some(&ty::Param(parameter)) = signature.inputs().get(position).copied().map(Ty::kind)
            && let clauses = tcx
                .param_env(callee)
                .caller_bounds()
                .all_clauses(tcx)
                .iter()
                .filter(|clause| tcx.hir_is_inside_const_context(call.hir_id) || !matches!(clause.kind().skip_binder(), ClauseKind::HostEffect(_)))
                .collect::<Vec<_>>()
            && !clauses
                .iter()
                .filter_map(|clause| match clause.kind().skip_binder() {
                    ClauseKind::Trait(bound) if bound.trait_ref.self_ty() == parameter.to_ty(tcx) => Some(bound.trait_ref.def_id),
                    _ => None,
                })
                .all(|bound| [tcx.lang_items().destruct_trait(), tcx.lang_items().sized_trait(), tcx.lang_items().meta_sized_trait()].contains(&Some(bound)) || bound.is_diag_item(cx, sym::Any))
            && let slot = (Slot {
                signature,
                arguments,
                position,
                parameter,
                projections: clauses
                    .iter()
                    .filter_map(|clause| match clause.kind().skip_binder() {
                        ClauseKind::Projection(projection) => Some(projection),
                        _ => None,
                    })
                    .collect(),
                clauses,
            })
            && let Stripped { inner, prefix, conversion: Some(conversion), .. } = stripped(self, cx, &slot, Stripped { inner: expr, borrows, prefix: String::new(), conversion: None })
        {
            let mut applicability = Applicability::MachineApplicable;
            let (span, replacement) = match expr.kind {
                ExprKind::MethodCall(..) if written.hir_id == expr.hir_id && prefix.is_empty() => (written.span.with_lo(inner.span.hi()), String::new()),
                _ => (written.span, format!("{prefix}{}", snippet_with_applicability(cx, inner.span, "..", &mut applicability))),
            };
            emit(
                cx,
                NEEDLESS_CONVERSION_FOR_TRAIT,
                written.hir_id,
                span,
                format!("`{}` passes `{}` a value whose input already satisfies its bounds", item_path(cx, conversion), item_path(cx, callee)),
                |diag| {
                    suggest(cx, written.hir_id, diag, span, "pass the input itself", replacement, applicability);
                },
            );
        }
    }
}
