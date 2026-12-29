use core::iter;

use itertools::Itertools as _;
use kurbo::{Affine, BezPath, Point};
use linesweeper::Error;
use nalgebra::{Isometry3, Matrix3, Matrix4, Orthographic3, Perspective3, Point3, Quaternion, Translation3, UnitQuaternion, Vector2, Vector3, Vector4};
use typed_floats::InvalidNumber;
use typed_floats::tf64::PositiveFinite;

use super::ViewError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Projection {
    Parallel { volume: Orthographic3<f64>, receding: Option<Vector2<f64>> = None },
    Perspective { volume: Perspective3<f64>, shift: Option<Vector2<f64>> = None },
}

#[derive(Debug, Clone, Copy)]
pub(super) struct Frame {
    clip: Matrix4<f64>,
    inverse: Matrix4<f64>,
    image: Affine,
    normalized: Affine,

    pub(super) plane: Isometry3<f64>,
    pub(super) span: f64,
}

impl Frame {
    pub(super) fn new(eye: Isometry3<f64>, projection: Projection) -> Result<Self, ViewError> {
        let (forward, backward, along, [near, far], ahead) = match projection {
            Projection::Parallel { volume, receding } => (volume.to_homogeneous(), volume.inverse(), receding.map_or_else(Vector2::zeros, |receding| -receding), [volume.znear(), volume.zfar()], true),
            Projection::Perspective { volume, shift } => (volume.to_homogeneous(), volume.inverse(), shift.unwrap_or_else(Vector2::zeros), [volume.znear(), volume.zfar()], volume.znear() > 0.0),
        };
        let shear = |slope: Vector2<f64>| Matrix3::new(1.0, 0.0, slope.x, 0.0, 1.0, slope.y, 0.0, 0.0, 1.0).to_homogeneous();
        let clip = forward * shear(along) * eye.to_homogeneous();
        let unprojected = shear(-along) * backward;
        let inverse = eye.inverse().to_homogeneous() * unprojected;
        let [origin, right, up] = [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)].map(|(x, y)| unprojected.transform_point(&Point3::new(x, y, -1.0)));
        let image = Affine::new([right.x - origin.x, right.y - origin.y, up.x - origin.x, up.y - origin.y, origin.x, origin.y]);
        let normalized = image.inverse();
        (ahead && near < far && iter::chain(&clip, &inverse).all(|entry| entry.is_finite()) && normalized.is_finite()).ok_or(ViewError::Volume { near, far })?;
        Ok(Self {
            clip,
            inverse,
            image,
            normalized,
            plane: eye.inv_mul(&Isometry3::from_parts(Translation3::new(0.0, 0.0, -near), UnitQuaternion::new_normalize(Quaternion::new(0.0, 1.0, 0.0, 0.0)))),
            span: far - near,
        })
    }

    // --- [PROJECTION]

    pub(super) fn project(&self, point: &Point3<f64>) -> Option<Point> { self.picture(self.clip(point)) }

    pub(super) fn clip(&self, point: &Point3<f64>) -> Vector4<f64> { self.clip * point.to_homogeneous() }

    pub(super) fn clip_direction(&self, direction: &Vector3<f64>) -> Vector4<f64> { self.clip * direction.push(0.0) }

    pub(super) fn picture(&self, clip: Vector4<f64>) -> Option<Point> {
        (clip.w.is_finite() && clip.w > 0.0).then(|| clip.xy().unscale(clip.w)).map(|ndc| self.image * Point::new(ndc.x, ndc.y)).filter(|point| point.is_finite())
    }

    pub(super) fn corners(&self) -> [Point; 4] { [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)].map(|(x, y)| self.image * Point::new(x, y)) }

    // --- [RAYS]

    pub(super) fn viewpoint(&self) -> Vector4<f64> { -self.inverse.column(2).into_owned() }

    pub(super) fn ray(&self, point: Point) -> (Point3<f64>, Vector3<f64>) {
        let ndc = self.normalized * point;
        let [near, far] = [-1.0, 1.0].map(|z| self.inverse.transform_point(&Point3::new(ndc.x, ndc.y, z)));
        (near, far - near)
    }

    pub(super) fn near(&self, point: Point) -> Point3<f64> {
        let point = self.normalized * point;
        self.inverse.transform_point(&Point3::new(point.x, point.y, -1.0))
    }

    pub(super) fn sight_start(&self, point: &Point3<f64>) -> Point3<f64> {
        let ndc = self.clip.transform_point(point);
        self.inverse.transform_point(&Point3::new(ndc.x, ndc.y, -1.0))
    }

    // --- [CLIPPING]

    pub(super) fn segment(&self, [start, end]: [Point3<f64>; 2], near: f64, far: f64) -> Option<[Point3<f64>; 2]> {
        let margins = |point: &Point3<f64>| {
            let clip = self.clip(point);
            let depth = self.depth(point);
            Clip::Window.planes().map(move |plane| margin(&clip, plane)).chain([depth + near, self.span - depth + far])
        };
        iter::zip(margins(&start), margins(&end))
            .try_fold([0.0_f64, 1.0_f64], |[enter, leave], (from, to)| match (from, to) {
                (from, to) if from < 0.0 && to < 0.0 => None,
                (from, to) if from < 0.0 => Some([enter.max(crossing(from, to)), leave]),
                (from, to) if to < 0.0 => Some([enter, leave.min(crossing(from, to))]),
                _ => Some([enter, leave]),
            })
            .filter(|[enter, leave]| enter < leave)
            .map(|stations| stations.map(|station| start.lerp(&end, station)))
    }

    pub(super) fn depth(&self, point: &Point3<f64>) -> f64 { self.plane.inverse_transform_point(point).z }
}

