use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::num::NonZero;
use core::{iter, mem};

use itertools::Itertools as _;
use ndarray::{Array, Array1, ArrayRef, Axis, CowArray, Dimension, Zip};
use num_complex::Complex;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use realfft::{FftError, RealFftPlanner};
use rustdct::{DctPlanner, TransformType2And3};
use rustfft::{Fft, FftDirection, FftPlanner};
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

pub fn fourier<D>(input: &ArrayRef<Complex<f64>, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection) -> Result<Array<Complex<f64>, D>, SpectraError>
where D: Dimension {
    let axes = checked(input.ndim(), None, axes)?;
    let mut output = input.as_standard_layout().into_owned();
    complex(&mut output, axes, direction);
    Ok(output)
}

pub fn spectrum<D>(input: &ArrayRef<f64, D>, half: Axis, axes: impl IntoIterator<Item = Axis>) -> Result<Array<Complex<f64>, D>, SpectraError>
where D: Dimension {
    let (len, shape) = shaped(input.raw_dim(), half, real_bins)?;
    let axes = checked(input.ndim(), Some(half), axes)?;
    let len = NonZero::new(len).ok_or(SpectraError::Empty)?;
    let plan = RealFftPlanner::new().plan_fft_forward(len.get());
    let mut output = Array::zeros(shape);
    real_lanes(input, &mut output, half, plan.get_scratch_len(), |buffer, bins, scratch| plan.process_with_scratch(buffer, bins, scratch))?;
    complex(&mut output, axes, FftDirection::Forward);
    Ok(output)
}

pub fn signal<D>(input: &ArrayRef<Complex<f64>, D>, half: Axis, len: usize, axes: impl IntoIterator<Item = Axis>) -> Result<Array<f64, D>, SpectraError>
where D: Dimension {
    let (found, shape) = shaped(input.raw_dim(), half, |_| len)?;
    let axes = checked(input.ndim(), Some(half), axes)?;
    let expected = real_bins(len);
    (found == expected).ok_or(SpectraError::Bins { axis: half.index(), expected, found })?;
    let len = NonZero::new(len).ok_or(SpectraError::Empty)?.get();
    let plan = RealFftPlanner::new().plan_fft_inverse(len);
    let mut output = Array::zeros(shape);
    let transformed = CowArray::from(input.view());
    let transformed = match &axes {
        [] => transformed,
        [_, ..] => {
            let mut transformed = transformed;
            complex(&mut transformed, axes, FftDirection::Inverse);
            transformed
        }
    };
    real_lanes(&transformed, &mut output, half, plan.get_scratch_len(), |bins, buffer, scratch| {
        let scale = (len as f64).recip();
        bins.iter_mut().for_each(|coefficient| *coefficient *= scale);
        bins[0].im = 0.0;
        len.is_multiple_of(2).then_some(len / 2).into_iter().for_each(|index| bins[index].im = 0.0);
        plan.process_with_scratch(bins, buffer, scratch)
    })?;
    Ok(output)
}

pub fn cosine<D>(input: &ArrayRef<f64, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection) -> Result<Array<f64, D>, SpectraError>
where D: Dimension {
    let mut planner = DctPlanner::new();
    let axes = checked(input.ndim(), None, axes)?;
    let mut output = input.as_standard_layout().into_owned();
    let transform = |plan: &dyn TransformType2And3<f64>, lane: &mut [f64], scratch: &mut [f64]| match direction {
        FftDirection::Forward => plan.process_dct2_with_scratch(lane, scratch),
        FftDirection::Inverse => plan.process_dct3_with_scratch(lane, scratch),
    };
    axes.into_iter().filter_map(|axis| NonZero::new(input.len_of(axis)).map(|size| (axis, size.get()))).for_each(|(axis, size)| {
        let scale = match (direction, size) {
            (FftDirection::Forward, _) => 2.0,
            (FftDirection::Inverse, 1) => 0.5,
            (FftDirection::Inverse, _) => (size as f64).recip(),
        };
        let normalize = |value: &mut f64| *value *= scale;
        match size {
            1 => output.map_inplace(normalize),
            size => {
                let plan = planner.plan_dct2(size);
                inplace(&mut output, axis, plan.get_scratch_len(), |lane, scratch| {
                    lane.iter_mut().for_each(normalize);
                    transform(plan.as_ref(), lane, scratch);
                });
            }
        }
    });
    Ok(output)
}

