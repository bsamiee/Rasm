use core::cell::Cell;
use core::iter;
use core::num::NonZero;

use kiddo::kd_tree::{KdTree, QueryScratch};
use kiddo::leaf_strategies::VecOfArenas;
use kiddo::{Eytzinger, QueryResultItem, SquaredEuclidean};
use nalgebra::{Matrix3, Point3, SymmetricEigen, Unit, Vector3};
use nonempty_collections::NESlice;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;

use crate::ProximityError;
use crate::errors::bounded;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Neighborhood {
    Nearest { max_qty: NonZero<usize> },
    Within { radius: PositiveFinite },
    NearestWithin { max_qty: NonZero<usize>, radius: PositiveFinite },
}

#[derive(derive_more::Debug)]
pub struct Cloud {
    #[debug(skip)]
    tree: KdTree<f64, usize, Eytzinger, VecOfArenas<f64, usize, 3, 32>, 3, 32>,
    #[debug(skip)]
    points: Box<[Point3<f64>]>,
}

impl Cloud {
    pub fn new(points: &NESlice<'_, Point3<f64>>) -> Result<Self, ProximityError> {
        bounded(points)?;
        let points = points.as_ref();
        Ok(Self { tree: KdTree::new_from_source_parallel(points, |point, axis| point[axis], |index, _| index)?, points: points.into() })
    }

    #[must_use]
    pub fn point_count(&self) -> usize { self.tree.size() }

    pub fn points(&self) -> impl Iterator<Item = (usize, Point3<f64>)> { self.tree.iter().map(|(index, coordinates)| (index, Point3::from(coordinates))) }

    // --- [NEAREST_NEIGHBORS]

    pub fn nearest(&self, queries: &[Point3<f64>]) -> Result<Vec<QueryResultItem<Point3<f64>, usize, f64>>, ProximityError> {
        bounded(queries)?;
        Ok(queries.par_iter().map_init(QueryScratch::default, |scratch, query| self.resolve(self.nearest_index(query, scratch))).collect())
    }

    pub(super) fn closest(&self, query: &Point3<f64>, radius: Option<PositiveFinite>, scratch: &mut QueryScratch<Eytzinger, f64, 3>) -> Option<QueryResultItem<Point3<f64>, usize, f64>> {
        let nearest = self.nearest_index(query, scratch);
        radius.is_none_or(|radius| nearest.distance <= radius.get().powi(2)).then(|| self.resolve(nearest))
    }

    fn nearest_index(&self, query: &Point3<f64>, scratch: &mut QueryScratch<Eytzinger, f64, 3>) -> QueryResultItem<(), usize, f64> {
        self.tree.query(query.coords.as_ref()).nearest_one::<SquaredEuclidean<f64>>().with_scratch(scratch).execute()
    }

    // --- [NEIGHBORHOODS]

    pub fn neighbors(&self, queries: &[Point3<f64>], neighborhood: Neighborhood) -> Result<Vec<Vec<QueryResultItem<Point3<f64>, usize, f64>>>, ProximityError> {
        bounded(queries)?;
        Ok(queries
            .par_iter()
            .map_init(QueryScratch::default, |scratch, query| {
                let mut neighbors = Vec::new();
                self.visit(query, neighborhood, scratch, |hit| neighbors.push(self.resolve(hit)));
                neighbors.sort_unstable_by(|left, right| left.distance.total_cmp(&right.distance).then(left.item.cmp(&right.item)));
                neighbors
            })
            .collect())
    }

    pub fn normals(&self, queries: &[Point3<f64>], neighborhood: Neighborhood, toward: Option<Point3<f64>>) -> Result<Vec<Option<Unit<Vector3<f64>>>>, ProximityError> {
        bounded(iter::chain(queries, &toward))?;
        Ok(queries.par_iter().map_init(QueryScratch::default, |scratch, query| self.normal(query, neighborhood, toward, scratch)).collect())
    }

    pub(super) fn normal(&self, query: &Point3<f64>, neighborhood: Neighborhood, toward: Option<Point3<f64>>, scratch: &mut QueryScratch<Eytzinger, f64, 3>) -> Option<Unit<Vector3<f64>>> {
        let moments = Cell::new(None::<(Point3<f64>, usize, f64, Vector3<f64>, Matrix3<f64>)>);
        self.visit(query, neighborhood, scratch, |hit| {
            let point = self.points[hit.item];
            moments.set(Some(match moments.get() {
                None => (point, 1_usize, f64::MIN_POSITIVE, Vector3::zeros(), Matrix3::zeros()),
                Some((anchor, count, scale, mean, scatter)) => {
                    let offset = point - anchor;
                    let next_scale = scale.max(offset.amax());
                    let ratio = scale / next_scale;
                    let mean = mean * ratio;
                    let delta = offset / next_scale - mean;
                    let next_count = count + 1;
                    let fraction = (next_count as f64).recip();
                    (anchor, next_count, next_scale, mean + delta * fraction, scatter * ratio.powi(2) + delta * delta.transpose() * (1.0 - fraction))
                }
            }));
        });

        let (anchor, _, scale, mean, scatter) = moments.into_inner().filter(|&(_, count, ..)| count >= 3)?;
        let SymmetricEigen { eigenvectors, eigenvalues } = scatter.try_symmetric_eigen(f64::EPSILON, 64)?;
        let mut axes = [0, 1, 2];
        axes.sort_unstable_by(|&left, &right| eigenvalues[left].total_cmp(&eigenvalues[right]));
        let [lowest, middle, highest] = axes;
        let normal = (eigenvalues[middle] > eigenvalues[highest] * f64::EPSILON * scatter.nrows() as f64).then(|| Unit::new_normalize(eigenvectors.column(lowest).into_owned()))?;

        Some(match toward {
            Some(toward) if (toward - anchor - mean * scale).dot(&normal) < 0.0 => -normal,
            _ => normal,
        })
    }

    fn visit(&self, query: &Point3<f64>, neighborhood: Neighborhood, scratch: &mut QueryScratch<Eytzinger, f64, 3>, visit: impl FnMut(QueryResultItem<(), usize, f64>)) {
        let query = self.tree.query(query.coords.as_ref());
        let (max_qty, radius) = match neighborhood {
            Neighborhood::Nearest { max_qty } => (Some(max_qty), f64::INFINITY),
            Neighborhood::Within { radius } => (None, radius.get().powi(2)),
            Neighborhood::NearestWithin { max_qty, radius } => (Some(max_qty), radius.get().powi(2)),
        };
        match max_qty {
            Some(max_qty) if max_qty.get() < self.point_count() =>
                query.nearest_n::<SquaredEuclidean<f64>>(max_qty).within::<SquaredEuclidean<f64>>(radius).unsorted().with_scratch(scratch).execute().into_iter().for_each(visit),
            Some(_) | None => query.within::<SquaredEuclidean<f64>>(radius).unsorted().with_scratch(scratch).visit(visit),
        }
    }

    fn resolve(&self, QueryResultItem { item, distance, .. }: QueryResultItem<(), usize, f64>) -> QueryResultItem<Point3<f64>, usize, f64> {
        QueryResultItem { point: self.points[item], item, distance: distance.sqrt() }
    }
}