#[derive(Clone, Copy)]
pub(super) enum Clip {
    Window,
    Volume,
}

impl Clip {
    fn planes(self) -> impl Iterator<Item = (usize, f64)> {
        let axes = match self {
            Self::Window => 2,
            Self::Volume => 3,
        };
        (0..axes).flat_map(|axis| [-1.0, 1.0].map(|sign| (axis, sign)))
    }
}

#[derive(Debug, Default)]
pub(super) struct ClipRings {
    ring: Vec<Vector4<f64>>,
    buffer: Vec<Vector4<f64>>,
}

impl ClipRings {
    pub(super) fn append(&mut self, frame: &Frame, clip: Clip, path: &mut BezPath, fill: impl FnOnce(&mut Vec<Vector4<f64>>)) -> Result<(), Error> {
        self.ring.clear();
        fill(&mut self.ring);
        self.ring.iter().flatten().all(|coordinate| coordinate.is_finite()).then_some(()).ok_or(Error::Infinity)?;

        clip.planes().for_each(|plane| {
            self.buffer.clear();
            self.buffer.extend(self.ring.iter().circular_array_windows().flat_map(|[start, end]| {
                let [before, after] = [start, end].map(|point| margin(point, plane));
                let intersection = ((before < 0.0 && after > 0.0) || (before > 0.0 && after < 0.0)).then(|| {
                    let mut point = start.lerp(end, crossing(before, after));
                    let (axis, sign) = plane;
                    point[axis] = -sign * point.w;
                    point
                });
                iter::chain(intersection, (after >= 0.0).then_some(*end))
            }));
            core::mem::swap(&mut self.ring, &mut self.buffer);
        });

        match &self.ring {
            deref!([first, rest @ ..]) if rest.len() >= 2 => {
                let pictured = |&point| frame.picture(point).ok_or(Error::Infinity);
                path.move_to(pictured(first)?);
                rest.iter().map(pictured).try_for_each(|point| point.map(|point| path.line_to(point)))?;
                path.close_path();
                Ok(())
            }
            _ => Ok(()),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) const fn ray_length(distance: f64) -> Option<PositiveFinite> {
    match PositiveFinite::new(distance) {
        Ok(length) => Some(length),
        Err(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite) => None,
    }
}

pub(super) fn crossing(from: f64, to: f64) -> f64 {
    let scale = from.abs().max(to.abs());
    let [from, to] = [from, to].map(|distance| distance / scale);
    from / (from - to)
}

fn margin(clip: &Vector4<f64>, (axis, sign): (usize, f64)) -> f64 { (0.5 * sign).mul_add(clip[axis], 0.5 * clip.w) }