pub fn analytic<D>(input: &ArrayRef<f64, D>, axis: Axis) -> Result<Array<Complex<f64>, D>, SpectraError>
where D: Dimension {
    let half = spectrum(input, axis, [])?;
    let len = input.len_of(axis);
    let mut output = Array::zeros(input.raw_dim());
    Zip::from(output.lanes_mut(axis)).and(half.lanes(axis)).par_for_each(|lane, bins| {
        lane.into_iter().set_from(bins.iter().enumerate().map(|(bin, &coefficient)| match bin {
            1.. if bin * 2 < len => coefficient * 2.0,
            _ => coefficient,
        }));
    });
    complex(&mut output, [axis], FftDirection::Inverse);
    Ok(output)
}

pub fn zoom<T, D>(input: &ArrayRef<T, D>, axis: Axis, rate: Rate, band: Band, bins: NonZero<usize>) -> Result<Array<Complex<f64>, D>, SpectraError>
where
    T: Copy + Sync + Into<Complex<f64>>,
    D: Dimension,
{
    let (count, shape) = shaped(input.raw_dim(), axis, |_| bins.get())?;
    let size = (count.max(1) + bins.get() - 1).next_power_of_two();
    let [sweep, shift] = [pitch(band, bins) / 2.0, band.start].map(|frequency| (frequency / *rate).get::<ratio>());
    let turns = |coefficient: f64, value: f64| {
        let product = coefficient * value;
        product.rem_euclid(1.0) + coefficient.mul_add(value, -product)
    };
    let square = |index: usize| turns(sweep, (index as f64).powi(2));
    let chirps = Vec::from_fn(count.max(bins.get()), |index| Complex::cis(TAU * square(index)));
    let mut planner = FftPlanner::new();
    let [forward, inverse] = [FftDirection::Forward, FftDirection::Inverse].map(|direction| planner.plan_fft(size, direction));
    let scratch_len = forward.get_inplace_scratch_len().max(inverse.get_inplace_scratch_len());
    let mut kernel = Vec::from_fn(size, |index| match (index, size - index) {
        (ahead, _) if ahead < bins.get() => chirps[ahead],
        (_, behind) if behind < count => chirps[behind],
        _ => Complex::ZERO,
    });
    forward.process(&mut kernel);
    let entry = Vec::from_fn(count, |index| chirps[index].conj() * Complex::cis(-TAU * turns(shift, index as f64)));
    let exit = &chirps[..bins.get()];
    let mut output = Array::zeros(shape);
    Zip::from(input.lanes(axis)).and(output.lanes_mut(axis)).into_par_iter().for_each_init(
        || (vec![Complex::ZERO; size], vec![Complex::ZERO; scratch_len]),
        |(values, scratch), (lane, out)| {
            values.iter_mut().set_from(iter::zip(lane, &entry).map(|(&sample, &weight)| sample.into() * weight).chain(iter::repeat(Complex::ZERO)));
            forward.process_with_scratch(values, scratch);
            iter::zip(values.iter_mut(), &kernel).for_each(|(value, &weight)| *value *= weight);
            inverse.process_with_scratch(values, scratch);
            let scale = (size as f64).recip();
            out.into_iter().set_from(iter::zip(values.iter(), exit).map(|(sum, weight)| sum * weight.conj() * scale));
        },
    );
    Ok(output)
}

