use core::alloc::Layout;
use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::num::NonZero;
use core::ops::Range;
use core::{iter, mem};

use itertools::Itertools as _;
use ndarray::{Array, Array1, ArrayRef, Axis, CowArray, Dimension, Ix1, NdProducer, Zip};
use num_complex::Complex;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use rayon::slice::ParallelSliceMut as _;
use realfft::{FftError, RealFftPlanner};
use rustdct::{DctPlanner, TransformType2And3};
use rustfft::{FftDirection, FftPlanner};
use uom::si::f64::{Frequency, Ratio};
use uom::si::frequency::hertz;
use uom::si::ratio::ratio;

use crate::{Band, Rate, Samples, Series, SpectraError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Transform {
    Real,
    Complex,
    Cosine,
    Zoom(Band),
}

// --- [PLANES] --------------------------------------------------------------------------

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
    let len = NonZero::new(len).ok_or(SpectraError::Empty)?.get();
    let plan = RealFftPlanner::new().plan_fft_forward(len);
    let mut output = Array::zeros(shape);
    real_lanes(
        input.lanes(half),
        &mut output,
        half,
        || (plan.make_input_vec(), plan.make_scratch_vec()),
        |lane, bins, (buffer, scratch)| {
            buffer.iter_mut().set_from(lane.iter().copied());
            plan.process_with_scratch(buffer, bins, scratch)
        },
    )?;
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
    let transformed = match &axes {
        deref!([]) => CowArray::from(input.view()),
        deref!([_, ..]) => {
            let mut values = input.to_owned();
            complex(&mut values, axes, FftDirection::Inverse);
            CowArray::from(values)
        }
    };
    let scale = (len as f64).recip();
    real_lanes(
        transformed.lanes(half),
        &mut output,
        half,
        || (plan.make_input_vec(), plan.make_scratch_vec()),
        |lane, samples, (buffer, scratch)| {
            buffer.iter_mut().set_from(lane.iter().copied());
            normalize_half(buffer, len, scale);
            plan.process_with_scratch(buffer, samples, scratch)
        },
    )?;
    Ok(output)
}

pub fn cosine<D>(input: &ArrayRef<f64, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection) -> Result<Array<f64, D>, SpectraError>
where D: Dimension {
    let axes = checked(input.ndim(), None, axes)?;
    let mut planner = DctPlanner::new();
    let mut output = input.as_standard_layout().into_owned();
    let transform: fn(&dyn TransformType2And3<f64>, &mut [f64], &mut [f64]) = match direction {
        FftDirection::Forward => |plan, lane, scratch| plan.process_dct2_with_scratch(lane, scratch),
        FftDirection::Inverse => |plan, lane, scratch| plan.process_dct3_with_scratch(lane, scratch),
    };
    axes.into_iter().filter_map(|axis| NonZero::new(input.len_of(axis)).map(|size| (axis, size.get()))).for_each(|(axis, size)| {
        let scale = match direction {
            FftDirection::Forward => 2.0,
            FftDirection::Inverse => (size as f64).recip(),
        };
        let plan = planner.plan_dct2(size);
        inplace(&mut output, axis, plan.get_scratch_len(), |lane, scratch| {
            lane.iter_mut().for_each(|sample| *sample *= scale);
            transform(plan.as_ref(), lane, scratch);
        });
    });
    Ok(output)
}

