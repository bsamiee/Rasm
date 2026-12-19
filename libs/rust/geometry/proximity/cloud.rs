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
    #[debug(skip)]
    points: Box<[Point3<f64>]>,
}

impl Cloud {
    pub fn new(points: &NESlice<'_, Point3<f64>>) -> Result<Self, ProximityError> {
        crate::bounded(points)?;
        Ok(Self { tree: KdTree::new_from_slice_parallel(bytemuck::cast_slice(points.as_ref()))?, points: points.as_ref().into() })
    }

    #[must_use]
    pub fn point_count(&self) -> usize { self.points.len() }

    pub fn points(&self) -> impl Iterator<Item = (usize, Point3<f64>)> { self.tree.iter().map(|(index, coordinates)| (index, Point3::from(coordinates))) }

    pub fn nearest(&self, queries: &[Point3<f64>]) -> Result<Vec<QueryResultItem<Point3<f64>, usize, f64>>, ProximityError> {
        crate::bounded(queries)?;
        Ok(queries.par_iter().map(|query| self.resolve(self.nearest_index(query))).collect())
    }

    pub fn neighbors(&self, queries: &[Point3<f64>], neighborhood: Neighborhood) -> Result<Vec<Vec<QueryResultItem<Point3<f64>, usize, f64>>>, ProximityError> {
        crate::bounded(queries)?;
        Ok(queries.par_iter().map(|query| self.search(query, neighborhood).into_iter().map(|neighbor| self.resolve(neighbor)).collect()).collect())
    }

    pub fn normals(&self, queries: &[Point3<f64>], neighborhood: Neighborhood, toward: Option<Point3<f64>>) -> Result<Vec<Option<Unit<Vector3<f64>>>>, ProximityError> {
        crate::bounded(iter::chain(queries, &toward))?;
        Ok(queries.par_iter().map(|query| self.normal(query, neighborhood, toward)).collect())
    }

    pub(crate) fn closest(&self, query: &Point3<f64>, radius: Option<PositiveFinite>) -> Option<QueryResultItem<Point3<f64>, usize, f64>> {
        let nearest = self.nearest_index(query);
        radius.is_none_or(|radius| nearest.distance <= radius.get().powi(2)).then(|| self.resolve(nearest))
    }

    fn nearest_index(&self, query: &Point3<f64>) -> QueryResultItem<(), usize, f64> { self.tree.query(query.coords.as_ref()).nearest_one::<SquaredEuclidean<f64>>().execute() }

    fn search(&self, query: &Point3<f64>, neighborhood: Neighborhood) -> Vec<QueryResultItem<(), usize, f64>> {
        let query = self.tree.query(query.coords.as_ref());
        match neighborhood {
            Neighborhood::Nearest { max_qty } if max_qty.get() < self.points.len() => query.nearest_n::<SquaredEuclidean<f64>>(max_qty).execute(),
            Neighborhood::NearestWithin { max_qty, radius } if max_qty.get() < self.points.len() =>
                query.nearest_n::<SquaredEuclidean<f64>>(max_qty).within::<SquaredEuclidean<f64>>(radius.get().powi(2)).execute(),
            Neighborhood::Within { radius } | Neighborhood::NearestWithin { radius, .. } => query.within::<SquaredEuclidean<f64>>(radius.get().powi(2)).execute(),
            Neighborhood::Nearest { .. } => query.within::<SquaredEuclidean<f64>>(f64::INFINITY).execute(),
        }
    }

    fn resolve(&self, QueryResultItem { item, distance, .. }: QueryResultItem<(), usize, f64>) -> QueryResultItem<Point3<f64>, usize, f64> {
        QueryResultItem { point: self.points[item], item, distance: distance.sqrt() }
    }

    pub(crate) fn normal(&self, query: &Point3<f64>, neighborhood: Neighborhood, toward: Option<Point3<f64>>) -> Option<Unit<Vector3<f64>>> {
        let group = self.search(query, neighborhood);
        let anchor = (group.len() >= 3).then(|| self.points[group[0].item])?;
        let offsets = group.iter().map(|neighbor| self.points[neighbor.item] - anchor);
        let scale = offsets.clone().map(|offset| offset.amax()).fold(0.0, f64::max);
        let offsets = (scale > 0.0).then(|| offsets.map(|offset| offset / scale))?;
        let centroid = offsets.clone().sum::<Vector3<f64>>() / group.len() as f64;
        let covariance = offsets.map(|offset| offset - centroid).map(|offset| offset * offset.transpose()).sum::<Matrix3<f64>>();
        let SymmetricEigen { eigenvectors, eigenvalues } = covariance.symmetric_eigen();
        let mut axes = [0, 1, 2];
        axes.sort_unstable_by(|&left, &right| eigenvalues[left].total_cmp(&eigenvalues[right]));
        let [lowest, middle, highest] = axes;
        (eigenvalues[middle] > eigenvalues[highest] * f64::EPSILON * covariance.nrows() as f64).then(|| Unit::new_normalize(eigenvectors.column(lowest).into_owned())).map(|normal| match toward {
            Some(toward) if (toward - anchor - centroid * scale).dot(&normal) < 0.0 => -normal,
            _ => normal,
        })
    }
}