fn complex<D>(array: &mut ArrayRef<Complex<f64>, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection)
where D: Dimension {
    let mut planner = FftPlanner::new();
    let transform = |plan: &dyn Fft<f64>, lane: &mut [Complex<f64>], scratch: &mut [Complex<f64>]| {
        plan.process_with_scratch(lane, scratch);
        let scale = (direction == FftDirection::Inverse).then(|| (lane.len() as f64).recip());
        scale.into_iter().for_each(|scale| lane.iter_mut().for_each(|coefficient| *coefficient *= scale));
    };
    axes.into_iter().for_each(|axis| {
        NonZero::new(array.len_of(axis)).into_iter().for_each(|size| {
            let plan = planner.plan_fft(size.get(), direction);
            inplace(array, axis, plan.get_inplace_scratch_len(), |lane, scratch| transform(plan.as_ref(), lane, scratch));
        });
    });
}

fn inplace<T, D>(array: &mut ArrayRef<T, D>, axis: Axis, scratch_len: usize, process: impl Fn(&mut [T], &mut [T]) + Sync)
where
    T: Copy + Default + Send,
    D: Dimension,
{
    let size = array.len_of(axis);
    let contiguous = array.strides()[axis.index()] == 1 || size <= 1;
    Zip::from(array.lanes_mut(axis)).into_par_iter().for_each_init(
        || (vec![T::default(); scratch_len], vec![T::default(); size * usize::from(!contiguous)]),
        |(scratch, buffer), (mut lane,)| match lane.as_slice_mut() {
            Some(values) => process(values, scratch),
            None => {
                buffer.iter_mut().set_from(lane.iter().copied());
                process(buffer, scratch);
                lane.iter_mut().set_from(buffer.iter().copied());
            }
        },
    );
}

fn real_lanes<A, B, D>(
    input: &ArrayRef<A, D>,
    output: &mut ArrayRef<B, D>,
    axis: Axis,
    scratch_len: usize,
    process: impl Fn(&mut [A], &mut [B], &mut [Complex<f64>]) -> Result<(), FftError> + Sync,
) -> Result<(), FftError>
where
    A: Copy + Default + Sync,
    B: Copy + Default + Send,
    D: Dimension,
{
    let size = output.len_of(axis);
    let contiguous = output.strides()[axis.index()] == 1 || size <= 1;
    Zip::from(input.lanes(axis)).and(output.lanes_mut(axis)).into_par_iter().try_for_each_init(
        || (vec![A::default(); input.len_of(axis)], vec![B::default(); size * usize::from(!contiguous)], vec![Complex::ZERO; scratch_len]),
        |(buffer, staged, scratch), (lane, mut out)| {
            buffer.iter_mut().set_from(lane.iter().copied());
            match out.as_slice_mut() {
                Some(values) => process(buffer, values, scratch),
                None => process(buffer, staged, scratch).map(|()| {
                    out.iter_mut().set_from(staged.iter().copied());
                }),
            }
        },
    )
}

fn checked(dimensions: usize, half: Option<Axis>, axes: impl IntoIterator<Item = Axis>) -> Result<Vec<Axis>, SpectraError> {
    axes.into_iter()
        .map(|axis| match axis {
            Axis(index) if index >= dimensions => Err(SpectraError::Axis { axis: index, dimensions }),
            Axis(index) if half == Some(axis) => Err(SpectraError::Half { axis: index }),
            _ => Ok(axis),
        })
        .collect()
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
    let target = NonZero::new((len as f64 * (*rate / *series.rate).get::<ratio>()).round().to_int_saturating::<usize>()).ok_or(SpectraError::Empty)?.get();
    let scale = target as f64 / len as f64;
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
    let width = *rate / len.get() as f64;
    let (size, negative, origin, spacing) = match transform {
        Transform::Real => (real_bins(usize::from(len)), 0, Frequency::default(), width),
        Transform::Complex => (len.get(), len.get() / 2, Frequency::default(), width),
        Transform::Cosine => (len.get(), 0, Frequency::default(), width / 2.0),
        Transform::Zoom(band) => (len.get(), 0, band.start, pitch(band, len)),
    };
    Array1::from_shape_fn(size, |bin| spacing.mul_add(Ratio::new::<ratio>(((bin + negative) % len) as f64 - negative as f64), origin))
}

fn pitch(band: Band, bins: NonZero<usize>) -> Frequency { NonZero::new(bins.get() - 1).map_or_default(|intervals| (band.last - band.start) / intervals.get() as f64) }
