use core::fmt::{self, Display, Formatter};

use rustc_attr_ir::{RustcVersion, StableSince};
use rustc_attr_parsing::parse_version;
use rustc_errors::Applicability;
use rustc_feature::{ACCEPTED_LANG_FEATURES, UNSTABLE_LANG_FEATURES};
use rustc_hir::def_id::DefId;
use rustc_middle::middle::stability::EvalResult;
use rustc_middle::ty::TyCtxt;
use rustc_span::{DUMMY_SP, Symbol};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
pub(crate) enum Gate {
    Open,
    Feature(Symbol),
    Closed,
}

impl Gate {
    pub(crate) fn item(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>, item: Option<DefId>) -> Self {
        item.map_or(Self::Closed, |item| match tcx.eval_stability(item, None, DUMMY_SP, None) {
            EvalResult::Allow => tcx.lookup_stability(item).and_then(|stability| stability.stable_since()).map_or(Self::Open, |since| Self::released(msrv, since)),
            EvalResult::Deny { feature, .. } => Self::unstable(tcx, msrv, feature),
            EvalResult::Unmarked => Self::Closed,
        })
    }

    pub(crate) fn language(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>, feature: Symbol) -> Self {
        match ACCEPTED_LANG_FEATURES.iter().find(|known| known.name == feature) {
            Some(known) => parse_version(Symbol::intern(known.since)).map_or(Self::Closed, |since| Self::released(msrv, StableSince::Version(since))),
            None if tcx.features().enabled(feature) => Self::Open,
            None if UNSTABLE_LANG_FEATURES.iter().any(|known| known.name == feature) => Self::unstable(tcx, msrv, feature),
            None => Self::Closed,
        }
    }

    pub(crate) fn released(msrv: Option<RustcVersion>, since: StableSince) -> Self {
        match since {
            StableSince::Version(release) if msrv.is_none_or(|minimum| minimum >= release) => Self::Open,
            StableSince::Current if msrv.is_none_or(|minimum| minimum >= RustcVersion::CURRENT) => Self::Open,
            _ => Self::Closed,
        }
    }

    pub(crate) fn unstable(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>, feature: Symbol) -> Self {
        if msrv.is_none()
            && tcx.sess.unstable_features.is_nightly_build()
            && tcx.sess.opts.unstable_opts.allow_features.as_ref().is_none_or(|allowed| allowed.iter().any(|name| name == feature.as_str()))
        {
            Self::Feature(feature)
        } else {
            Self::Closed
        }
    }

    pub(crate) const fn open(self) -> bool { !matches!(self, Self::Closed) }

    pub(crate) const fn applicability(self) -> Applicability {
        match self {
            Self::Open => Applicability::MachineApplicable,
            Self::Feature(_) | Self::Closed => Applicability::MaybeIncorrect,
        }
    }
}

impl Display for Gate {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        match self {
            Self::Feature(feature) => write!(f, " under `#![feature({feature})]`"),
            Self::Open | Self::Closed => Ok(()),
        }
    }
}
