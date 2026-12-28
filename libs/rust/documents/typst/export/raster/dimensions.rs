use core::alloc::Layout;
use core::cmp::Ordering;
use core::num::NonZero;

use tiny_skia::{BYTES_PER_PIXEL, IntRect, PremultipliedColorU8};
use typst::layout::{Abs, Axes, Size};
use typst::syntax::VirtualPath;

use crate::TypstError;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIXEL_DIMENSIONS]

pub(super) fn fit(size: Size, requested: f64, fit: Option<Axes<NonZero<u32>>>) -> (f64, Axes<u32>) {
    let points = size.map(Abs::to_pt);
    let native = points.map(f64::cast::<f32>);
    let fit = fit.filter(|_| requested.is_finite() && requested > 0.0).map(|axes| axes.map(NonZero::get));
    let preferred = fit.map_or(requested, |bounds| {
        let limits = bounds.zip_map(points, |pixels, length| f64::from(pixels) / length);
        requested.min(limits.x).min(limits.y)
    });
    let dimensions = |density: f32| native.map(|axis| projected(axis, density));
    let pixels = dimensions(preferred.cast::<f32>());
    match fit {
        Some(bounds) if pixels.x > bounds.x || pixels.y > bounds.y => {
            let limits = bounds.zip_map(native, |limit, length| f64::from(floor_f32(f64::from(limit))) / f64::from(length));
            let density = floor_f32(preferred.min(limits.x).min(limits.y));
            (f64::from(density), dimensions(density))
        }
        _ => (preferred, pixels),
    }
}

fn projected(points: f32, density: f32) -> u32 { (density * points).round().max(1.0).to_int_saturating::<u32>() }

fn floor_f32(value: f64) -> f32 {
    match value.cast::<f32>() {
        rounded if f64::from(rounded) > value => rounded.next_down(),
        rounded => rounded,
    }
}

pub(super) fn pixel_count(path: &VirtualPath, page: NonZero<usize>, Axes { x: width, y: height }: Axes<u32>) -> Result<u128, TypstError> {
    let pixels = u128::from(width) * u128::from(height);
    IntRect::from_xywh(0, 0, width, height)
        .filter(|_| width <= i32::MAX.cast_unsigned() / BYTES_PER_PIXEL.strict_cast::<u32>())
        .and_then(|_| usize::try_from(pixels).ok())
        .and_then(|count| Layout::array::<PremultipliedColorU8>(count).ok())
        .map(|_| pixels)
        .ok_or_else(|| TypstError::Raster { path: path.clone(), page, width, height })
}

// --- [PAGE_LENGTHS]

pub(super) fn length(pixels: u32, density: f32) -> Option<Abs> {
    let points = (f64::from(pixels) / f64::from(density)).cast::<f32>();
    let points = match projected(points, density).cmp(&pixels) {
        Ordering::Less => points.next_up(),
        Ordering::Equal => points,
        Ordering::Greater => points.next_down(),
    };
    (points.is_finite() && projected(points, density) == pixels).then(|| Abs::pt(f64::from(points)))
}
