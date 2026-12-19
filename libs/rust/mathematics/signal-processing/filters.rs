use core::borrow::Borrow;
use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use biquad::{Biquad as _, Coefficients, DirectForm2Transposed, Errors, Hertz, ToHertz as _, Type};
use ndarray::{Array1, Axis, Slice};
use num_complex::Complex;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;

use crate::{Band, Rate, Samples, Series, SpectraError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Forward,
    Reverse,
    ZeroPhase,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Weighting {
    A,
    C,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Pass {
    Low(Frequency),
    High(Frequency),
    Band(Band),
    Stop(Band),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Stage {
    Butterworth { pass: Pass, order: NonZero<u8> },
    Section { filter: Type<f64>, f0: Frequency, q_value: f64 },
    Weighting(Weighting),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Filtered {
    pub band: Band,
    pub energy: f64,
    pub series: Series,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn filter<I>(series: &Series, stages: I, direction: Direction) -> Result<Series, SpectraError>
where I: IntoIterator<Item: Borrow<Stage>> {
    fn run<'sample>(chain: &mut [DirectForm2Transposed<f64>], samples: impl Iterator<Item = &'sample mut f64>) {
        samples.for_each(|sample| *sample = chain.iter_mut().fold(*sample, |signal, section| section.run(signal)));
    }
    let sections = cascade(series.rate, stages)?;
    let mut chain = sections.iter().copied().map(DirectForm2Transposed::<f64>::new).collect::<Vec<_>>();
    let signal = &*series.samples;
    let length = signal.len();
    let mut one_way = |stride| {
        let mut output = signal.to_owned();
        run(&mut chain, output.slice_axis_mut(Axis(0), Slice::new(0, None, stride)).iter_mut());
        output
    };
    let filtered = match direction {
        Direction::Forward => one_way(1),
        Direction::Reverse => one_way(-1),
        Direction::ZeroPhase => {
            let radius = |&Coefficients { a1, a2, .. }: &Coefficients<f64>| match a1.mul_add(a1, -4.0 * a2) {
                discriminant if discriminant < 0.0 => a2.sqrt(),
                discriminant => a1.abs().midpoint(discriminant.sqrt()),
            };
            let decay = match sections.iter().map(radius).max_by(f64::total_cmp) {
                Some(radius) if radius < 1.0 => f64::EPSILON.log(radius).ceil(),
                Some(_) => f64::INFINITY,
                None => 0.0,
            };
            let pad = (decay + (sections.len() * 2) as f64).to_int_saturating::<usize>().min(length - 1);
            let reflect = |edge: f64, &sample: &f64| 2.0_f64.mul_add(edge, -sample);
            let extended = signal
                .iter()
                .skip(1)
                .take(pad)
                .rev()
                .map(|sample| reflect(signal[0], sample))
                .chain(signal.iter().copied())
                .chain(signal.iter().rev().skip(1).take(pad).map(|sample| reflect(signal[length - 1], sample)));
            let mut output = Array1::from_iter(extended);
            let steady = |states: &mut [DirectForm2Transposed<f64>], edge| {
                _ = iter::zip(&sections, states).fold(edge, |input, (&Coefficients { a1, a2, b0, b1, b2 }, section)| {
                    let level = input * (b0 + b1 + b2) / (1.0 + a1 + a2);
                    (section.s1, section.s2) = (b0.mul_add(-input, level), b2.mul_add(input, -a2 * level));
                    level
                });
            };
            steady(&mut chain, output[0]);
            run(&mut chain, output.iter_mut());
            steady(&mut chain, output[length + 2 * pad - 1]);
            run(&mut chain, output.iter_mut().rev());
            output.slice_axis_move(Axis(0), Slice::from(pad..pad + length))
        }
    };
    Samples::try_new(filtered).map(|samples| Series { rate: series.rate, samples })
}

pub fn response<F, I>(rate: Rate, frequencies: F, stages: I, direction: Direction) -> Result<Array1<Complex<f64>>, SpectraError>
where
    F: IntoIterator<Item: Borrow<Frequency>>,
    I: IntoIterator<Item: Borrow<Stage>>,
{
    let sections = cascade(rate, stages)?;
    Ok(frequencies
        .into_iter()
        .map(|frequency| {
            let frequency = frequency.borrow().get::<hertz>();
            let sampling = rate.get::<hertz>();
            let gain = gain(&sections, frequency.abs().rem_euclid(sampling).copysign(frequency) / sampling);
            match direction {
                Direction::Forward => gain,
                Direction::Reverse => gain.conj(),
                Direction::ZeroPhase => Complex::from(gain.norm_sqr()),
            }
        })
        .collect())
}

pub fn bands(fraction: NonZero<u8>, span: Band) -> Result<Vec<Band>, SpectraError> {
    let (reference, octave) = (3.0, 0.3);
    let count = f64::from(fraction.get());
    let offset = 0.5 * f64::from(fraction.get().is_multiple_of(2));
    let edge = octave / (2.0 * count);
    (span.start.get::<hertz>() > 0.0).ok_or(SpectraError::Band { band: *span })?;
    let [lowest, highest] = [span.start, span.last].map(|frequency| count.mul_add((frequency.get::<hertz>().log10() - reference) / octave, -offset).round().to_int_saturating::<i32>());
    (lowest..=highest)
        .map(|index| octave.mul_add((f64::from(index) + offset) / count, reference))
        .map(|centre| Band::try_new(RangeInclusive { start: Frequency::new::<hertz>(10.0_f64.powf(centre - edge)), last: Frequency::new::<hertz>(10.0_f64.powf(centre + edge)) }))
        .collect()
}

pub fn bank(series: &Series, fraction: NonZero<u8>, span: Band, order: NonZero<u8>, direction: Direction) -> Result<Vec<Filtered>, SpectraError> {
    bands(fraction, span)?
        .into_par_iter()
        .map(|band| {
            filter(series, [Stage::Butterworth { pass: Pass::Band(band), order }], direction).map(|series| Filtered {
                band,
                energy: series.samples.dot(&*series.samples) / series.rate.get::<hertz>(),
                series,
            })
        })
        .collect()
}

fn gain<'section, I>(sections: I, cycles: f64) -> Complex<f64>
where I: IntoIterator<Item = &'section Coefficients<f64>> {
    let delay = Complex::cis(-TAU * cycles);
    sections.into_iter().map(|&Coefficients { a1, a2, b0, b1, b2 }| (delay * (delay * b2 + b1) + b0) / (delay * (delay * a2 + a1) + 1.0)).product()
}

fn cascade<I>(rate: Rate, stages: I) -> Result<Vec<Coefficients<f64>>, SpectraError>
where I: IntoIterator<Item: Borrow<Stage>> {
    const REFERENCE: f64 = 1000.0;
    const POLES: [f64; 4] = [20.6, 107.7, 737.9, 12_194.0];
    let fs = rate.get::<hertz>();
    let sampling: Hertz<f64> = fs.hz();
    let poles = |order: NonZero<u8>| {
        let degree = f64::from(order.get());
        (0..order.get() / 2).map(move |index| Complex::cis(PI * f64::from(index).mul_add(2.0, degree + 1.0) / (2.0 * degree)))
    };
    let complement = |low: Coefficients<f64>| Coefficients { b0: 1.0 - low.b0, b1: low.a1 - low.b1, ..low };
    let mut sections = Vec::new();
    stages.into_iter().enumerate().try_for_each(|(stage, element)| {
        let refused = |f0: Frequency| move |refusal: Errors| SpectraError::Filter { stage, f0, rate, refusal };
        let finite = |f0: Frequency, coefficients @ Coefficients { a1, a2, b0, b1, b2 }: Coefficients<f64>| {
            [a1, a2, b0, b1, b2].into_iter().all(f64::is_finite).then_some(coefficients).ok_or(SpectraError::Section { stage, f0 })
        };
        let designed = |filter: Type<f64>, f0: Frequency, q_value: f64| {
            Hertz::from_hz(f0.get::<hertz>())
                .and_then(|frequency| Coefficients::from_params(filter, sampling, frequency, q_value))
                .map_err(refused(f0))
                .and_then(|coefficients| finite(f0, coefficients))
        };
        let odd = |order: NonZero<u8>| !order.get().is_multiple_of(2);
        let single = |pair: Type<f64>, cutoff| {
            let normalize: fn(Coefficients<f64>) -> Coefficients<f64> = match pair {
                Type::LowPass => core::convert::identity,
                _ => complement,
            };
            designed(Type::SinglePoleLowPass, cutoff, 0.5).map(normalize)
        };
        let high_single = |pole| single(Type::HighPass, pole);
        let mut append = |section: Result<Coefficients<f64>, SpectraError>| section.map(|coefficients| sections.push(coefficients));
        match *element.borrow() {
            Stage::Section { filter, f0, q_value } => append(designed(filter, f0, q_value)),
            Stage::Butterworth { pass: pass @ (Pass::Low(cutoff) | Pass::High(cutoff)), order } => {
                let pair = match pass {
                    Pass::Low(_) => Type::LowPass,
                    Pass::High(_) | Pass::Band(_) | Pass::Stop(_) => Type::HighPass,
                };
                poles(order).map(|pole| designed(pair, cutoff, -0.5 / pole.re)).chain(odd(order).then(|| single(pair, cutoff))).try_for_each(append)
            }
            Stage::Butterworth { pass: pass @ (Pass::Band(band) | Pass::Stop(band)), order } => {
                (band.last < *rate / 2.0).ok_or_else(|| refused(band.last)(Errors::OutsideNyquist))?;
                (band.start.get::<hertz>() > 0.0).ok_or_else(|| refused(band.start)(Errors::NegativeFrequency))?;
                let [low, high] = [band.start, band.last].map(|edge| (PI * (edge.get::<hertz>() / fs)).tan());
                let (width, square) = (high - low, low * high);
                let (sign, numerator) = match pass {
                    Pass::Band(_) => (1.0, [width, 0.0, -width]),
                    Pass::Stop(_) | Pass::Low(_) | Pass::High(_) => (-1.0, [1.0 + square, 2.0 * (square - 1.0), 1.0 + square]),
                };
                poles(order)
                    .flat_map(|pole| {
                        let shift = Complex::new(pole.re, sign * pole.im) * (width / 2.0);
                        let farther = shift - (shift * shift - square).sqrt();
                        [square / farther, farther]
                    })
                    .map(|root| (-2.0 * root.re, root.norm_sqr()))
                    .chain(odd(order).then_some((width, square)))
                    .try_for_each(|(damping, natural)| {
                        let leading = 1.0 + damping + natural;
                        append(finite(Frequency::new::<hertz>(fs * (natural.sqrt().atan() / PI)), Coefficients {
                            a1: 2.0 * (natural - 1.0) / leading,
                            a2: (1.0 - damping + natural) / leading,
                            b0: numerator[0] / leading,
                            b1: numerator[1] / leading,
                            b2: numerator[2] / leading,
                        }))
                    })
            }
            Stage::Weighting(weighting) => {
                let [low, second, third, high] = POLES.map(Frequency::new::<hertz>);
                let mut base = designed(Type::HighPass, low, 0.5)?;
                let upper = designed(Type::LowPass, high, 0.5)?;
                let additional = match weighting {
                    Weighting::A => Some([second, third].try_map(high_single)?),
                    Weighting::C => None,
                };
                let rest = iter::once(upper).chain(additional.into_iter().flatten());
                let reference = Frequency::new::<hertz>(REFERENCE);
                let scale = gain(iter::once(&base).chain(iter::once(&upper)).chain(additional.iter().flatten()), REFERENCE / fs).norm();
                (base.b0, base.b1, base.b2) = (base.b0 / scale, base.b1 / scale, base.b2 / scale);
                append(finite(reference, base))?;
                sections.extend(rest);
                Ok(())
            }
        }
    })?;
    Ok(sections)
}
