use core::cmp::Reverse;

use enum_map::EnumMap;
use itertools::Itertools as _;
use kurbo::{Line, PathEl, PathSeg, Point};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::{Class, Edge, EdgeKind, Element, Linetype, Path, Pen, cleanup};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::visibility::{Lines, Piece};
use crate::{Operation, View, ViewsError};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn edges(view: &View) -> Result<Vec<Edge>, NEVec<ViewsError>> {
    let Lines { vertices, pieces } = &view.lines;
    let key = |point: Point| [point.x.to_bits(), point.y.to_bits()];
    pieces
        .iter()
        .filter_map(|&Piece { ends: [start, end], depths: [head, tail], kind, visibility }| Some((Class { kind: kind?, visibility }, (Line::new(vertices[start], vertices[end]), head.min(tail)))))
        .sorted_by_key(|&(class, _)| class)
        .chunk_by(|&(class, _)| class)
        .into_iter()
        .map(|(class, group)| (class, group.map(|(_, piece)| piece).collect::<Vec<_>>()))
        .collect::<Vec<_>>()
        .into_par_iter()
        .flat_map_iter(move |(class, group)| {
            let ends = group.iter().flat_map(|&(Line { p0, p1 }, least)| [(key(p1), (p0, least)), (key(p0), (p1, least))]).into_group_map();
            let depth = move |from: Point, to: Point| {
                ends.get(&key(to))?
                    .iter()
                    .min_by(|(left, left_least), (right, right_least)| left.distance_squared(from).total_cmp(&right.distance_squared(from)).then(left_least.total_cmp(right_least)))
                    .map(|&(_, least)| least)
            };
            cleanup::chain(group.into_iter().map(|(line, _)| PathSeg::Line(line)), view.tolerance).into_iter().filter_map(move |run| {
                let nearest = run.elements().iter().filter_map(PathEl::end_point).array_windows().filter_map(|[from, to]| depth(from, to)).min_by(f64::total_cmp)?;
                Some(Path::try_new(run).map(|path| Edge { path, class, depth: nearest }).map_err(|source| ViewsError::Path { class, source }))
            })
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

pub fn strokes(edges: impl IntoIterator<Item = Edge>, styles: &EnumMap<Class, (Pen, Option<Linetype>)>, tolerance: StrictlyPositiveFinite) -> Result<Vec<Element>, NEVec<ViewsError>> {
    let priority = |class: Class| {
        (
            class.visibility,
            Reverse(match class.kind {
                EdgeKind::Cut => 3,
                EdgeKind::Silhouette => 2,
                EdgeKind::Boundary => 1,
                EdgeKind::Crease => 0,
            }),
        )
    };
    let ranked = edges
        .into_iter()
        .sorted_by_key(|edge| priority(edge.class))
        .map(|Edge { path, class, .. }| {
            let (pen, linetype) = &styles[class];
            Element::Stroke { path, pen: pen.clone(), linetype: linetype.clone() }
        })
        .collect();
    cleanup::coincident(ranked, |_| (), tolerance)
        .map(|kept| kept.into_iter().rev().collect())
        .map_err(|errors| errors.into_nonempty_iter().map(|source| ViewsError::Linework { operation: Operation::Cleanup, source }).collect())
}
