use core::cell::LazyCell;
use std::rc::Rc;

use cargo_metadata::Metadata;
use clippy_utils::macros::FormatArgsStorage;
use rustc_attr_ir::RustcVersion;
use rustc_data_structures::unord::UnordSet;
use rustc_lint::{Lint, LintId};

use crate::duplication::equivalence::Bodies;
use crate::renderings::Renderings;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Shared<'tcx> {
    pub(crate) skippable: &'tcx UnordSet<LintId>,
    pub(crate) msrv: Option<RustcVersion>,

    pub(crate) format_args: FormatArgsStorage,
    pub(crate) renderings: Renderings,
    pub(crate) bodies: Rc<Bodies<'tcx>>,
    pub(crate) metadata: Rc<LazyCell<cargo_metadata::Result<Metadata>>>,
}

impl Shared<'_> {
    pub(crate) fn active(&self, lint: &'static Lint) -> bool { !self.skippable.contains(&LintId::of(lint)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [RULE_PASSES]

macro_rules! lint {
    (= $value:expr) => { $value };
    (=) => { ::core::default::Default::default() };
    (@ $context:lifetime [$($life:tt)*] |$tcx:pat_param, $shared:pat_param| { $($prelude:tt)* } { $($field:ident: $held:ty $(= $value:expr)?),+ $(,)? }) => {
        pub(crate) struct Pass $($life)* { $($field: $held),+ }
        impl $($life)* Pass $($life)* {
            pub(crate) fn new($tcx: ::rustc_middle::ty::TyCtxt<$context>, $shared: &$crate::passes::Shared<$context>) -> Self { $($prelude)* Self { $($field: lint!(= $($value)?)),+ } }
        }
    };
    (|$tcx:pat_param, $shared:pat_param| $({ $($prelude:tt)+ })? Pass<$life:lifetime> { $($state:tt)+ }; $($lints:tt)+) => {
        lint!(Pass<'_>; $($lints)+);
        lint!(@ $life [<$life>] |$tcx, $shared| { $($($prelude)+)? } { $($state)+ });
    };
    (|$tcx:pat_param, $shared:pat_param| $({ $($prelude:tt)+ })? Pass { $($state:tt)+ }; $($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        lint!(@ '_ [] |$tcx, $shared| { $($($prelude)+)? } { $($state)+ });
    };
    ($pass:ty; $($visibility:vis $lint:ident: $description:literal),+ $(,)?) => {
        $(::rustc_lint::declare_lint! { $visibility $lint, Warn, $description, })+
        ::rustc_lint::impl_lint_pass!($pass => [$($lint),+]);
        pub(crate) static LINTS: ::std::sync::LazyLock<::rustc_lint::LintVec> = ::std::sync::LazyLock::new(<$pass>::lint_vec);
    };
    ($($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        pub(crate) struct Pass;
        impl Pass { pub(crate) const fn new(_: ::rustc_middle::ty::TyCtxt<'_>, _: &$crate::passes::Shared<'_>) -> Self { Self } }
    };
}

// --- [COMBINED_PASS]

macro_rules! callbacks {
    ($rules:tt, [$(fn $name:ident($($arg:ident: $ty:ty),*);)*]) => {
        $(fn $name(&mut self, cx: &::rustc_lint::LateContext<'tcx> $(, $arg: $ty)*) {
            callbacks!(@ $rules, self, |pass| ::rustc_lint::LateLintPass::$name(pass, cx $(, $arg)*));
        })*
    };
    (@ [$($rule:ident),+ $(,)?], $this:ident, $call:expr) => {
        $($this.$rule.iter_mut().for_each($call);)+
    };
}

macro_rules! catalog {
    ($($domain:ident { $($rule:ident $(<$lt:lifetime>)?),+ $(,)? })+) => {
        pub(crate) static LINTS: ::std::sync::LazyLock<::rustc_lint::LintVec> =
            ::std::sync::LazyLock::new(|| [$($(&*crate::$domain::$rule::LINTS,)+)+].into_iter().flatten().copied().collect());

        pub(crate) struct Passes<'tcx> {
            $($($rule: Option<crate::$domain::$rule::Pass$(<$lt>)?>,)+)+
        }

        impl<'tcx> Passes<'tcx> {
            pub(crate) fn new(tcx: ::rustc_middle::ty::TyCtxt<'tcx>, shared: &Shared<'tcx>) -> Self {
                Self { $($($rule: ::rustc_lint::is_lint_pass_required(shared.skippable, &crate::$domain::$rule::LINTS).then(|| crate::$domain::$rule::Pass::new(tcx, shared)),)+)+ }
            }
        }

        impl ::rustc_lint::LintPass for Passes<'_> {
            fn name(&self) -> &'static str { stringify!(Passes) }
            fn get_lints(&self) -> ::rustc_lint::LintVec { (*LINTS).clone() }
        }

        impl<'tcx> ::rustc_lint::LateLintPass<'tcx> for Passes<'tcx> {
            ::rustc_lint::late_lint_methods!(callbacks, [$($($rule,)+)+]);
        }
    };
}

catalog! {
    concurrency { blocking_call_in_async, detached_task, effect_in_rcu, short_circuited_join, unending_join }
    duplication { duplicate_body<'tcx>, trait_constants<'tcx>, duplicate_type<'tcx> }
    errors {
        debug_main_error,
        decode_without_path,
        discarded_error,
        discarded_error_source,
        error_field_without_sources,
        manual_error_impl,
        partition_by_result,
        redundant_error_conversion,
        source_in_error_message,
        stringified_error<'tcx>,
        untyped_error<'tcx>,
    }
    expressions {
        integer_arithmetic,
        assertions,
        explicit_iter_chain_zip,
        let_discard,
        needless_conversion_for_trait,
        nested_logic,
        qualified_clone,
        redundant_clone_in_closure<'tcx>,
        statement_control_flow,
    }
    interior_mutability { interior_mutable_static<'tcx>, needless_cell }
    items { imports, modules }
    macros { formatting, renamed_function_params_in_macro, restriction_in_macro }
    manual {
        manual_anonymous_impl<'tcx>,
        manual_argument_parsing,
        manual_default_field_values,
        manual_drop_guard,
        manual_partition,
        manual_slice_as_array,
        manual_type_changing_struct_update,
        manual_upcast,
        rewrites,
    }
    patterns { manual_deref_pattern, matching, undestructured_closure_parameter, wildcard_workspace_enum_match_arm }
    representation {
        fallback,
        formatted_tracing_value,
        manual_reference_impl,
        manual_variant_array,
        needless_reference_field,
        needless_struct,
        option_field_pairs,
        restated_constant,
        single_impl_trait,
        stringified_uuid,
        stringly_typed_value,
        type_alias,
        untyped_json_access,
        variant_constant_functions,
    }
}