pub fn analytic<D>(input: &ArrayRef<f64, D>, axis: Axis) -> Result<Array<Complex<f64>, D>, SpectraError>
where D: Dimension {
    let (len, shape) = shaped(input.raw_dim(), axis, |len| len)?;
    let len = NonZero::new(len).ok_or(SpectraError::Empty)?.get();
    let forward = RealFftPlanner::new().plan_fft_forward(len);
    let inverse = FftPlanner::new().plan_fft_inverse(len);
    let scratch_len = forward.get_scratch_len().max(inverse.get_inplace_scratch_len());
    let scale = (len as f64).recip();
    let mut output = Array::zeros(shape);
    real_lanes(
        input.lanes(axis),
        &mut output,
        axis,
        || (forward.make_input_vec(), vec![Complex::ZERO; scratch_len]),
        |lane, values, (buffer, scratch)| {
            buffer.iter_mut().set_from(lane.iter().copied());
            let (bins, negative) = values.split_at_mut(forward.complex_len());
            forward.process_with_scratch(buffer, bins, scratch)?;
            bins.iter_mut().for_each(|bin| *bin *= scale);
            bins[positive_bins(len)].iter_mut().for_each(|bin| *bin *= 2.0);
            negative.fill(Complex::ZERO);
            inverse.process_with_scratch(values, scratch);
            Ok(())
        },
    )?;
    Ok(output)
}

pub fn zoom<T, D>(input: &ArrayRef<T, D>, axis: Axis, rate: Rate, band: Band, bins: NonZero<usize>) -> Result<Array<Complex<f64>, D>, SpectraError>
where
    T: Copy + Sync + Into<Complex<f64>>,
    D: Dimension,
{
    let (count, shape) = shaped(input.raw_dim(), axis, |_| bins.get())?;
    let mut output = Array::zeros(shape);
    let [sampling, low, high] = [*rate, band.start, band.last].map(|frequency| frequency.get::<hertz>());
    let phase = |coefficient: f64, value: f64| {
        let product = coefficient * value;
        TAU * (product.fract() + coefficient.mul_add(value, -product))
    };
    let evaluate = |lane: &ArrayRef<T, Ix1>, shift| lane.iter().enumerate().map(|(sample, &value)| value.into() * Complex::cis(phase(shift, sample as f64))).sum();
    let extent = low.abs().max(high.abs());
    let span = match high - low {
        width if width.is_finite() => width / sampling,
        _ => high / sampling - low / sampling,
    };
    let size = count
        .checked_add(bins.get() - 1)
        .and_then(usize::checked_next_power_of_two)
        .filter(|&size| bins.get() > 2 && span.is_finite() && (extent - extent.next_down()) / sampling <= f64::EPSILON.sqrt() && Layout::array::<Complex<f64>>(size).is_ok());
    let lanes = Zip::from(input.lanes(axis)).and(output.lanes_mut(axis));
    match (count, size) {
        _ if input.is_empty() => {}
        (1, _) => lanes.par_for_each(|lane, mut out| out.fill(lane[0].into())),
        (_, None) => {
            let shifts = Vec::from_fn(bins.get(), |bin| -rate.cycles(zoom_frequency(band, bins.get(), bin)));
            lanes.par_for_each(|lane, out| {
                out.into_iter().set_from(shifts.iter().map(|&shift| evaluate(&lane, shift)));
            });
        }
        (_, Some(size)) => {
            let bins = bins.get();
            let shift = rate.cycles(band.start);
            let sweep = span / (2.0 * (bins - 1) as f64);
            let chirp = |index: usize| Complex::cis(phase(sweep, (index as f64).powi(2)));
            let mut kernel = Vec::from_fn(size, |index| match (index, size - index) {
                (ahead, _) if ahead < bins => chirp(ahead),
                (_, behind) if behind < count => chirp(behind),
                _ => Complex::ZERO,
            });
            let entry = Vec::from_fn(count, |index| kernel[(size - index) % size].conj() * Complex::cis(phase(-shift, index as f64)));
            let exit = kernel[..bins].iter().map(Complex::conj).collect::<Vec<_>>();
            let mut planner = FftPlanner::new();
            let [forward, inverse] = [FftDirection::Forward, FftDirection::Inverse].map(|direction| planner.plan_fft(size, direction));
            let scratch_len = forward.get_inplace_scratch_len().max(inverse.get_inplace_scratch_len());
            forward.process_with_scratch(&mut kernel, &mut vec![Complex::ZERO; scratch_len]);
            let scale = (size as f64).recip();
            kernel.iter_mut().for_each(|weight| *weight *= scale);
            lanes.into_par_iter().for_each_init(
                || (vec![Complex::ZERO; size], vec![Complex::ZERO; scratch_len]),
                |(values, scratch), (lane, out)| {
                    values[..count].iter_mut().set_from(iter::zip(lane, &entry).map(|(&sample, &weight)| sample.into() * weight));
                    values[count..].fill(Complex::ZERO);
                    forward.process_with_scratch(values, scratch);
                    iter::zip(values.iter_mut(), &kernel).for_each(|(value, &weight)| *value *= weight);
                    inverse.process_with_scratch(values, scratch);
                    out.into_iter().set_from(iter::zip(values.iter(), &exit).map(|(sum, weight)| sum * weight));
                },
            );
        }
    }
    Ok(output)
}

