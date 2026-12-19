use core::iter;
use core::num::NonZero;

use kiddo::kd_tree::KdTree;
use kiddo::leaf_strategies::VecOfArenas;
use kiddo::{Eytzinger, QueryResultItem, SquaredEuclidean};
use nalgebra::{Matrix3, Point3, SymmetricEigen, Unit, Vector3};
use nonempty_collections::NESlice;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;

use crate::ProximityError;
use crate::errors::bounded;

// --- [MODELS] --------------------------------------------------------------------------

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
}

impl Cloud {
    pub fn new(points: &NESlice<'_, Point3<f64>>) -> Result<Self, ProximityError> {
        bounded(points)?;
        Ok(Self { tree: KdTree::new_from_source_parallel(points.as_ref(), |point, axis| point[axis], |index, _| index)? })
    }

    #[must_use]
    pub fn point_count(&self) -> usize { self.tree.size() }

    pub fn points(&self) -> impl Iterator<Item = (usize, Point3<f64>)> { self.tree.iter().map(|(index, coordinates)| (index, Point3::from(coordinates))) }

    pub fn nearest(&self, queries: &[Point3<f64>]) -> Result<Vec<QueryResultItem<Point3<f64>, usize, f64>>, ProximityError> {
        bounded(queries)?;
        Ok(queries.par_iter().map(|query| self.nearest_point(query)).collect())
    }

    pub fn neighbors(&self, queries: &[Point3<f64>], neighborhood: Neighborhood) -> Result<Vec<Vec<QueryResultItem<Point3<f64>, usize, f64>>>, ProximityError> {
        bounded(queries)?;
        Ok(queries
            .par_iter()
            .map(|query| {
                let mut neighbors = Vec::new();
                self.visit(query, neighborhood, |hit| neighbors.push(resolve(hit)));
                neighbors.sort_unstable_by(|left, right| left.distance.total_cmp(&right.distance).then(left.item.cmp(&right.item)));
                neighbors
            })
            .collect())
    }

    pub fn normals(&self, queries: &[Point3<f64>], neighborhood: Neighborhood, toward: Option<Point3<f64>>) -> Result<Vec<Option<Unit<Vector3<f64>>>>, ProximityError> {
        bounded(iter::chain(queries, &toward))?;
        Ok(queries.par_iter().map_init(Vec::new, |points, query| self.normal(query, neighborhood, toward, points)).collect())
    }

    pub(super) fn closest(&self, query: &Point3<f64>, radius: Option<PositiveFinite>) -> Option<QueryResultItem<Point3<f64>, usize, f64>> {
        let nearest = self.nearest_point(query);
        radius.is_none_or(|radius| nearest.distance <= radius.get()).then_some(nearest)
    }

    fn nearest_point(&self, query: &Point3<f64>) -> QueryResultItem<Point3<f64>, usize, f64> {
        resolve(self.tree.query(query.coords.as_ref()).nearest_one::<SquaredEuclidean<f64>>().with_points().execute())
    }

    fn visit(&self, query: &Point3<f64>, neighborhood: Neighborhood, visit: impl FnMut(QueryResultItem<[f64; 3], usize, f64>)) {
        let query = self.tree.query(query.coords.as_ref());
        match neighborhood {
            Neighborhood::Nearest { max_qty } if max_qty.get() < self.point_count() => query.nearest_n::<SquaredEuclidean<f64>>(max_qty).with_points().unsorted().execute().into_iter().for_each(visit),
            Neighborhood::NearestWithin { max_qty, radius } if max_qty.get() < self.point_count() =>
                query.nearest_n::<SquaredEuclidean<f64>>(max_qty).within::<SquaredEuclidean<f64>>(radius.get().powi(2)).with_points().unsorted().execute().into_iter().for_each(visit),
            Neighborhood::Within { radius } | Neighborhood::NearestWithin { radius, .. } => query.within::<SquaredEuclidean<f64>>(radius.get().powi(2)).with_points().unsorted().visit(visit),
            Neighborhood::Nearest { .. } => query.within::<SquaredEuclidean<f64>>(f64::INFINITY).with_points().unsorted().visit(visit),
        }
    }

    pub(super) fn normal(&self, query: &Point3<f64>, neighborhood: Neighborhood, toward: Option<Point3<f64>>, points: &mut Vec<Point3<f64>>) -> Option<Unit<Vector3<f64>>> {
        points.clear();
        self.visit(query, neighborhood, |hit| points.push(Point3::from(hit.point)));
        let anchor = match points {
            [anchor, _, _, ..] => Some(*anchor),
            _ => None,
        }?;
        let offsets = points.iter().map(|point| point - anchor);
        let scale = offsets.clone().map(|offset| offset.amax()).fold(0.0, f64::max);
        let offsets = (scale > 0.0).then(|| offsets.map(|offset| offset / scale))?;
        let centroid = offsets.clone().sum::<Vector3<f64>>() / points.len() as f64;
        let covariance = offsets.map(|offset| offset - centroid).map(|offset| offset * offset.transpose()).sum::<Matrix3<f64>>();
        let SymmetricEigen { eigenvectors, eigenvalues } = covariance.symmetric_eigen();
        let mut axes = [0, 1, 2];
        axes.sort_unstable_by(|&left, &right| eigenvalues[left].total_cmp(&eigenvalues[right]));
        let [lowest, middle, highest] = axes;
        let normal = (eigenvalues[middle] > eigenvalues[highest] * f64::EPSILON * covariance.nrows() as f64).then(|| Unit::new_normalize(eigenvectors.column(lowest).into_owned()))?;
        Some(match toward {
            Some(toward) if (toward - anchor - centroid * scale).dot(&normal) < 0.0 => -normal,
            _ => normal,
        })
    }
}

fn resolve(QueryResultItem { point, item, distance }: QueryResultItem<[f64; 3], usize, f64>) -> QueryResultItem<Point3<f64>, usize, f64> {
    QueryResultItem { point: Point3::from(point), item, distance: distance.sqrt() }
}
