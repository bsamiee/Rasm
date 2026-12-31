use core::panic::Location;

use nonempty_collections::NEVec;
use rasm_bcf::BcfError;
use rasm_drawing::PositiveLengthError;
use typed_floats::InvalidNumber;
use zip::result::ZipError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Bcf(BcfError),
    #[display("multiple BCF errors: {_0:?}")]
    BcfMany(#[error(not(source))] NEVec<BcfError>),

    Length(PositiveLengthError),
    Time(jiff::Error),
    Zip(ZipError),
    Io(std::io::Error),
    Number(InvalidNumber),

    #[display("invalid image bytes: {_0:?}")]
    Image(#[error(not(source))] Box<[u8]>),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
