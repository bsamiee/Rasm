use core::panic::Location;

use petgraph::graph::{EdgeIndex, NodeIndex};
use rasm_graphs::dependencies::DependencyError;
use rasm_graphs::layout::DrawingError;
use rasm_graphs::networks::NetworkError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(crate) enum Failure {
    Dependency(DependencyError),
    Network(NetworkError<NodeIndex, EdgeIndex>),
    Layout(DrawingError),
    Float(InvalidNumber),
    Utf8(std::string::FromUtf8Error),
    Xml(roxmltree::Error),
    Parse(core::num::ParseFloatError),
    Svg(kurbo::SvgParseError),

    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
