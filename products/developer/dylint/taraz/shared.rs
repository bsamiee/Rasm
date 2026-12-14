use std::env::{self, VarError};

use cargo_metadata::semver::Comparator;
use clippy_utils::macros::FormatArgsStorage;
use rustc_attr_ir::RustcVersion;
use rustc_session::Session;
use rustc_span::Symbol;

use crate::Renderings;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
pub(crate) struct Shared {
    pub(crate) msrv: Option<RustcVersion>,
    pub(crate) format_args: FormatArgsStorage,
    pub(crate) renderings: Renderings,
}

impl Shared {
    pub(crate) fn new(session: &Session) -> Self {
        #[expect(clippy::disallowed_methods, reason = "rustc writes dep-info before a lint pass reads `TyCtxt::env_var_os`, so registration records it, as `dylint_linting` records `DYLINT_TOML`")]
        let tracked = |variable: &str| {
            let value = match env::var(variable) {
                Ok(value) => Some(Symbol::intern(&value)),
                Err(VarError::NotPresent) => None,
                Err(VarError::NotUnicode(value)) => {
                    session.dcx().err(format!("`{variable}` holds `{}`, which is not UTF-8, so Cargo cannot track it", value.display()));
                    None
                }
            };
            session.env_depinfo.lock().insert((Symbol::intern(variable), value));
            value
        };
        tracked("CARGO_PKG_NAME").into_iter().for_each(|package| _ = tracked(&format!("{}_MODULE_FILES_{}", env!("CARGO_CRATE_NAME").to_uppercase(), package.as_str().replace('-', "_"))));
        let msrv = tracked("CARGO_PKG_RUST_VERSION").filter(|stated| !stated.is_empty()).and_then(|stated| {
            let comparator = stated.as_str().parse::<Comparator>().inspect_err(|error| _ = session.dcx().err(format!("could not read Cargo's declared Rust version `{stated}`: {error}"))).ok()?;
            Some(RustcVersion {
                major: comparator.major.try_into().ok()?,
                minor: comparator.minor.unwrap_or_default().try_into().ok()?,
                patch: comparator.patch.unwrap_or_default().try_into().ok()?,
            })
        });
        Self { msrv, format_args: FormatArgsStorage::default(), renderings: Renderings::default() }
    }
}
