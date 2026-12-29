use core::fmt;

use itertools::Itertools as _;
use nalgebra::Point2;
use nonempty_collections::NEVec;
use spade::InsertionError;
use static_aabb2d_index::StaticAABB2DIndexBuildError;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum Defect {
    #[error("non-finite at vertex {vertex}")]
    NonFinite { vertex: usize },
    #[error("collapsed")]
    Collapsed,
    #[error("self-intersecting at {} points, first at {}", points.len(), points.first())]
    SelfIntersecting { points: NEVec<Point2<f64>> },

    #[error("outside its exterior")]
    Unenclosed,
    #[error("overlapping")]
    Overlapping,
}

#[derive(Debug, thiserror::Error)]
pub enum PlanarError {
    #[error("polyline is {defect}")]
    Invalid { defect: Defect },
    #[error("{}", rings.iter().map(|([polygon, ring], defect)| fmt::from_fn(move |formatter| write!(formatter, "ring {ring} of polygon {polygon} is {defect}"))).format(", "))]
    Region { rings: NEVec<([usize; 2], Defect)> },
    #[error("{}", loops.iter().map(|(index, defect)| fmt::from_fn(move |formatter| write!(formatter, "output loop {index} is {defect}"))).format(", "))]
    Output { loops: NEVec<(usize, Defect)> },

    #[error("arcs cannot be flattened within {tolerance}")]
    Flattening { tolerance: StrictlyPositiveFinite },

    #[error("offset loop indexing failed")]
    OffsetIndex {
        #[from]
        source: StaticAABB2DIndexBuildError,
    },

    #[error("{} constraint segments cross another, first from {} to {}", .segments.len(), .segments.first()[0], .segments.first()[1])]
    Crossing { segments: NEVec<[Point2<f64>; 2]> },
    #[error("{}", sites.iter().map(|(site, source)| fmt::from_fn(move |formatter| write!(formatter, "site {site} is refused as {source}"))).format(", "))]
    Insertion { sites: NEVec<(usize, InsertionError)> },
    #[error("triangulation refused positions")]
    Extent {
        #[from]
        source: InsertionError,
    },
}
