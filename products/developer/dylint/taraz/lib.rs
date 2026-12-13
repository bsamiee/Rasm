#![feature(const_default, const_trait_impl, default_field_values, deref_patterns, iter_next_chunk, rustc_private, try_blocks)]

extern crate rustc_abi;
extern crate rustc_ast;
extern crate rustc_attr_ir;
extern crate rustc_attr_parsing;
extern crate rustc_crate_store;
extern crate rustc_data_structures;
extern crate rustc_errors;
extern crate rustc_expand;
extern crate rustc_feature;
extern crate rustc_hir;
extern crate rustc_hir_typeck;
extern crate rustc_infer;
extern crate rustc_lexer;
extern crate rustc_lint;
extern crate rustc_middle;
extern crate rustc_parse;
extern crate rustc_parse_format;
extern crate rustc_session;
extern crate rustc_span;
extern crate rustc_trait_selection;
extern crate rustc_type_ir;

use core::fmt::{self, Display, Formatter};
use core::ops::ControlFlow;
use core::{iter, mem};
use std::env::{self, VarError};
use std::sync::Arc;

use cargo_metadata::semver::Comparator;
use clippy_utils::consts::ConstEvalCtxt;
use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::macros::{FormatArgsStorage, macro_backtrace};
use clippy_utils::paths::{PathNS, lookup_path_str};
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::ty::{implements_trait, is_copy};
use clippy_utils::{fn_def_id, get_expr_use_site, get_parent_expr, is_entrypoint_fn, is_from_proc_macro, is_in_cfg_test, is_in_test_function, peel_hir_expr_refs, sym};
use itertools::{Either, Itertools as _};
use rustc_abi::FieldIdx;
use rustc_ast::{Crate, FormatArgs};
use rustc_attr_ir::lang_items::LangItem;
use rustc_attr_ir::{RustcVersion, StableSince};
use rustc_attr_parsing::parse_version;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_data_structures::sync::Lock;
use rustc_errors::{Applicability, Diag, DiagMessage, MultiSpan};
use rustc_feature::{ACCEPTED_LANG_FEATURES, UNSTABLE_LANG_FEATURES};
use rustc_hir::def::{CtorKind, DefKind, Res};
use rustc_hir::def_id::{CRATE_DEF_ID, DefId, LocalDefId, LocalDefIdMap};
use rustc_hir::pat_util::EnumerateAndAdjustIterator as _;
use rustc_hir::{Body, BodyId, Expr, ExprKind, HirId, HirIdMap, HirIdSet, Mutability, Node, Pat, PatExpr, PatKind, UnOp};
use rustc_lint::{EarlyContext, EarlyLintPass, LateContext, Lint, LintPass, LintVec};
use rustc_middle::middle::stability::EvalResult;
use rustc_middle::ty::adjustment::{Adjust, AutoBorrow, DerefAdjustKind};
use rustc_middle::ty::{self, CallerBoundsIterator as _, FieldDef, FnSig, PolyTraitClause, Ty, TyCtxt, TypeckResults, TypingEnv, Unnormalized, VariantDef};
use rustc_span::{DUMMY_SP, ExpnKind, FileName, MacroKind, RemapPathScopeComponents, Span, Symbol};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Gate {
    Open,
    Feature(Symbol),
    Closed,
}

impl Gate {
    fn released(msrv: Option<RustcVersion>, since: StableSince) -> Self {
        match since {
            StableSince::Version(release) if msrv.is_none_or(|minimum| minimum >= release) => Self::Open,
            StableSince::Current if msrv.is_none_or(|minimum| minimum >= RustcVersion::CURRENT) => Self::Open,
            _ => Self::Closed,
        }
    }

    fn unstable(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>, feature: Symbol) -> Self {
        if msrv.is_none()
            && tcx.sess.unstable_features.is_nightly_build()
            && tcx.sess.opts.unstable_opts.allow_features.as_ref().is_none_or(|allowed| allowed.iter().any(|name| name == feature.as_str()))
        {
            Self::Feature(feature)
        } else {
            Self::Closed
        }
    }

    fn language(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>, feature: Symbol) -> Self {
        match ACCEPTED_LANG_FEATURES.iter().find(|known| known.name == feature) {
            Some(known) => parse_version(Symbol::intern(known.since)).map_or(Self::Closed, |since| Self::released(msrv, StableSince::Version(since))),
            None if tcx.features().enabled(feature) => Self::Open,
            None if UNSTABLE_LANG_FEATURES.iter().any(|known| known.name == feature) => Self::unstable(tcx, msrv, feature),
            None => Self::Closed,
        }
    }

    fn item(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>, item: Option<DefId>) -> Self {
        item.map_or(Self::Closed, |item| match tcx.eval_stability(item, None, DUMMY_SP, None) {
            EvalResult::Allow => tcx.lookup_stability(item).and_then(|stability| stability.stable_since()).map_or(Self::Open, |since| Self::released(msrv, since)),
            EvalResult::Deny { feature, .. } => Self::unstable(tcx, msrv, feature),
            EvalResult::Unmarked => Self::Closed,
        })
    }

    const fn open(self) -> bool { !matches!(self, Self::Closed) }
}

