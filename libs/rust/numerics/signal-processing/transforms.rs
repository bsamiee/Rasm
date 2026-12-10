use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::num::NonZero;
use core::{iter, mem};

use itertools::Itertools as _;
use nalgebra::convert;
use ndarray::{Array, Array1, ArrayBase, ArrayViewMut1, Axis, CowArray, Data, Dimension, Zip};
use ndrustfft::{DctHandler, FftHandler, Normalization, R2cFftHandler, nddct2_inplace_par, nddct3_inplace_par, ndfft_inplace_par, ndfft_r2c_par, ndifft_inplace_par, ndifft_r2c_par};
use num_complex::Complex;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use rustfft::{FftDirection, FftPlanner};
use uom::si::f64::{Frequency, Ratio};
use uom::si::ratio::ratio;

use crate::{Band, Rate, Samples, Series, SpectraError, real_bins};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Transform {
    Real,
    Complex,
    Cosine,
    Zoom(Band),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANES]

pub fn fourier<S, D>(input: &ArrayBase<S, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection) -> Result<Array<Complex<f64>, D>, SpectraError>
where
    S: Data<Elem = Complex<f64>>,
    D: Dimension,
{
    let transform = checked(input.ndim(), None, axes, |array: &mut Array<_, D>, axis| match direction {
        FftDirection::Forward => ndfft_inplace_par(array, &FftHandler::new(array.len_of(axis)), axis.index()),
        FftDirection::Inverse => ndifft_inplace_par(array, &FftHandler::new(array.len_of(axis)), axis.index()),
    })?;
    Ok(transform(input.as_standard_layout().into_owned()))
}

pub fn spectrum<S, D>(input: &ArrayBase<S, D>, half: Axis, axes: impl IntoIterator<Item = Axis>) -> Result<Array<Complex<f64>, D>, SpectraError>
where
    S: Data<Elem = f64>,
    D: Dimension,
{
    let (len, shape) = shaped(input.raw_dim(), half, real_bins)?;
    let transform = checked(input.ndim(), Some(half), axes, |array: &mut Array<_, D>, axis| ndfft_inplace_par(array, &FftHandler::new(array.len_of(axis)), axis.index()))?;
    let mut output = Array::zeros(shape);
    ndfft_r2c_par(input, &mut output, &R2cFftHandler::new(len), half.index());
    Ok(transform(output))
}

