use core::cell::OnceCell;

use clippy_utils::consts::{Constant, mir_to_const};
use clippy_utils::paths::PathNS;
use clippy_utils::{fn_def_id, sym};
use itertools::{Either, Itertools as _};
use rustc_ast::LitKind;
use rustc_attr_ir::RustcVersion;
use rustc_crate_store::ExternCrate;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxHashSet};
use rustc_errors::Applicability;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{ConstArgKind, Expr, ExprKind, HirId, LetStmt, Node, Pat, PatExpr, PatExprKind, PatKind, TyKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{AdtDef, Ty, TyCtxt};
use rustc_span::{Span, Symbol};

use crate::{Gate, emit, expanded_externally, generated, impl_owner, path, paths, signature, suggest};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Domain {
    Environment,
    Convention(DefId),
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    environment: FxHashSet<DefId>,
    attributes: FxHashSet<DefId>,
    key_view: Option<DefId>,
    meter: Option<DefId>,
    instruments: FxHashSet<DefId>,
    attribute_names: Option<DefId>,
    metric_names: Option<DefId>,
    inferred_length: Gate,
    variables: OnceCell<FxHashMap<Symbol, Vec<DefId>>>,
    values: FxHashMap<DefId, Option<Symbol>>,
}

lint!(Pass; RESTATED_CONSTANT: "literals that repeat a constant or a length the initializer determines");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>) -> Self {
        let visible = |module| path(tcx, PathNS::Type, module).filter(|module| tcx.extern_crate(module.krate).is_some_and(ExternCrate::is_direct));
        Self {
            environment: paths(tcx, PathNS::Value, &["std::env::var", "std::env::var_os", "std::env::set_var", "std::env::remove_var"]),
            attributes: paths(tcx, PathNS::Value, &["opentelemetry::Key::new", "opentelemetry::Key::from_static_str", "opentelemetry::KeyValue::new"]),
            key_view: path(tcx, PathNS::Value, "opentelemetry::Key::as_str"),
            meter: path(tcx, PathNS::Type, "opentelemetry::metrics::Meter"),
            instruments: paths(tcx, PathNS::Type, &["opentelemetry::metrics::InstrumentBuilder", "opentelemetry::metrics::AsyncInstrumentBuilder", "opentelemetry::metrics::HistogramBuilder"]),
            attribute_names: visible("opentelemetry_semantic_conventions::attribute"),
            metric_names: visible("opentelemetry_semantic_conventions::metric"),
            inferred_length: Gate::language(tcx, msrv, sym::generic_arg_infer),
            variables: OnceCell::new(),
            values: FxHashMap::default(),
        }
    }

    fn restated(&mut self, cx: &LateContext<'_>, domain: Domain, node: HirId, span: Span, text: Symbol) {
        let variable = |name: Symbol| name.as_str().contains('_') && name.as_str().bytes().all(|byte| byte == b'_' || byte.is_ascii_uppercase() || byte.is_ascii_digit());
        if !expanded_externally(cx, span) && !generated(cx, node) && (!matches!(domain, Domain::Environment) || variable(text)) {
            let tcx = cx.tcx;
            let candidates = match domain {
                Domain::Environment => Either::Left(
                    self.variables
                        .get_or_init(|| {
                            tcx.with_stable_hashing_context(|mut stable| {
                                tcx.visible_parent_map(())
                                    .items()
                                    .filter(|&(&constant, &module)| tcx.def_kind(constant) == DefKind::Const && tcx.extern_crate(module.krate).is_some_and(ExternCrate::is_direct))
                                    .map(|(&constant, _)| constant)
                                    .filter(|&constant| variable(tcx.item_name(constant)))
                                    .into_sorted(&mut stable)
                            })
                            .into_iter()
                            .map(|constant| (tcx.item_name(constant), constant))
                            .into_grouping_map_with_hasher(FxBuildHasher)
                            .collect()
                        })
                        .get(&text)
                        .into_iter()
                        .flatten()
                        .copied(),
                ),
                Domain::Convention(module) => {
                    let name = Symbol::intern(&text.as_str().to_ascii_uppercase().replace(['.', '-'], "_"));
                    Either::Right(tcx.module_children(module).iter().filter_map(move |child| match child.res {
                        Res::Def(DefKind::Const, id) if child.vis.is_public() && child.ident.name == name => Some(id),
                        _ => None,
                    }))
                }
            };
            let matched = candidates.filter(|&constant| {
                *self.values.entry(constant).or_insert_with(|| {
                    let held = tcx.type_of(constant).instantiate_identity().skip_normalization();
                    if tcx.lookup_deprecation(constant).is_none()
                        && held.peel_refs().is_str()
                        && let Ok(value) = tcx.const_eval_poly(constant)
                        && let Some(Constant::Str(contents)) = mir_to_const(tcx, value, held)
                    {
                        Some(Symbol::intern(&contents))
                    } else {
                        None
                    }
                }) == Some(text)
            });
            if let Ok(constant) = matched.exactly_one() {
                let path = tcx.def_path_str(constant);
                emit(cx, RESTATED_CONSTANT, node, span, format!("`\"{text}\"` spells `{path}`"), |diag| {
                    suggest(cx, node, diag, span, "replace the literal with the constant", &path, Applicability::MaybeIncorrect);
                });
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if self.inferred_length.open()
            && let Some((annotation, initializer)) = local.ty.zip(local.init)
            && let (TyKind::Array(_, length), value) = match (annotation.kind, initializer.kind) {
                (TyKind::Ref(_, inner, _), ExprKind::AddrOf(_, _, value)) => (inner.kind, value),
                _ => (annotation.kind, initializer),
            }
            && (matches!(value.kind, ExprKind::Array(_)) || matches!(value.kind, ExprKind::Repeat(_, repeat) if !matches!(repeat.kind, ConstArgKind::Infer(()))))
            && let Some(site) = match length.kind {
                ConstArgKind::Literal { lit: LitKind::Int(..), negated: false } => Some(length.span),
                ConstArgKind::Anon(operand) => match cx.tcx.hir_body_owned_by(operand.def_id).value.kind {
                    ExprKind::Lit(literal) if matches!(literal.node, LitKind::Int(..)) => Some(literal.span),
                    _ => None,
                },
                _ => None,
            }
            && !site.from_expansion()
            && !generated(cx, local.hir_id)
        {
            emit(cx, RESTATED_CONSTANT, local.hir_id, site, "this length repeats the array initializer's element count", |diag| {
                suggest(cx, local.hir_id, diag, site, "infer the length from the initializer", "_", Applicability::MachineApplicable);
            });
        }
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let literal = |argument: &Expr<'_>| match argument.kind {
            ExprKind::Lit(literal) if let LitKind::Str(text, _) = literal.node => Some(text),
            _ => None,
        };
        if let Some((arguments, associated)) = match expr.kind {
            ExprKind::Call(_, arguments) => Some((arguments, true)),
            ExprKind::MethodCall(_, _, arguments, _) => Some((arguments, false)),
            _ => None,
        } && arguments.iter().take(1 + usize::from(associated)).any(|argument| literal(argument).is_some())
            && let Some(callee) = fn_def_id(cx, expr)
            && let Some((domain, position)) = if self.environment.contains(&callee) {
                Some((Domain::Environment, 0))
            } else if let Some(module) = self.attribute_names.filter(|_| self.attributes.contains(&callee)) {
                Some((Domain::Convention(module), 0))
            } else if let Some(module) = self.metric_names
                && self.meter.is_some()
                && impl_owner(cx.tcx, callee).and_then(Ty::ty_adt_def).map(AdtDef::did) == self.meter
                && signature(cx.tcx, callee).output().ty_adt_def().is_some_and(|output| self.instruments.contains(&output.did()))
            {
                Some((Domain::Convention(module), usize::from(associated)))
            } else {
                None
            }
            && let Some(argument) = arguments.get(position)
            && let Some(text) = literal(argument)
        {
            self.restated(cx, domain, argument.hir_id, argument.span, text);
        }
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        let tcx = cx.tcx;
        if let (Some(view), Some(module)) = (self.key_view, self.attribute_names)
            && let PatKind::Expr(&PatExpr { kind: PatExprKind::Lit { lit, .. }, .. }) = pat.kind
            && let LitKind::Str(text, _) = lit.node
            && let Some((arm, Node::Arm(_))) = tcx.hir_parent_iter(pat.hir_id).find(|(_, parent)| !matches!(parent, Node::Pat(_)))
            && let Node::Expr(Expr { kind: ExprKind::Match(key, ..), .. }) = tcx.parent_hir_node(arm)
            && fn_def_id(cx, key) == Some(view)
        {
            self.restated(cx, Domain::Convention(module), pat.hir_id, pat.span, text);
        }
    }
}