impl Display for Gate {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        match self {
            Self::Feature(feature) => write!(f, " under `#![feature({feature})]`"),
            Self::Open | Self::Closed => Ok(()),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Place {
    Field(LocalDefId),
    Static(LocalDefId),
    Local(HirId),
    Parameter(HirId),
}

impl Place {
    fn hir_id(self, cx: &LateContext<'_>) -> HirId {
        match self {
            Self::Field(item) | Self::Static(item) => cx.tcx.local_def_id_to_hir_id(item),
            Self::Local(binding) | Self::Parameter(binding) => binding,
        }
    }

    fn span(self, cx: &LateContext<'_>) -> Span {
        match self {
            Self::Field(item) | Self::Static(item) => cx.tcx.def_span(item),
            Self::Local(binding) | Self::Parameter(binding) => cx.tcx.hir_span(binding),
        }
    }

    fn name(self, cx: &LateContext<'_>) -> Symbol { cx.tcx.hir_name(self.hir_id(cx)) }
}

#[derive(Clone, Copy)]
enum Access<'tcx> {
    Copied,
    Borrowed,
    Moved,
    Mutated,
    Assigned(&'tcx Expr<'tcx>),
}

impl Access<'_> {
    const fn writes(self) -> bool {
        match self {
            Self::Mutated | Self::Assigned(_) => true,
            Self::Copied | Self::Borrowed | Self::Moved => false,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct FormatArgsCollector {
    format_args: FxHashMap<Span, FormatArgs>,
    storage: FormatArgsStorage,
}

struct Recorded {
    value: FxHashSet<DefId>,
    record: FxHashSet<DefId>,
    wrappers: FxHashSet<DefId>,
}

impl Recorded {
    fn new(tcx: TyCtxt<'_>) -> Self {
        Self {
            value: paths(tcx, PathNS::Type, &["tracing_core::field::Value"]),
            record: paths(tcx, PathNS::Value, &["tracing::span::Span::record"]),
            wrappers: paths(tcx, PathNS::Value, &["tracing_core::field::display", "tracing_core::field::debug"]),
        }
    }

    fn field<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(&'tcx Expr<'tcx>, Span)> {
        let typeck = cx.typeck_results();
        let recorded = match expr.kind {
            ExprKind::Cast(recorded, _)
                if let ty::Ref(_, object, _) = typeck.expr_ty(expr).kind()
                    && let ty::Dynamic(predicates, ..) = object.kind()
                    && predicates.principal_def_id().is_some_and(|principal| self.value.contains(&principal)) =>
                Some(recorded),
            ExprKind::Call(_, [_, _, recorded]) | ExprKind::MethodCall(_, _, [_, recorded], _) if fn_def_id(cx, expr).is_some_and(|method| self.record.contains(&method)) => Some(recorded),
            _ => None,
        }?;
        let call = expr.span.source_callsite();
        (!call.from_expansion() && !macro_backtrace(expr.span).any(|expansion| matches!(expansion.kind, MacroKind::Attr | MacroKind::Derive))).then(|| {
            let value = peel_hir_expr_refs(recorded).0;
            let shown = match value.kind {
                ExprKind::Call(_, [shown]) if fn_def_id(cx, value).is_some_and(|wrapper| self.wrappers.contains(&wrapper)) => peel_hir_expr_refs(shown).0,
                _ => value,
            };
            (shown, call)
        })
    }
}

#[derive(Clone, Default)]
struct Renderings(Arc<Lock<LocalDefIdMap<HirIdSet>>>);

impl Renderings {
    fn record(&self, cx: &LateContext<'_>, source: HirId) { _ = self.0.lock().entry(cx.tcx.typeck_root_def_id_local(cx.tcx.hir_enclosing_body_owner(source))).or_default().insert(source); }

    fn take(&self, owner: LocalDefId) -> HirIdSet { self.0.lock().remove(&owner).unwrap_or_default() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ORIGINS]

fn workspace_def(cx: &LateContext<'_>, item: DefId) -> bool {
    let source_map = cx.tcx.sess.source_map();
    item.is_local()
        || matches!(source_map.span_to_filename(cx.tcx.def_span(item)), FileName::Real(file)
            if source_map.working_dir().local_path().is_some_and(|root| file.embeddable_name(RemapPathScopeComponents::DIAGNOSTICS).1.starts_with(root)))
}

fn in_test(tcx: TyCtxt<'_>, node: HirId) -> bool { is_in_test_function(tcx, node) || is_in_cfg_test(tcx, node) }

fn expanded_externally(cx: &LateContext<'_>, span: Span) -> bool {
    span.macro_backtrace().any(|expansion| !matches!(expansion.kind, ExpnKind::Macro(MacroKind::Bang, _)) || !expansion.macro_def_id.is_some_and(|written| workspace_def(cx, written)))
}

fn derived(tcx: TyCtxt<'_>, item: DefId) -> bool {
    matches!(tcx.expn_that_defined(item).expn_data().kind, ExpnKind::Macro(MacroKind::Derive, _)) || macro_backtrace(tcx.def_span(item)).any(|call| call.kind == MacroKind::Derive)
}

fn derived_impl(tcx: TyCtxt<'_>, implementation: DefId) -> bool { tcx.is_automatically_derived(implementation) && derived(tcx, implementation) }

fn exported(cx: &LateContext<'_>, item: LocalDefId) -> bool { cx.tcx.entry_fn(()).is_none() && cx.effective_visibilities.is_exported(item) }

fn entry(cx: &LateContext<'_>, item: LocalDefId) -> bool {
    is_entrypoint_fn(cx, item.to_def_id()) || cx.tcx.sess.is_test_crate() && cx.tcx.local_parent(item) == CRATE_DEF_ID && cx.tcx.item_name(item) == sym::main
}

#[track_caller]
fn emit(cx: &LateContext<'_>, lint: &'static Lint, node: HirId, span: impl Into<MultiSpan>, message: impl Into<DiagMessage>, decorate: impl FnOnce(&mut Diag<'_>)) {
    span_lint_hir_and_then(cx, lint, node, span, message, |diag| {
        decorate(diag);
        _ = diag.help(format!(
            "for further information visit {}/blob/{}@{}/{}/{}.md",
            env!("CARGO_PKG_REPOSITORY"),
            env!("CARGO_CRATE_NAME"),
            env!("CARGO_PKG_VERSION"),
            file!().split(['/', '\\']).dropping_back(1).chain(["rules"]).format("/"),
            lint.name_lower(),
        ));
    });
}

fn suggest<M, R>(cx: &LateContext<'_>, node: HirId, diag: &mut Diag<'_>, span: Span, help: M, replacement: R, applicability: Applicability)
where
    M: Into<DiagMessage>,
    R: ToString,
{
    if span.from_expansion()
        || match cx.tcx.hir_node(node) {
            Node::Expr(expr) => is_from_proc_macro(cx, expr),
            Node::Pat(pat) => is_from_proc_macro(cx, pat),
            _ => false,
        }
    {
        diag.span_help(span, help);
    } else {
        diag.span_suggestion(span, help, replacement, applicability);
    }
}

// --- [PATHS]

fn resolve<T>(tcx: TyCtxt<'_>, namespace: PathNS, table: &[(&str, T)]) -> FxHashMap<DefId, T>
where T: Copy {
    table.iter().flat_map(|&(path, value)| lookup_path_str(tcx, namespace, path).into_iter().map(move |resolved| (resolved, value))).collect()
}

fn paths(tcx: TyCtxt<'_>, namespace: PathNS, listed: &[&str]) -> FxHashSet<DefId> { listed.iter().flat_map(|listed| lookup_path_str(tcx, namespace, listed)).collect() }

fn path(tcx: TyCtxt<'_>, namespace: PathNS, named: &str) -> Option<DefId> { lookup_path_str(tcx, namespace, named).into_iter().next() }

fn impl_owner(tcx: TyCtxt<'_>, item: DefId) -> Option<Ty<'_>> { tcx.impl_of_assoc(item).map(|implementation| tcx.type_of(implementation).instantiate_identity().skip_normalization()) }

fn associated_trait(tcx: TyCtxt<'_>, item: DefId) -> Option<DefId> { tcx.trait_of_assoc(tcx.opt_associated_item(item)?.trait_item_or_self().ok()?) }

// --- [TYPES]

fn result_parts<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> Option<(Ty<'tcx>, Ty<'tcx>)> {
    match ty.kind() {
        ty::Adt(result, args) if result.is_diag_item(cx, sym::Result) => Some((args.type_at(0), args.type_at(1))),
        _ => None,
    }
}

fn pointee<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
    let referent = ty.peel_refs();
    match referent.kind() {
        ty::Adt(owner, args)
            if (owner.is_box() || matches!(owner.opt_diag_name(cx), Some(sym::Arc | sym::Rc | sym::Cow)))
                && let Some(inner) = args.types().next() =>
            inner,
        _ => referent,
    }
}

fn is_text<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> bool {
    let text = pointee(cx, ty);
    text.is_str() || text.is_lang_item(cx, LangItem::String)
}

fn is_error<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> bool { cx.tcx.get_diagnostic_item(sym::Error).is_some_and(|error| implements_trait(cx, pointee(cx, ty), error, &[])) }

fn signature(tcx: TyCtxt<'_>, item: DefId) -> FnSig<'_> {
    tcx.instantiate_bound_regions_with_erased(tcx.normalize_erasing_regions(TypingEnv::non_body_analysis(tcx, item), tcx.fn_sig(item).instantiate_identity()))
}

fn awaited_output(tcx: TyCtxt<'_>, item: DefId) -> Ty<'_> {
    let output = signature(tcx, item).output();
    tcx.get_impl_future_output_ty(output).map_or(output, |future| tcx.normalize_erasing_regions(TypingEnv::non_body_analysis(tcx, item), Unnormalized::new(future)))
}

fn bounds_of<'tcx>(tcx: TyCtxt<'tcx>, item: DefId, param: Ty<'tcx>) -> impl Iterator<Item = PolyTraitClause<'tcx>> { tcx.param_env(item).caller_bounds().trait_clauses(tcx).with_self_ty(param).iter() }

// --- [PLACES]

fn accessed_field(typeck: &TypeckResults<'_>, access: &Expr<'_>) -> Option<DefId> {
    match access.kind {
        ExprKind::Field(base, _) => Some(typeck.expr_ty_adjusted(base).peel_refs().ty_adt_def()?.non_enum_variant().fields[typeck.field_index(access.hir_id)].did),
        _ => None,
    }
}

fn place(cx: &LateContext<'_>, expr: &Expr<'_>) -> Option<Place> {
    match expr.kind {
        ExprKind::Field(..) => accessed_field(cx.typeck_results(), expr)?.as_local().map(Place::Field),
        ExprKind::Path(qpath) => match cx.qpath_res(&qpath, expr.hir_id) {
            Res::Local(binding) => Some(if matches!(cx.tcx.parent_hir_node(binding), Node::Param(_)) { Place::Parameter(binding) } else { Place::Local(binding) }),
            res => res.opt_def_id().filter(|&item| cx.tcx.is_static(item))?.as_local().map(Place::Static),
        },
        _ => None,
    }
}

fn access<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Access<'tcx> {
    let typeck = cx.typeck_results();
    let analyze = |current: &'tcx Expr<'tcx>| {
        let site = get_expr_use_site(cx.tcx, typeck, current.span.ctxt(), current);
        let used = if let Node::Expr(used) = site.node { Some(used) } else { None };
        let borrowed = site
            .adjustments
            .iter()
            .find_map(|adjustment| match adjustment.kind {
                Adjust::Borrow(AutoBorrow::Ref(borrow)) => Some(Mutability::from(borrow)),
                Adjust::Borrow(AutoBorrow::RawPtr(mutability) | AutoBorrow::Pin(mutability)) | Adjust::GenericReborrow(mutability) => Some(mutability),
                Adjust::Deref(DerefAdjustKind::Overloaded(deref)) => Some(deref.mutbl),
                Adjust::Deref(DerefAdjustKind::Builtin | DerefAdjustKind::Pin) | Adjust::NeverToAny | Adjust::Pointer(_) => None,
            })
            .or_else(|| if let ExprKind::AddrOf(_, mutability, _) = used?.kind { Some(mutability) } else { None });
        match (borrowed, used.map(|used| (used, used.kind))) {
            (Some(Mutability::Mut), _) => Either::Right(Access::Mutated),
            (Some(Mutability::Not), _) => Either::Right(Access::Borrowed),
            (None, Some((_, ExprKind::Assign(target, value, _)))) if target.hir_id == site.child_id => Either::Right(Access::Assigned(value)),
            (None, Some((_, ExprKind::AssignOp(_, target, _)))) if target.hir_id == site.child_id => Either::Right(Access::Mutated),
            (None, Some((projection, ExprKind::Field(base, _) | ExprKind::Unary(UnOp::Deref, base) | ExprKind::Index(base, ..)))) if base.hir_id == site.child_id => Either::Left(projection),
            (None, _) if is_copy(cx, typeck.expr_ty(current)) => Either::Right(Access::Copied),
            (None, _) => Either::Right(Access::Moved),
        }
    };
    match analyze(expr) {
        Either::Right(result) => result,
        Either::Left(projection) => iter::successors(Some(analyze(projection)), |state| match state {
            Either::Left(next) => Some(analyze(next)),
            Either::Right(_) => None,
        })
        .find_map(|state| match state {
            Either::Left(_) => None,
            Either::Right(Access::Assigned(_) | Access::Mutated) => Some(Access::Mutated),
            Either::Right(Access::Copied | Access::Borrowed) => Some(Access::Borrowed),
            Either::Right(Access::Moved) => Some(Access::Moved),
        })
        .unwrap_or(Access::Moved),
    }
}

fn pattern_fields<'tcx>(typeck: &TypeckResults<'tcx>, pat: &'tcx Pat<'tcx>) -> impl Iterator<Item = (DefId, &'tcx Pat<'tcx>)> {
    let variant = |qpath| typeck.pat_ty(pat).ty_adt_def().map(|adt| adt.variant_of_res(typeck.qpath_res(qpath, pat.hir_id)));
    match &pat.kind {
        PatKind::Struct(qpath, fields, _) => variant(qpath).map(|variant| Either::Left(fields.iter().map(move |field| (variant.fields[typeck.field_index(field.hir_id)].did, field.pat)))),
        PatKind::TupleStruct(qpath, fields, rest) => variant(qpath)
            .map(|variant| Either::Right(fields.iter().enumerate_and_adjust(variant.fields.len(), *rest).map(move |(index, field)| (variant.fields[FieldIdx::from_usize(index)].did, field)))),
        _ => None,
    }
    .into_iter()
    .flatten()
}

// --- [EXPRESSIONS]

fn constructed<'tcx>(typeck: &TypeckResults<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(&'tcx VariantDef, impl ExactSizeIterator<Item = (&'tcx FieldDef, &'tcx Expr<'tcx>)> + Clone)> {
    let (variant, fields) = match expr.kind {
        ExprKind::Struct(qpath, fields, _) => {
            let variant = typeck.expr_ty(expr).ty_adt_def()?.variant_of_res(typeck.qpath_res(qpath, expr.hir_id));
            Some((variant, Either::Left(fields)))
        }
        ExprKind::Call(&Expr { kind: ExprKind::Path(qpath), hir_id, .. }, arguments) if let ctor @ (Res::Def(DefKind::Ctor(..), _) | Res::SelfCtor(_)) = typeck.qpath_res(&qpath, hir_id) => {
            let variant = typeck.expr_ty(expr).ty_adt_def()?.variant_of_res(ctor);
            Some((variant, Either::Right(arguments)))
        }
        ExprKind::Path(qpath)
            if let ctor @ (Res::Def(DefKind::Ctor(_, CtorKind::Const), _) | Res::SelfCtor(_)) = typeck.qpath_res(&qpath, expr.hir_id)
                && let ty::Adt(adt, _) = typeck.expr_ty(expr).kind() =>
            Some((adt.variant_of_res(ctor), Either::Right(&[][..]))),
        _ => None,
    }?;
    Some((variant, fields.map_either(|fields| fields.iter().map(move |field| (&variant.fields[typeck.field_index(field.hir_id)], field.expr)), |arguments| iter::zip(&variant.fields, arguments))))
}

fn literal_or_const(typeck: &TypeckResults<'_>, expr: &Expr<'_>) -> bool {
    matches!(expr.kind, ExprKind::Lit(_))
        || matches!(expr.kind, ExprKind::Unary(UnOp::Neg, operand) if matches!(operand.kind, ExprKind::Lit(_)))
        || matches!(expr.kind, ExprKind::Path(qpath) if matches!(typeck.qpath_res(&qpath, expr.hir_id), Res::Def(DefKind::Const | DefKind::AssocConst | DefKind::Ctor(_, CtorKind::Const), _)))
}

fn fn_item_value(cx: &LateContext<'_>, expr: &Expr<'_>) -> Option<DefId> {
    match &expr.kind {
        ExprKind::Path(qpath)
            if let Res::Def(DefKind::Fn | DefKind::AssocFn, function) = cx.qpath_res(qpath, expr.hir_id)
                && !get_parent_expr(cx, expr).is_some_and(|call| matches!(call.kind, ExprKind::Call(callee, _) if callee.hir_id == expr.hir_id)) =>
            Some(function),
        _ => None,
    }
}

fn parameter(body: &Body<'_>, expr: &Expr<'_>) -> Option<usize> {
    let local = expr.res_local_id()?;
    body.params.iter().position(|parameter| parameter.pat.hir_id == local)
}

fn parameter_of<'tcx>(cx: &LateContext<'tcx>, call: &Expr<'_>, argument: &Expr<'_>) -> Option<(DefId, Ty<'tcx>)> {
    let arguments = match call.kind {
        ExprKind::Call(_, arguments) | ExprKind::MethodCall(_, _, arguments, _) => Some(arguments),
        _ => None,
    }?;
    let position = arguments.iter().position(|candidate| candidate.hir_id == argument.hir_id)?;
    let callee = fn_def_id(cx, call)?;
    let inputs = signature(cx.tcx, callee).inputs();
    Some((callee, *inputs.get(inputs.len().checked_sub(arguments.len())?..)?.get(position)?))
}

// --- [ITEMS]

fn generated(cx: &LateContext<'_>, node: HirId) -> bool {
    iter::once(node.owner)
        .chain(cx.tcx.hir_parent_owner_iter(node).map(|(owner, _)| owner))
        .any(|owner| derived(cx.tcx, owner.to_def_id()) || macro_backtrace(cx.tcx.def_span(owner)).any(|call| call.kind == MacroKind::Attr))
}

fn item_path(cx: &LateContext<'_>, item: DefId) -> String {
    let tcx = cx.tcx;
    let owner = |implementation: DefId| tcx.type_of(implementation).instantiate_identity().skip_normalization().opt_def_id();
    match (tcx.inherent_impl_of_assoc(item), tcx.trait_impl_of_assoc(item).and_then(|implementation| owner(implementation).zip(tcx.impl_opt_trait_id(implementation)))) {
        (Some(implementation), _) => format!(
            "{}::{}",
            owner(implementation).map_or_else(|| format!("<{}>", tcx.type_of(implementation).instantiate_identity().skip_normalization()), |owner| tcx.def_path_str(owner)),
            tcx.item_name(item)
        ),
        (None, Some((owner, declared))) if declared.krate == item.krate && owner.krate != item.krate => {
            format!("{}::{}", tcx.def_path_str(declared), tcx.item_name(item))
        }
        (None, Some((owner, declared))) => format!("<{} as {}>::{}", tcx.def_path_str(owner), tcx.def_path_str(declared), tcx.item_name(item)),
        (None, None) => tcx.def_path_str(item),
    }
}

// --- [BODIES]

fn parameters_match(tcx: TyCtxt<'_>, locals: &mut HirIdMap<HirId>, left_id: BodyId, right_id: BodyId) -> bool {
    let [left_body, right_body] = [left_id, right_id].map(|body| tcx.hir_body(body));
    left_body.params.len() == right_body.params.len() && {
        let [left_typeck, right_typeck] = [left_id, right_id].map(|body| tcx.typeck_body(body));
        let [left_eval, right_eval] =
            [(left_id, left_typeck), (right_id, right_typeck)].map(|(body, typeck)| ConstEvalCtxt::with_env(tcx, TypingEnv::non_body_analysis(tcx, tcx.hir_body_owner_def_id(body)), typeck));
        let equal_constant =
            |left: &PatExpr<'_>, right: &PatExpr<'_>| left_eval.eval_pat_expr(left).zip(right_eval.eval_pat_expr(right)).is_some_and(|(left_value, right_value)| left_value == right_value);
        let mut pending = iter::zip(left_body.params, right_body.params).map(|(left, right)| (left.pat, right.pat)).collect::<Vec<_>>();
        let compared: ControlFlow<bool> = iter::repeat(()).try_for_each(|()| {
            let (left, right) = pending.pop().map_or(ControlFlow::Break(true), ControlFlow::Continue)?;
            match (left.kind, right.kind) {
                (PatKind::Wild, PatKind::Wild) | (PatKind::Never, PatKind::Never) => (),
                (PatKind::Binding(left_mode, left_binding, _, left_inner), PatKind::Binding(right_mode, right_binding, _, right_inner))
                    if left_mode == right_mode && left_inner.is_some() == right_inner.is_some() && locals.insert(left_binding, right_binding).is_none_or(|mapped| mapped == right_binding) =>
                    pending.extend(left_inner.zip(right_inner)),
                (PatKind::Tuple(left_items, left_rest), PatKind::Tuple(right_items, right_rest))
                | (PatKind::TupleStruct(_, left_items, left_rest), PatKind::TupleStruct(_, right_items, right_rest))
                    if left_rest == right_rest
                        && left_items.len() == right_items.len()
                        && match (left.kind, right.kind) {
                            (PatKind::TupleStruct(left_path, ..), PatKind::TupleStruct(right_path, ..)) =>
                                left_typeck.qpath_res(&left_path, left.hir_id) == right_typeck.qpath_res(&right_path, right.hir_id),
                            _ => true,
                        } =>
                    pending.extend(iter::zip(left_items, right_items)),
                (PatKind::Struct(left_path, left_fields, _), PatKind::Struct(right_path, right_fields, _))
                    if left_fields.len() == right_fields.len()
                        && left_typeck.qpath_res(&left_path, left.hir_id) == right_typeck.qpath_res(&right_path, right.hir_id)
                        && iter::zip(left_fields, right_fields).all(|(left_field, right_field)| left_typeck.field_index(left_field.hir_id) == right_typeck.field_index(right_field.hir_id)) =>
                    pending.extend(iter::zip(left_fields, right_fields).map(|(left_field, right_field)| (left_field.pat, right_field.pat))),
                (PatKind::Or(left_items), PatKind::Or(right_items)) if left_items.len() == right_items.len() => pending.extend(iter::zip(left_items, right_items)),
                (PatKind::Deref(left_inner), PatKind::Deref(right_inner)) => pending.push((left_inner, right_inner)),
                (PatKind::Ref(left_inner, left_pinned, left_mutability), PatKind::Ref(right_inner, right_pinned, right_mutability))
                    if left_pinned == right_pinned && left_mutability == right_mutability =>
                    pending.push((left_inner, right_inner)),
                (PatKind::Expr(left_expr), PatKind::Expr(right_expr)) if equal_constant(left_expr, right_expr) => (),
                (PatKind::Guard(left_inner, left_guard), PatKind::Guard(right_inner, right_guard))
                    if left_eval.eval(left_guard).zip(right_eval.eval(right_guard)).is_some_and(|(left_value, right_value)| left_value == right_value) =>
                    pending.push((left_inner, right_inner)),
                (PatKind::Range(left_start, left_end, left_inclusive), PatKind::Range(right_start, right_end, right_inclusive))
                    if left_inclusive == right_inclusive
                        && [(left_start, right_start), (left_end, right_end)].into_iter().all(|bounds| match bounds {
                            (None, None) => true,
                            (Some(left_bound), Some(right_bound)) => equal_constant(left_bound, right_bound),
                            (Some(_), None) | (None, Some(_)) => false,
                        }) =>
                    (),
                (PatKind::Slice(left_start, left_middle, left_end), PatKind::Slice(right_start, right_middle, right_end))
                    if left_start.len() == right_start.len() && left_end.len() == right_end.len() && left_middle.is_some() == right_middle.is_some() =>
                    pending.extend(iter::zip(left_start, right_start).chain(left_middle.zip(right_middle)).chain(iter::zip(left_end, right_end))),
                _ => ControlFlow::Break(false)?,
            }
            ControlFlow::Continue(())
        });
        compared.break_value() == Some(true)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl LintPass for FormatArgsCollector {
    fn name(&self) -> &'static str { "FormatArgsCollector" }
    fn get_lints(&self) -> LintVec { LintVec::new() }
}

impl EarlyLintPass for FormatArgsCollector {
    fn check_expr(&mut self, _: &EarlyContext<'_>, expr: &rustc_ast::Expr) {
        if let rustc_ast::ExprKind::FormatArgs(args) = &expr.kind {
            self.format_args.insert(expr.span.with_parent(None), (**args).clone());
        }
    }

    fn check_crate_post(&mut self, _: &EarlyContext<'_>, _: &Crate) { self.storage.set(mem::take(&mut self.format_args)); }
}

macro_rules! lint {
    ($($visibility:vis $lint:ident: $description:literal),+ $(,)?) => {
        lint!(Pass; $($visibility $lint: $description),+);
        pub(crate) struct Pass;
        impl Pass { pub(crate) const fn new(_: ::rustc_middle::ty::TyCtxt<'_>) -> Self { Self } }
    };
    (default $pass:ty; $($visibility:vis $lint:ident: $description:literal),+ $(,)?) => {
        lint!($pass; $($visibility $lint: $description),+);
        impl $pass { pub(crate) fn new(_: ::rustc_middle::ty::TyCtxt<'_>) -> Self { Self::default() } }
    };
    ($pass:ty; $($visibility:vis $lint:ident: $description:literal),+ $(,)?) => {
        $(::rustc_lint::declare_lint! { $visibility $lint, Deny, $description })+
        ::rustc_lint::impl_lint_pass!($pass => [$($lint),+]);
    };
}

dylint_linting::dylint_library!();

mod concurrency;
mod duplication;
mod errors;
mod expressions;
mod interior_mutability;
mod items;
mod macros;
mod manual;
mod patterns;
mod representation;

#[expect(unsafe_code, reason = "dylint-driver loads register_lints by its unmangled symbol")]
#[unsafe(no_mangle)]
pub extern "Rust" fn register_lints(session: &rustc_session::Session, store: &mut rustc_lint::LintStore) {
    let rust_version = Symbol::intern("CARGO_PKG_RUST_VERSION");
    #[expect(clippy::disallowed_methods, reason = "rustc writes dep-info before a lint pass reads `TyCtxt::env_var_os`, so registration records it, as `dylint_linting` records `DYLINT_TOML`")]
    let (modules, version) = (
        env::var("CARGO_PKG_NAME").map(|package| format!("{}_MODULE_FILES_{}", env!("CARGO_CRATE_NAME").to_uppercase(), package.replace('-', "_"))).map(|variable| (env::var(&variable), variable)),
        env::var(rust_version.as_str()),
    );
    match modules {
        Ok((Ok(files), variable)) => _ = session.env_depinfo.lock().insert((Symbol::intern(&variable), Some(Symbol::intern(&files)))),
        Ok((Err(VarError::NotPresent), variable)) => _ = session.env_depinfo.lock().insert((Symbol::intern(&variable), None)),
        Err(VarError::NotPresent) => (),
        Ok((Err(VarError::NotUnicode(value)), _)) | Err(VarError::NotUnicode(value)) => _ = session.dcx().err(format!("`{}` is not UTF-8, so Cargo cannot track it", value.display())),
    }
    let written_version = match version {
        Ok(stated) => Some(Symbol::intern(&stated)),
        Err(VarError::NotPresent | VarError::NotUnicode(_)) => None,
    };
    _ = session.env_depinfo.lock().insert((rust_version, written_version));
    let msrv = written_version.filter(|stated| !stated.as_str().is_empty()).and_then(|stated| {
        let comparator = stated.as_str().parse::<Comparator>().inspect_err(|error| _ = session.dcx().err(format!("could not read Cargo's declared Rust version `{stated}`: {error}"))).ok()?;
        Some(RustcVersion { major: comparator.major.try_into().ok()?, minor: comparator.minor.unwrap_or_default().try_into().ok()?, patch: comparator.patch.unwrap_or_default().try_into().ok()? })
    });
    let (format_args, renderings) = (FormatArgsStorage::default(), Renderings::default());
    store.register_early_lint_pass(Box::new({
        let format_args = format_args.clone();
        move || Box::new(FormatArgsCollector { format_args: FxHashMap::default(), storage: format_args.clone() })
    }));
    store.register_lints(&concurrency::blocking_call_in_async::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(concurrency::blocking_call_in_async::Pass::new(tcx))));
    store.register_lints(&concurrency::detached_task::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(concurrency::detached_task::Pass::new(tcx))));
    store.register_lints(&concurrency::effect_in_rcu::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(concurrency::effect_in_rcu::Pass::new(tcx))));
    store.register_lints(&concurrency::short_circuited_join::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(concurrency::short_circuited_join::Pass::new(tcx))));
    store.register_lints(&concurrency::unending_join::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(concurrency::unending_join::Pass::new(tcx))));
    store.register_lints(&duplication::duplicate_body::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(duplication::duplicate_body::Pass::new(tcx))));
    store.register_lints(&duplication::duplicate_trait_constant::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(duplication::duplicate_trait_constant::Pass::new(tcx))));
    store.register_lints(&duplication::duplicate_type::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(duplication::duplicate_type::Pass::new(tcx))));
    store.register_lints(&errors::debug_main_error::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(errors::debug_main_error::Pass::new(tcx, msrv))));
    store.register_lints(&errors::decode_without_path::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::decode_without_path::Pass::new(tcx))));
    store.register_lints(&errors::discarded_error::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::discarded_error::Pass::new(tcx))));
    store.register_lints(&errors::discarded_error_source::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::discarded_error_source::Pass::new(tcx))));
    store.register_lints(&errors::error_field_without_sources::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(errors::error_field_without_sources::Pass::new(tcx, msrv))));
    store.register_lints(&errors::manual_error_impl::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::manual_error_impl::Pass::new(tcx))));
    store.register_lints(&errors::partition_by_result::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::partition_by_result::Pass::new(tcx))));
    store.register_lints(&errors::redundant_error_conversion::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(errors::redundant_error_conversion::Pass::new(tcx, msrv))));
    store.register_lints(&errors::source_in_error_message::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::source_in_error_message::Pass::new(tcx))));
    store.register_lints(&errors::stringified_error::Pass::lint_vec());
    store.register_late_lint_pass(Box::new({
        let (format_args, renderings) = (format_args.clone(), renderings.clone());
        move |tcx: TyCtxt<'_>| Box::new(errors::stringified_error::Pass::new(tcx, format_args.clone(), renderings.clone()))
    }));
    store.register_lints(&errors::untyped_error::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(errors::untyped_error::Pass::new(tcx))));
    store.register_lints(&expressions::absurd_nonzero_comparison::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(expressions::absurd_nonzero_comparison::Pass::new(tcx))));
    store.register_lints(&expressions::assertions_outside_tests::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(expressions::assertions_outside_tests::Pass::new(tcx))));
    store.register_lints(&expressions::explicit_iter_chain_zip::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(expressions::explicit_iter_chain_zip::Pass::new(tcx, msrv))));
    store.register_lints(&expressions::reflexive_assertion::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(expressions::reflexive_assertion::Pass::new(tcx))));
    store.register_lints(&expressions::redundant_clone_in_closure::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(expressions::redundant_clone_in_closure::Pass::new(tcx))));
    store.register_lints(&expressions::statement_control_flow::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(expressions::statement_control_flow::Pass::new(tcx))));
    store.register_lints(&expressions::wrapping_arithmetic::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(expressions::wrapping_arithmetic::Pass::new(tcx))));
    store.register_lints(&interior_mutability::interior_mutable_static::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(interior_mutability::interior_mutable_static::Pass::new(tcx))));
    store.register_lints(&interior_mutability::needless_cell::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(interior_mutability::needless_cell::Pass::new(tcx))));
    store.register_lints(&items::imports::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(items::imports::Pass::new(tcx))));
    store.register_lints(&items::modules::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(items::modules::Pass::new(tcx))));
    store.register_lints(&macros::formatting::Pass::lint_vec());
    store.register_late_lint_pass(Box::new({
        let (format_args, renderings) = (format_args.clone(), renderings.clone());
        move |tcx: TyCtxt<'_>| Box::new(macros::formatting::Pass::new(tcx, format_args.clone(), renderings.clone()))
    }));
    store.register_lints(&macros::renamed_function_params_in_macro::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(macros::renamed_function_params_in_macro::Pass::new(tcx))));
    store.register_lints(&macros::restriction_in_macro::Pass::lint_vec());
    store.register_late_lint_pass(Box::new({
        let format_args = format_args.clone();
        move |tcx: TyCtxt<'_>| Box::new(macros::restriction_in_macro::Pass::new(tcx, format_args.clone(), msrv))
    }));
    store.register_lints(&manual::manual_anonymous_impl::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_anonymous_impl::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_bool_toggle::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(manual::manual_bool_toggle::Pass::new(tcx))));
    store.register_lints(&manual::manual_default_field_values::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_default_field_values::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_drop_guard::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_drop_guard::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_from_utf8_lossy_owned::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_from_utf8_lossy_owned::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_partition::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(manual::manual_partition::Pass::new(tcx))));
    store.register_lints(&manual::manual_path_is_empty::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_path_is_empty::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_retain_back::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_retain_back::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_set_operator::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(manual::manual_set_operator::Pass::new(tcx))));
    store.register_lints(&manual::manual_slice_as_array::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_slice_as_array::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_type_changing_struct_update::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_type_changing_struct_update::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_upcast::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_upcast::Pass::new(tcx, msrv))));
    store.register_lints(&manual::manual_vec_from_fn::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(manual::manual_vec_from_fn::Pass::new(tcx, msrv))));
    store.register_lints(&patterns::manual_deref_pattern::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(patterns::manual_deref_pattern::Pass::new(tcx, msrv))));
    store.register_lints(&patterns::matching::Pass::lint_vec());
    store.register_late_lint_pass(Box::new({
        let format_args = format_args.clone();
        move |tcx: TyCtxt<'_>| Box::new(patterns::matching::Pass::new(tcx, format_args.clone(), msrv))
    }));
    store.register_lints(&patterns::wildcard_workspace_enum_match_arm::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(patterns::wildcard_workspace_enum_match_arm::Pass::new(tcx))));
    store.register_lints(&representation::fallback::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::fallback::Pass::new(tcx))));
    store.register_lints(&representation::formatted_tracing_value::Pass::lint_vec());
    store.register_late_lint_pass(Box::new({
        let renderings = renderings.clone();
        move |tcx: TyCtxt<'_>| Box::new(representation::formatted_tracing_value::Pass::new(tcx, renderings.clone()))
    }));
    store.register_lints(&representation::manual_reference_impl::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::manual_reference_impl::Pass::new(tcx))));
    store.register_lints(&representation::manual_serialization::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::manual_serialization::Pass::new(tcx))));
    store.register_lints(&representation::manual_variant_array::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::manual_variant_array::Pass::new(tcx))));
    store.register_lints(&representation::needless_reference_field::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::needless_reference_field::Pass::new(tcx))));
    store.register_lints(&representation::needless_struct::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::needless_struct::Pass::new(tcx))));
    store.register_lints(&representation::option_field_pairs::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::option_field_pairs::Pass::new(tcx))));
    store.register_lints(&representation::restated_constant::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(representation::restated_constant::Pass::new(tcx, msrv))));
    store.register_lints(&representation::single_impl_trait::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::single_impl_trait::Pass::new(tcx))));
    store.register_lints(&representation::stringified_uuid::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(move |tcx: TyCtxt<'_>| Box::new(representation::stringified_uuid::Pass::new(tcx, format_args.clone(), renderings.clone()))));
    store.register_lints(&representation::stringly_typed_value::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::stringly_typed_value::Pass::new(tcx))));
    store.register_lints(&representation::type_alias::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::type_alias::Pass::new(tcx))));
    store.register_lints(&representation::untyped_json_access::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::untyped_json_access::Pass::new(tcx))));
    store.register_lints(&representation::variant_constant_functions::Pass::lint_vec());
    store.register_late_lint_pass(Box::new(|tcx: TyCtxt<'_>| Box::new(representation::variant_constant_functions::Pass::new(tcx))));
}