pub fn signal<S, D>(input: &ArrayBase<S, D>, half: Axis, len: usize, axes: impl IntoIterator<Item = Axis>) -> Result<Array<f64, D>, SpectraError>
where
    S: Data<Elem = Complex<f64>>,
    D: Dimension,
{
    let (found, shape) = shaped(input.raw_dim(), half, |_| len)?;
    let transform = checked(input.ndim(), Some(half), axes, |array: &mut CowArray<'_, _, D>, axis| ndifft_inplace_par(array, &FftHandler::new(array.len_of(axis)), axis.index()))?;
    let expected = real_bins(len);
    (found == expected).ok_or(SpectraError::Bins { axis: half.index(), expected, found })?;
    let mut output = Array::zeros(shape);
    ndifft_r2c_par(&transform(input.as_standard_layout()), &mut output, &R2cFftHandler::new(len), half.index());
    Ok(output)
}

pub fn cosine<S, D>(input: &ArrayBase<S, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection) -> Result<Array<f64, D>, SpectraError>
where
    S: Data<Elem = f64>,
    D: Dimension,
{
    let transform = checked(input.ndim(), None, axes, |array: &mut Array<f64, D>, axis| match (array.len_of(axis), direction) {
        (0 | 1, FftDirection::Forward) => *array *= 2.0,
        (0 | 1, FftDirection::Inverse) => *array /= 2.0,
        (size @ 2.., FftDirection::Forward) => nddct2_inplace_par(array, &DctHandler::new(size), axis.index()),
        (size @ 2.., FftDirection::Inverse) => nddct3_inplace_par(
            array,
            &DctHandler::new(size).normalization(Normalization::Custom(|lane: &mut [f64]| {
                let count = convert::<usize, f64>(lane.len());
                ArrayViewMut1::from(lane).mapv_inplace(|sample| sample / count);
            })),
            axis.index(),
        ),
    })?;
    Ok(transform(input.as_standard_layout().into_owned()))
}

pub fn analytic<S, D>(input: &ArrayBase<S, D>, axis: Axis) -> Result<Array<Complex<f64>, D>, SpectraError>
where
    S: Data<Elem = f64>,
    D: Dimension,
{
    let half = spectrum(input, axis, [])?;
    let len = input.len_of(axis);
    let mut output = Array::zeros(input.raw_dim());
    Zip::from(output.lanes_mut(axis)).and(half.lanes(axis)).par_for_each(|lane, bins| {
        lane.into_iter().set_from(bins.iter().enumerate().map(|(bin, &coefficient)| match bin {
            1.. if bin * 2 < len => coefficient * 2.0,
            _ => coefficient,
        }));
    });
    ndifft_inplace_par(&mut output, &FftHandler::new(len), axis.index());
    Ok(output)
}

pub fn zoom<S, D>(input: &ArrayBase<S, D>, axis: Axis, rate: Rate, band: Band, bins: NonZero<usize>) -> Result<Array<Complex<f64>, D>, SpectraError>
where
    S: Data<Elem: Copy + Sync + Into<Complex<f64>>>,
    D: Dimension,
{
    let (count, shape) = shaped(input.raw_dim(), axis, |_| bins.get())?;
    let size = (count.max(1) + bins.get() - 1).next_power_of_two();
    let [sweep, shift] = [pitch(band, bins) / 2.0, band.start].map(|frequency| (frequency / *rate).get::<ratio>());
    let turns = |coefficient: f64, value: f64| {
        let product = coefficient * value;
        product.rem_euclid(1.0) + coefficient.mul_add(value, -product)
    };
    let square = |index: usize| turns(sweep, convert::<usize, f64>(index).powi(2));
    let chirp = |index: usize| Complex::cis(TAU * square(index));
    let mut planner = FftPlanner::new();
    let [forward, inverse] = [FftDirection::Forward, FftDirection::Inverse].map(|direction| planner.plan_fft(size, direction));
    let scratch_len = forward.get_inplace_scratch_len().max(inverse.get_inplace_scratch_len());
    let mut kernel = Vec::from_fn(size, |index| match (index, size - index) {
        (ahead, _) if ahead < bins.get() => chirp(ahead),
        (_, behind) if behind < count => chirp(behind),
        _ => Complex::ZERO,
    });
    forward.process(&mut kernel);
    let entry = Vec::from_fn(count, |index| Complex::cis(-TAU * (square(index) + turns(shift, convert::<usize, f64>(index)))));
    let exit = Vec::from_fn(bins.get(), |index| chirp(index).conj().unscale(convert::<usize, f64>(size)));
    let mut output = Array::zeros(shape);
    Zip::from(input.lanes(axis)).and(output.lanes_mut(axis)).into_par_iter().for_each_init(
        || (vec![Complex::ZERO; size], vec![Complex::ZERO; scratch_len]),
        |(values, scratch), (lane, out)| {
            values.iter_mut().set_from(iter::zip(lane, &entry).map(|(&sample, &weight)| sample.into() * weight).chain(iter::repeat(Complex::ZERO)));
            forward.process_with_scratch(values, scratch);
            iter::zip(values.iter_mut(), &kernel).for_each(|(value, &weight)| *value *= weight);
            inverse.process_with_scratch(values, scratch);
            out.into_iter().set_from(iter::zip(values.iter(), &exit).map(|(sum, weight)| sum * weight));
        },
    );
    Ok(output)
}

fn checked<A>(dimensions: usize, half: Option<Axis>, axes: impl IntoIterator<Item = Axis>, transform: impl Fn(&mut A, Axis)) -> Result<impl FnOnce(A) -> A, SpectraError> {
    let axes = axes
        .into_iter()
        .map(|Axis(axis)| match axis {
            _ if axis >= dimensions => Err(SpectraError::Axis { axis, dimensions }),
            _ if half == Some(Axis(axis)) => Err(SpectraError::Half { axis }),
            _ => Ok(Axis(axis)),
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(move |mut array| {
        for axis in axes {
            transform(&mut array, axis);
        }
        array
    })
}

fn shaped<D>(mut shape: D, Axis(axis): Axis, len: impl FnOnce(usize) -> usize) -> Result<(usize, D), SpectraError>
where D: Dimension {
    let dimensions = shape.ndim();
    let slot = shape.slice_mut().get_mut(axis).ok_or(SpectraError::Axis { axis, dimensions })?;
    let found = mem::replace(slot, len(*slot));
    Ok((found, shape))
}

// --- [SERIES]

pub fn resample(series: &Series, rate: Rate) -> Result<Series, SpectraError> {
    let len = series.samples.len();
    let target = NonZero::new((convert::<usize, f64>(len) * (*rate / *series.rate).get::<ratio>()).round().to_int_saturating::<usize>()).ok_or(SpectraError::Empty)?.get();
    let scale = convert::<usize, f64>(target) / convert::<usize, f64>(len);
    let (shared, fold) = match target.cmp(&len) {
        Ordering::Less => (target, 2.0),
        Ordering::Equal => (len, 1.0),
        Ordering::Greater => (len, 0.5),
    };
    let bins = spectrum(&*series.samples, Axis(0), [])?;
    let resized = Array1::from_shape_fn(real_bins(target), |bin| match bins.get(bin) {
        Some(&coefficient) if bin * 2 == shared => coefficient * scale * fold,
        Some(&coefficient) => coefficient * scale,
        None => Complex::ZERO,
    });
    let resampled = Rate::try_new(*series.rate * scale)?;
    signal(&resized, Axis(0), target, []).and_then(Samples::try_new).map(|samples| Series { rate: resampled, samples })
}

// --- [BINS]

#[must_use]
pub fn frequencies(rate: Rate, len: NonZero<usize>, transform: Transform) -> Array1<Frequency> {
    let width = *rate / convert::<usize, f64>(len.get());
    let (size, negative, origin, spacing) = match transform {
        Transform::Real => (real_bins(usize::from(len)), 0, Frequency::default(), width),
        Transform::Complex => (len.get(), len.get() / 2, Frequency::default(), width),
        Transform::Cosine => (len.get(), 0, Frequency::default(), width / 2.0),
        Transform::Zoom(band) => (len.get(), 0, band.start, pitch(band, len)),
    };
    Array1::from_shape_fn(size, |bin| spacing.mul_add(Ratio::new::<ratio>(convert::<usize, f64>((bin + negative) % len) - convert::<usize, f64>(negative)), origin))
}

fn pitch(band: Band, bins: NonZero<usize>) -> Frequency { NonZero::new(bins.get() - 1).map_or_default(|intervals| (band.last - band.start) / convert::<usize, f64>(intervals.get())) }
