use core::iter;
use core::num::NonZero;

use kiddo::kd_tree::KdTree;
use kiddo::leaf_strategies::VecOfArenas;
use kiddo::{Eytzinger, QueryResultItem, SquaredEuclidean};
use nalgebra::{Matrix3, Point3, SymmetricEigen, Unit, Vector3};
use nonempty_collections::NESlice;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;

use crate::ProximityError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Neighborhood {
    Nearest { max_qty: NonZero<usize> },
    Within { radius: PositiveFinite },
    NearestWithin { max_qty: NonZero<usize>, radius: PositiveFinite },
}

#[derive(Debug, Clone, Copy, Default, PartialEq, PartialOrd)]
pub struct Item {
    pub index: usize,
    pub point: Point3<f64>,
}

#[derive(derive_more::Debug, derive_more::AsRef)]
pub struct Cloud(#[debug(skip)] KdTree<f64, Item, Eytzinger, VecOfArenas<f64, Item, 3, 32>, 3, 32>);

impl Cloud {
    pub fn new(points: &NESlice<'_, Point3<f64>>) -> Result<Self, ProximityError> {
        crate::bounded(points.as_ref())?;
        Ok(Self(KdTree::new_from_source_parallel(points.as_ref(), |point, axis| point[axis], |index, &point| Item { index, point })?))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn nearest(cloud: &Cloud, queries: &[Point3<f64>]) -> Result<Vec<QueryResultItem<Point3<f64>, usize, f64>>, ProximityError> {
    crate::bounded(queries)?;
    Ok(cloud.0.query_batch(bytemuck::cast_slice(queries)).nearest_one::<SquaredEuclidean<f64>>().execute().into_iter().map(neighbor).collect())
}

pub fn neighbors(cloud: &Cloud, queries: &[Point3<f64>], neighborhood: Neighborhood) -> Result<Vec<Vec<QueryResultItem<Point3<f64>, usize, f64>>>, ProximityError> {
    crate::bounded(queries)?;
    Ok(search(cloud, queries, neighborhood).into_iter().map(|group| group.into_iter().map(neighbor).collect()).collect())
}

pub fn normals(cloud: &Cloud, queries: &[Point3<f64>], neighborhood: Neighborhood, toward: Option<Point3<f64>>) -> Result<Vec<Option<Unit<Vector3<f64>>>>, ProximityError> {
    crate::bounded(iter::chain(queries, &toward))?;
    Ok(search(cloud, queries, neighborhood).into_par_iter().map(|group| normal(&group, toward)).collect())
}

pub(crate) fn search(cloud: &Cloud, queries: &[Point3<f64>], neighborhood: Neighborhood) -> Vec<Vec<QueryResultItem<(), Item, f64>>> {
    let batch = cloud.0.query_batch(bytemuck::cast_slice(queries));
    match neighborhood {
        Neighborhood::Nearest { max_qty } => batch.nearest_n::<SquaredEuclidean<f64>>(max_qty).execute(),
        Neighborhood::Within { radius } => batch.within::<SquaredEuclidean<f64>>(radius.get().powi(2)).execute(),
        Neighborhood::NearestWithin { max_qty, radius } => batch.nearest_n::<SquaredEuclidean<f64>>(max_qty).within::<SquaredEuclidean<f64>>(radius.get().powi(2)).execute(),
    }
    .into_nested_vec()
}

pub(crate) fn normal(group: &[QueryResultItem<(), Item, f64>], toward: Option<Point3<f64>>) -> Option<Unit<Vector3<f64>>> {
    match group {
        [] | [_] | [_, _] => None,
        [_, _, _, ..] => {
            let centroid = group.iter().map(|neighbor| neighbor.item.point.coords).sum::<Vector3<f64>>() / group.len() as f64;
            let covariance = group
                .iter()
                .map(|neighbor| {
                    let offset = neighbor.item.point.coords - centroid;
                    offset * offset.transpose()
                })
                .sum::<Matrix3<f64>>();
            let SymmetricEigen { eigenvectors, eigenvalues } = covariance.symmetric_eigen();
            let (lowest, highest) = (eigenvalues.imin(), eigenvalues.imax());
            let middle = eigenvalues.iter().enumerate().find_map(|(axis, &value)| (axis != lowest && axis != highest).then_some(value))?;
            (middle > eigenvalues.max() * f64::EPSILON * covariance.nrows() as f64).then(|| match Unit::new_normalize(eigenvectors.column(lowest).into_owned()) {
                flipped if toward.is_some_and(|toward| (toward.coords - centroid).dot(&flipped) < 0.0) => -flipped,
                normal => normal,
            })
        }
    }
}

fn neighbor(QueryResultItem { point: (), item: Item { index: item, point }, distance }: QueryResultItem<(), Item, f64>) -> QueryResultItem<Point3<f64>, usize, f64> {
    QueryResultItem { point, item, distance: distance.sqrt() }
}
