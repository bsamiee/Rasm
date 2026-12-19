use core::iter;
use core::ops::ControlFlow;

use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::{snippet_opt, snippet_with_applicability};
use clippy_utils::sugg::Sugg;
use clippy_utils::ty::is_copy;
use clippy_utils::{fn_def_id_with_node_args, get_parent_expr, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_data_structures::smallvec::SmallVec;
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{BorrowKind, Expr, ExprKind, GenericArg, Mutability, QPath};
use rustc_infer::infer::TyCtxtInferExt as _;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::adjustment::{Adjust, AutoBorrow};
use rustc_middle::ty::{self, CallerBoundsIterator as _, ClauseKind, EarlyBinder, Ty};
use rustc_trait_selection::traits::{Obligation, ObligationCause, ObligationCtxt};

use crate::definitions::{item_path, path, paths};
use crate::origins::expanded_externally;
use crate::report::{emit, suggest};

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

impl Pass {
    fn conversion<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(DefId, &'tcx Expr<'tcx>)> {
        let argument = match expr.kind {
            ExprKind::Call(_, [argument]) | ExprKind::MethodCall(_, argument, [], _) => Some(argument),
            _ => None,
        }?;
        let conversion = fn_def_id_with_node_args(cx, expr).map(|(item, _)| item).or_else(|| match expr.kind {
            ExprKind::Call(callee @ Expr { kind: ExprKind::Path(_), .. }, _) if let ty::FnDef(called, _) = *cx.typeck_results().expr_ty(callee).kind() => Some(called),
            _ => None,
        })?;
        (self.conversions.contains(&conversion) || conversion.is_diag_item(cx, sym::box_assume_init_into_vec_unsafe)).then(|| {
            let operand = match argument.kind {
                ExprKind::Call(callee, [_, array @ Expr { kind: ExprKind::Array(_), .. }])
                    if let ty::FnDef(called, _) = *cx.typeck_results().expr_ty(callee).kind()
                        && self.boxed == Some(called) =>
                    array,
                _ => argument,
            };
            (conversion, operand)
        })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let tcx = cx.tcx;
        let finding: Option<_> = try {
            let (conversion, first_operand) = self.conversion(cx, expr)?;
            let borrowing = iter::successors(get_parent_expr(cx, expr), |parent| get_parent_expr(cx, parent))
                .map_while(|parent| match parent.kind {
                    ExprKind::AddrOf(BorrowKind::Ref, mutability, _) => Some((parent, mutability)),
                    _ => None,
                })
                .collect::<SmallVec<[_; 4]>>();
            let written = borrowing.last().map_or(expr, |&(parent, _)| parent);
            let call = get_parent_expr(cx, written).filter(|call| !expanded_externally(cx, call.span))?;
            let is_written = |argument: &Expr<'_>| argument.hir_id == written.hir_id;
            let (segment, position) = match call.kind {
                ExprKind::Call(Expr { kind: ExprKind::Path(QPath::Resolved(_, path)), .. }, args) => path.segments.last().zip(args.iter().position(is_written)),
                ExprKind::Call(Expr { kind: ExprKind::Path(QPath::TypeRelative(_, segment)), .. }, args) => Some(*segment).zip(args.iter().position(is_written)),
                ExprKind::MethodCall(segment, _, args, _) => Some(segment).zip(args.iter().position(is_written).map(|index| index + 1)),
                _ => None,
            }?;
            let (callee, arguments) = fn_def_id_with_node_args(cx, call)?;
            let signature = tcx.fn_sig(callee).instantiate_identity().skip_normalization().skip_binder();
            let parameter = match signature.inputs().get(position).copied().map(Ty::kind) {
                Some(&ty::Param(parameter)) => Some(parameter),
                _ => None,
            }?;
            let generics = tcx.generics_of(callee);
            let first_type = generics.parent_count + generics.own_params.iter().take_while(|generic| matches!(generic.kind, ty::GenericParamDefKind::Lifetime)).count();
            let index = parameter.index as usize;
            let fixed = |slot: usize| {
                slot < first_type
                    || segment
                        .args()
                        .args
                        .iter()
                        .filter(|argument| !matches!(argument, GenericArg::Lifetime(_)))
                        .nth(slot - first_type)
                        .is_some_and(|argument| !matches!(argument, GenericArg::Infer(_)))
            };
            let used = |ty: Ty<'tcx>| signature.inputs_and_output.iter().enumerate().any(|(slot, input)| slot != position && input.contains(ty));
            (!fixed(index) && !used(parameter.to_ty(tcx))).then_some(())?;
            let env = tcx.param_env(callee);
            let lang = tcx.lang_items();
            let trivial_bounds = [lang.destruct_trait(), lang.sized_trait(), lang.meta_sized_trait()];
            env.caller_bounds()
                .trait_clauses(tcx)
                .with_self_ty(parameter.to_ty(tcx))
                .iter()
                .any(|bound| {
                    let bound = bound.def_id();
                    !trivial_bounds.contains(&Some(bound)) && !bound.is_diag_item(cx, sym::Any)
                })
                .then_some(())?;
            let is_const = tcx.hir_is_inside_const_context(call.hir_id);
            let clauses = env.caller_bounds().all_clauses(tcx).iter().filter(|clause| is_const || !matches!(clause.kind().skip_binder(), ClauseKind::HostEffect(_))).collect::<Vec<_>>();
            let inferred = clauses
                .iter()
                .filter_map(|clause| clause.as_projection_clause()?.skip_binder().term.as_type())
                .filter_map(|projected| match projected.kind() {
                    ty::Param(projected) if !fixed(projected.index as usize) && !used(projected.to_ty(tcx)) => Some(projected.index as usize),
                    _ => None,
                })
                .collect::<FxHashSet<_>>();
            let typeck = cx.typeck_results();
            let accepted = |inner: &'tcx Expr<'tcx>, previous: &[Mutability]| {
                let borrows = typeck
                    .expr_adjustments(inner)
                    .iter()
                    .map_while(|adjustment| match adjustment.kind {
                        Adjust::Borrow(AutoBorrow::Ref(mutability)) => Some(mutability.into()),
                        _ => None,
                    })
                    .chain(previous.iter().copied())
                    .collect::<SmallVec<[_; 4]>>();
                let applied = borrows.iter().try_fold((typeck.expr_ty(inner), 0), |(wrapped, count), &mutability| match wrapped {
                    copy if is_copy(cx, copy) => ControlFlow::Break((wrapped, count)),
                    _ => ControlFlow::Continue((Ty::new_ref(tcx, tcx.lifetimes.re_erased, wrapped, mutability), count + 1)),
                });
                let (ControlFlow::Break((replacement, count)) | ControlFlow::Continue((replacement, count))) = applied;
                let infcx = tcx.infer_ctxt().build(cx.typing_mode());
                let obligations = ObligationCtxt::new(&infcx);
                let substituted = tcx.mk_args_from_iter(arguments.iter().enumerate().map(|(other, original)| match other {
                    other if other == index => replacement.into(),
                    other if inferred.contains(&other) => infcx.next_ty_var(written.span).into(),
                    _ => original,
                }));
                obligations.register_obligations(
                    clauses.iter().map(|&clause| Obligation::new(tcx, ObligationCause::dummy(), cx.param_env, EarlyBinder::bind(tcx, clause).instantiate(tcx, substituted).skip_normalization())),
                );
                obligations.evaluate_obligations_error_on_ambiguity().no_errors().then_some((inner, borrows, count))
            };
            let written_borrows = borrowing.into_iter().map(|(_, mutability)| mutability).collect::<SmallVec<[_; 4]>>();
            let (inner, references, applied) =
                iter::successors(accepted(first_operand, &written_borrows), |(inner, references, _)| self.conversion(cx, inner).and_then(|(_, next)| accepted(next, references))).last()?;
            (conversion, callee, written, inner, references, applied)
        };
        finding.into_iter().for_each(|(conversion, callee, written, inner, references, applied)| {
            let mut applicability = Applicability::MachineApplicable;
            let suffix = written.span.with_lo(inner.span.hi());
            let borrow = |operand: Sugg<'_>, &mutability| match mutability {
                Mutability::Not => operand.addr(),
                Mutability::Mut => operand.mut_addr(),
            };
            let (span, replacement) = match expr.kind {
                ExprKind::MethodCall(..)
                    if written.hir_id == expr.hir_id && applied == 0 && inner.span.ctxt() == written.span.ctxt() && snippet_opt(cx, suffix).is_some_and(|text| text.trim_start().starts_with('.')) =>
                    (suffix, String::new()),
                _ if applied == 0 => (written.span, snippet_with_applicability(cx, inner.span, "..", &mut applicability).into_owned()),
                _ => (written.span, references[..applied].iter().fold(Sugg::hir_with_applicability(cx, inner, "..", &mut applicability), borrow).to_string()),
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
        });
    }
}