// --- [SAMPLING] ------------------------------------------------------------------------

pub fn resample(series: &Series, rate: Rate) -> Result<Series, SpectraError> {
    let len = series.samples.len();
    let target = (len as f64 * (*rate / *series.rate).get::<ratio>()).round().to_int_checked::<usize>().filter(|&target| Layout::array::<Complex<f64>>(target).is_ok());
    let target = NonZero::new(target.ok_or(SpectraError::Rate { rate: *rate })?).ok_or(SpectraError::Empty)?.get();
    match target.cmp(&len) {
        Ordering::Equal => Ok(series.clone()),
        order => {
            let actual_rate = Rate::try_new(*series.rate * (target as f64 / len as f64))?;
            let mut planner = RealFftPlanner::new();
            let forward = planner.plan_fft_forward(len);
            let inverse = planner.plan_fft_inverse(target);
            let mut time = Vec::with_capacity(len.max(target));
            let peak = series.samples.peak();
            let amplitude = match peak {
                peak if peak > f64::MAX / (2.0 * len as f64) || (peak > 0.0 && peak < f64::MIN_POSITIVE * len as f64) => peak,
                _ => 1.0,
            };
            time.extend(series.samples.iter().map(|sample| sample / amplitude));
            let mut bins = vec![Complex::ZERO; forward.complex_len().max(inverse.complex_len())];
            let mut scratch = vec![Complex::ZERO; forward.get_scratch_len().max(inverse.get_scratch_len())];
            forward.process_with_scratch(&mut time, &mut bins[..forward.complex_len()], &mut scratch)?;
            let bins = &mut bins[..inverse.complex_len()];
            normalize_half(bins, target, (len as f64).recip());
            let shared = target.min(len);
            match (shared % 2, order) {
                (0, Ordering::Less) => bins[shared / 2] *= 2.0,
                (0, Ordering::Greater) => bins[shared / 2] *= 0.5,
                _ => {}
            }
            time.resize(target, 0.0);
            inverse.process_with_scratch(bins, &mut time, &mut scratch)?;
            time.iter_mut().for_each(|sample| *sample *= amplitude);
            time.shrink_to_fit();
            Samples::try_new(time.into()).map(|samples| Series { rate: actual_rate, samples })
        }
    }
}

#[must_use]
pub fn frequencies(rate: Rate, len: NonZero<usize>, transform: Transform) -> Array1<Frequency> {
    let count = len.get();
    let width = *rate / count as f64;
    match transform {
        Transform::Real => Array1::from_shape_fn(real_bins(count), |bin| width * bin as f64),
        Transform::Complex => Array1::from_shape_fn(count, |bin| match bin {
            bin if bin < count.div_ceil(2) => width * bin as f64,
            bin => -width * (count - bin) as f64,
        }),
        Transform::Cosine => Array1::from_shape_fn(count, |bin| width * (bin as f64 / 2.0)),
        Transform::Zoom(band) => Array1::from_shape_fn(count, |bin| zoom_frequency(band, count, bin)),
    }
}

fn zoom_frequency(band: Band, count: usize, bin: usize) -> Frequency {
    match bin {
        0 => band.start,
        bin if bin == count - 1 => band.last,
        bin => {
            let fraction = bin as f64 / (count - 1) as f64;
            match band.last - band.start {
                span if span.is_finite() => span.mul_add(Ratio::new::<ratio>(fraction), band.start),
                _ => band.start.mul_add(Ratio::new::<ratio>(1.0 - fraction), band.last * fraction),
            }
        }
    }
}

