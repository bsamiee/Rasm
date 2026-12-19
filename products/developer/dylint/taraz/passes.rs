use std::rc::Rc;

use clippy_utils::macros::FormatArgsStorage;
use rustc_attr_ir::RustcVersion;
use rustc_data_structures::unord::UnordSet;
use rustc_lint::{Lint, LintId};

use crate::duplication::Bodies;
use crate::renderings::Renderings;

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Shared<'tcx> {
    pub(crate) skippable: &'tcx UnordSet<LintId>,
    pub(crate) msrv: Option<RustcVersion>,
    pub(crate) format_args: FormatArgsStorage,
    pub(crate) renderings: Renderings,
    pub(crate) bodies: Rc<Bodies<'tcx>>,
}

impl Shared<'_> {
    pub(crate) fn active(&self, lint: &'static Lint) -> bool { !self.skippable.contains(&LintId::of(lint)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

macro_rules! lint {
    (= $value:expr) => { $value };
    (=) => { ::core::default::Default::default() };
    (@ $context:lifetime [$($life:tt)*] |$tcx:pat_param, $shared:pat_param| { $($prelude:tt)* } { $($field:ident: $held:ty $(= $value:expr)?),+ $(,)? }) => {
        pub(super) struct Pass $($life)* { $($field: $held),+ }
        impl $($life)* Pass $($life)* {
            pub(super) fn new($tcx: ::rustc_middle::ty::TyCtxt<$context>, $shared: &$crate::passes::Shared<$context>) -> Self { $($prelude)* Self { $($field: lint!(= $($value)?)),+ } }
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
        $(::rustc_lint::declare_lint! { $visibility $lint, Warn, $description })+
        ::rustc_lint::impl_lint_pass!($pass => [$($lint),+]);
        pub(super) static LINTS: ::std::sync::LazyLock<::rustc_lint::LintVec> = ::std::sync::LazyLock::new(<$pass>::lint_vec);
    };
    ($($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        pub(super) struct Pass;
        impl Pass { pub(super) const fn new(_: ::rustc_middle::ty::TyCtxt<'_>, _: &$crate::passes::Shared<'_>) -> Self { Self } }
    };
}

macro_rules! callbacks {
    ($rules:tt, [$(fn $name:ident($($arg:ident: $ty:ty),*);)*]) => {
        $(fn $name(&mut self, cx: &::rustc_lint::LateContext<'tcx> $(, $arg: $ty)*) {
            callbacks!(@ $rules, self, |pass| ::rustc_lint::LateLintPass::$name(pass, cx $(, $arg)*));
        })*
    };
    (@ [$($rule:ident),+], $this:ident, $call:expr) => {
        $($this.$rule.iter_mut().for_each($call);)+
    };
}

macro_rules! combined_pass {
    (@ $visibility:vis $combined:ident $(<$lt:lifetime>)?, $context:lifetime, $lint_pass:ty; $($field:ident: $pass:ty),+ $(,)?) => {
        $visibility static LINTS: ::std::sync::LazyLock<::rustc_lint::LintVec> =
            ::std::sync::LazyLock::new(|| [$(&*$field::LINTS),+].into_iter().flatten().copied().collect());

        $visibility struct $combined$(<$lt>)? {
            $($field: Option<$pass>,)+
        }

        impl$(<$lt>)? $combined$(<$lt>)? {
            $visibility fn new(tcx: ::rustc_middle::ty::TyCtxt<$context>, shared: &$crate::passes::Shared<$context>) -> Self {
                Self { $($field: ::rustc_lint::is_lint_pass_required(shared.skippable, &$field::LINTS).then(|| <$pass>::new(tcx, shared)),)+ }
            }
        }

        impl ::rustc_lint::LintPass for $lint_pass {
            fn name(&self) -> &'static str { stringify!($combined) }
            fn get_lints(&self) -> ::rustc_lint::LintVec { (*LINTS).clone() }
        }

        impl<'tcx> ::rustc_lint::LateLintPass<'tcx> for $combined$(<$lt>)? {
            ::rustc_lint::late_lint_methods!(callbacks, [$($field),+]);
        }
    };
    ($visibility:vis $combined:ident<$lt:lifetime>; $($fields:tt)+) => {
        combined_pass!(@ $visibility $combined<$lt>, $lt, $combined<'_>; $($fields)+);
    };
    ($visibility:vis $combined:ident; $($fields:tt)+) => {
        combined_pass!(@ $visibility $combined, '_, $combined; $($fields)+);
    };
}

macro_rules! rules {
    ($combined:ident $(<$lt:lifetime>)?; $($rule:ident $(<$borrow:lifetime>)?),+ $(,)?) => {
        combined_pass!(pub(super) $combined$(<$lt>)?; $($rule: $rule::Pass$(<$borrow>)?),+);
    };
}

macro_rules! driver {
    ($($group:ident $(<$lt:lifetime>)?),+ $(,)?) => {
        combined_pass!(Passes<'tcx>; $($group: $group::Passes$(<$lt>)?),+);
    };
}
