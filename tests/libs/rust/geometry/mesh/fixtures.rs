use nalgebra::{Affine3, Point2, Translation3};
use rasm_mesh::{Extrusion, MeshError, Solid, TaperError, transform};
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(super) enum Missing {
    BoxSolid,
    ShiftedBox,
    TransformedUnion,
    Union,
    PostTransformed,
    Box,
    Tapered,
    CoarseTwist,
    FineTwist,
    Downward,
    Torus,
    PointHull,
    SolidHull,
    OutwardTetrahedron,
    RepairedTetrahedron,
    RepairedCrossingShells,
    Unit,
    Scaled,
    TaggedTetrahedron,
    OriginalId,
    Refined,
    Simplified,
    InteriorFaceVertex,
    Reduced,
    ReducedOctahedron,
    BehindTrim,
    MidTrim,
    CapId,
    PositiveTrim,
    NegativeTrim,
    SplitPair,
    HollowBox,
    SurfaceOfRevolution,
    Matryoshka,
    Divisions,
    Length,
    SmoothCube,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(super) enum Failure {
    #[error(transparent)]
    Mesh(#[from] MeshError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Taper(#[from] TaperError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn rect_profile(width: f64, depth: f64) -> [Point2<f64>; 4] { [Point2::new(0.0, 0.0), Point2::new(width, 0.0), Point2::new(width, depth), Point2::new(0.0, depth)] }

pub(super) fn make_box(min_x: f64, min_y: f64, min_z: f64, width: f64, depth: f64, height: f64) -> Result<Solid, Failure> {
    let base = Solid::extrude([rect_profile(width, depth)], height, Extrusion { .. }, None)?.ok_or(Failure::Missing(Missing::BoxSolid))?;
    let shifted = Affine3::from_matrix_unchecked(Translation3::new(min_x, min_y, min_z).to_homogeneous());
    transform(&base, &shifted, None)?.ok_or(Failure::Missing(Missing::ShiftedBox))
}