// --- [WORKSPACES] ----------------------------------------------------------------------

const fn real_bins(len: usize) -> usize { len / 2 + 1 }

pub(super) const fn positive_bins(len: usize) -> Range<usize> { 1..len.div_ceil(2) }

fn normalize_half(bins: &mut [Complex<f64>], len: usize, scale: f64) {
    bins[0].im = 0.0;
    len.is_multiple_of(2).then(|| &mut bins[len / 2]).into_iter().for_each(|nyquist| nyquist.im = 0.0);
    bins.iter_mut().for_each(|bin| *bin *= scale);
}

fn complex<D>(array: &mut ArrayRef<Complex<f64>, D>, axes: impl IntoIterator<Item = Axis>, direction: FftDirection)
where D: Dimension {
    let mut planner = FftPlanner::new();
    let shape = array.raw_dim();
    let empty = array.is_empty();
    let normalize: fn(&mut [Complex<f64>], f64) = match direction {
        FftDirection::Forward => |_, _| (),
        FftDirection::Inverse => |values, scale| values.iter_mut().for_each(|coefficient| *coefficient *= scale),
    };
    axes.into_iter().map(|axis| (axis, shape[axis.index()])).filter(|&(_, len)| len > 1 && !empty).for_each(|(axis, len)| {
        let plan = planner.plan_fft(len, direction);
        let scratch_len = plan.get_inplace_scratch_len();
        let scale = (len as f64).recip();
        let transform = |values: &mut [Complex<f64>], scratch: &mut [Complex<f64>]| {
            normalize(values, scale);
            plan.process_with_scratch(values, scratch);
        };
        match (array.stride_of(axis) == 1).then(|| array.as_slice_memory_order_mut()).flatten() {
            Some(values) => {
                let batch = (values.len() / len).div_ceil(rayon::current_num_threads()).max(1) * len;
                values.par_chunks_mut(batch).for_each_init(|| vec![Complex::ZERO; scratch_len], |scratch, batch| transform(batch, scratch));
            }
            None => inplace(array, axis, scratch_len, transform),
        }
    });
}

fn inplace<T, D>(array: &mut ArrayRef<T, D>, axis: Axis, scratch_len: usize, process: impl Fn(&mut [T], &mut [T]) + Sync + Send)
where
    T: Copy + Default + Send,
    D: Dimension,
{
    Zip::from(array.lanes_mut(axis)).into_par_iter().for_each_init(
        || (vec![T::default(); scratch_len], Vec::new()),
        |(scratch, buffer), (mut lane,)| match lane.as_slice_mut() {
            Some(values) => process(values, scratch),
            None => {
                buffer.clear();
                buffer.extend(lane.iter().copied());
                process(buffer, scratch);
                lane.iter_mut().set_from(buffer.iter().copied());
            }
        },
    );
}

fn real_lanes<A, B, D, W>(
    input: impl NdProducer<Item = A, Dim = D::Smaller> + Send,
    output: &mut ArrayRef<B, D>,
    axis: Axis,
    workspace: impl Fn() -> W + Sync + Send,
    process: impl Fn(A, &mut [B], &mut W) -> Result<(), FftError> + Sync + Send,
) -> Result<(), FftError>
where
    A: Send,
    B: Copy + Default + Send,
    D: Dimension,
{
    let size = output.len_of(axis);
    Zip::from(input).and(output.lanes_mut(axis)).into_par_iter().try_for_each_init(
        || (workspace(), Vec::new()),
        |(workspace, staged), (lane, mut out)| match out.as_slice_mut() {
            Some(values) => process(lane, values, workspace),
            None => {
                staged.resize(size, B::default());
                process(lane, staged, workspace)?;
                out.iter_mut().set_from(staged.iter().copied());
                Ok(())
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
