use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;

use approx::relative_eq;
use nalgebra::convert;
use ndarray::{Array1, Axis};
use ndarray_conv::ConvMode;
use num_complex::Complex;
use rasm_bench::{SeededRng, digest_chunks, must};
use rasm_signal_processing::{Average, Boundary, Direction, Lagged, Pass, Product, Rate, Samples, Scaling, Series, Stage, Taper, Welch, convolve, estimate, filter, spectrum};
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;
use uom::si::time::second;

use super::{Case, Failure};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SAMPLE_RATE: f64 = 48_000.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    fn fft_case(regime: &str, length: usize) -> Case {
        let (input, expected) = fourier_fixture(length);
        let count = convert::<usize, f64>(length);
        let time_energy = input.iter().map(|sample| sample * sample).sum::<f64>();
        Case::new(
            format!("fft/{regime}/{length}"),
            convert(length),
            input,
            |input| Ok(spectrum(input, Axis(0), [])?),
            move |input, actual| {
                assert!(actual.len() == expected.len(), "real FFT returned the wrong half-spectrum length");
                assert!(
                    actual.iter().zip(&expected).all(|(actual, expected)| {
                        relative_eq!(actual.re, expected.re, epsilon = 1.0e-8, max_relative = 1.0e-10) && relative_eq!(actual.im, expected.im, epsilon = 1.0e-8, max_relative = 1.0e-10)
                    }),
                    "real FFT differs from the analytic spectrum of a multitonal impulse-excited signal"
                );
                let spectral_energy = actual.iter().enumerate().map(|(bin, coefficient)| coefficient.norm_sqr() * if bin == 0 || 2 * bin == input.len() { 1.0 } else { 2.0 }).sum::<f64>() / count;
                assert!(relative_eq!(spectral_energy, time_energy, epsilon = 1.0e-8, max_relative = 1.0e-10), "FFT violates Parseval energy conservation");
                Ok(digest_chunks(actual.iter().flat_map(|coefficient| [coefficient.re, coefficient.im]).map(f64::to_le_bytes)))
            },
        )
    }
    fn welch_case(segment: usize, frames: usize, average: Average) -> Case {
        let (waveform, spectrum) = fourier_fixture(segment);
        let mut rng = SeededRng::new(0x7765_6C63_6821);
        let gains = Vec::from_fn(frames, |frame| 0.6 + rng.next_f64() + if frame.is_multiple_of(17) { 4.0 } else { 0.0 });
        let data = series(Array1::from_iter(gains.iter().flat_map(|&gain| waveform.iter().map(move |&sample| gain * sample))));
        let name = match average {
            Average::Mean => "mean",
            Average::Median => "bias-corrected-median",
        };
        let mean_square = match average {
            Average::Mean => gains.iter().map(|gain| gain.powi(2)).sum::<f64>() / convert::<usize, f64>(frames),
            Average::Median => {
                let mut squares = gains.into_iter().map(|gain| gain.powi(2)).collect::<Vec<_>>();
                squares.sort_unstable_by(f64::total_cmp);
                let order = frames.div_ceil(2);
                let bias = (order..=frames).map(|rank| convert::<usize, f64>(rank).recip()).sum::<f64>();
                squares[order - 1] / bias
            }
        };
        let width = SAMPLE_RATE / convert::<usize, f64>(segment);
        let normalization = SAMPLE_RATE * convert::<usize, f64>(segment);
        let expected = spectrum
            .iter()
            .enumerate()
            .map(|(bin, coefficient)| {
                let sides = if bin == 0 || 2 * bin == segment { 1.0 } else { 2.0 };
                sides * mean_square * coefficient.norm_sqr() / normalization
            })
            .collect::<Vec<_>>();
        let welch = Welch { segment: must(NonZero::new(segment).ok_or("nonempty Welch segment")), taper: Taper::Rectangular, detrend: None, average, .. };
        Case::new(
            format!("power/welch/{name}/{segment}-{frames}-frames"),
            convert(segment * frames),
            (data, welch),
            |(data, welch)| Ok(estimate(data, *welch)?),
            move |_, result| {
                assert!(matches!(result.scaling, Scaling::Density) && result.frequencies.len() == expected.len(), "Welch scaling or frequency shape differs from the requested power density");
                assert!(
                    result.frequencies.iter().enumerate().all(|(bin, frequency)| convert::<usize, f64>(bin).mul_add(-width, frequency.get::<hertz>()).abs() < 1.0e-9),
                    "Welch frequency calibration"
                );
                Ok(verified_samples(&expected, &result.powers))
            },
        )
    }
    fn fir_case(length: usize, taps: usize) -> Case {
        let data = excitation(length);
        let middle = taps / 2;
        let cutoff = 0.125;
        let weights = Array1::from_shape_fn(taps, |index| {
            let distance = convert::<usize, f64>(index) - convert::<usize, f64>(middle);
            let window = 0.5 * (1.0 - (TAU * convert::<usize, f64>(index) / convert::<usize, f64>(taps - 1)).cos());
            window * if index == middle { 2.0 * cutoff } else { (TAU * cutoff * distance).sin() / (PI * distance) }
        });
        let kernel = series(&weights / weights.sum());
        let expected = (middle..middle + length)
            .map(|index| kernel.samples.iter().enumerate().filter_map(|(tap, &weight)| index.checked_sub(tap).and_then(|at| data.samples.get(at)).map(|&sample| sample * weight)).sum())
            .collect::<Vec<_>>();
        let boundary = Boundary { mode: ConvMode::Same, .. };
        let lag = convert::<usize, f64>(middle) / SAMPLE_RATE;
        Case::new(
            format!("fir/windowed-sinc/{length}/{taps}"),
            convert(length),
            (data, kernel),
            move |(data, kernel)| Ok(convolve(data, kernel, Product::Convolution, boundary)?),
            move |(data, _), output| Ok(verified_convolution(data, &expected, lag, output)),
        )
    }
    fn iir_case(length: usize, order: u8) -> Case {
        let cutoff = 3000.0;
        let data = excitation(length);
        let stage = Stage::Butterworth { pass: Pass::Low(Frequency::new::<hertz>(cutoff)), order: must(NonZero::new(order).ok_or("IIR order must be nonzero")) };
        let prewarp = (PI * cutoff / SAMPLE_RATE).tan();
        let expected = (0..order / 2).fold(data.samples.to_vec(), |input, pole| {
            let damping = 2.0 * (PI * f64::from(2 * pole + 1) / f64::from(2 * order)).sin();
            let squared = prewarp * prewarp;
            let normalization = damping.mul_add(prewarp, 1.0) + squared;
            let feedforward = squared / normalization;
            let a1 = 2.0 * (squared - 1.0) / normalization;
            let a2 = (damping.mul_add(-prewarp, 1.0) + squared) / normalization;
            input
                .into_iter()
                .scan([0.0; 4], |history, sample| {
                    let [x1, x2, y1, y2] = *history;
                    let output = a2.mul_add(-y2, a1.mul_add(-y1, feedforward * (2.0_f64.mul_add(x1, sample) + x2)));
                    *history = [sample, x1, output, y1];
                    Some(output)
                })
                .collect()
        });
        Case::new(
            format!("iir/butterworth/{length}/{order}"),
            convert(length),
            data,
            move |data| Ok(filter(data, [stage], Direction::Forward)?),
            move |data, output| {
                assert!(output.rate == data.rate, "IIR changed the sample rate");
                Ok(verified_samples(&expected, &output.samples))
            },
        )
    }
    [("radix-2", 1024), ("radix-2", 65_536), ("mixed", 15_000), ("prime", 65_537)]
        .into_iter()
        .map(|(regime, length)| fft_case(regime, length))
        .chain([(1024, 63), (4096, 255)].into_iter().flat_map(|(segment, frames)| [Average::Mean, Average::Median].into_iter().map(move |average| welch_case(segment, frames, average))))
        .chain([(4096, 33), (65_536, 129)].into_iter().map(|(length, taps)| fir_case(length, taps)))
        .chain([(4096, 2), (65_536, 8)].into_iter().map(|(length, order)| iir_case(length, order)))
        .chain([(16_384, 1024, 4096), (262_144, 4096, 16_384)].into_iter().flat_map(|(length, taps, block)| convolution_cases(length, taps, block)))
}

// --- [FIXTURES]

fn series(samples: Array1<f64>) -> Series { Series { rate: must(Rate::try_new(Frequency::new::<hertz>(SAMPLE_RATE))), samples: must(Samples::try_new(samples)) } }

fn excitation(length: usize) -> Series {
    let mut rng = SeededRng::new(0x6465_6361_7965_6421);
    series(Array1::from_shape_fn(length, |index| {
        let time = convert::<usize, f64>(index);
        let envelope = 0.5_f64.mul_add((TAU * time / 1024.0).cos(), 0.5);
        let low = (TAU * time / 97.0).sin();
        let high = (TAU * time / 5.0).cos();
        envelope.mul_add(0.35_f64.mul_add(high, low), 0.2_f64.mul_add(rng.next_f64() - 0.5, 0.1))
    }))
}

fn verified_samples(expected: &[f64], actual: &Array1<f64>) -> u64 {
    assert!(actual.len() == expected.len(), "signal output length differs from the oracle");
    assert!(
        iter::zip(expected, actual).all(|(&reference, &sample)| sample.is_finite() && relative_eq!(sample, reference, epsilon = 1.0e-9, max_relative = 1.0e-8)),
        "signal output differs from the independent numerical oracle"
    );
    digest_chunks(actual.iter().copied().map(f64::to_le_bytes))
}

fn verified_convolution(data: &Series, expected: &[f64], lag: f64, output: &Lagged) -> u64 {
    assert!(output.series.rate == data.rate && relative_eq!(output.lag.get::<second>(), lag, epsilon = 1.0e-12), "convolution sample rate or lag differs from the requested boundary");
    verified_samples(expected, &output.series.samples)
}

// --- [FOURIER]

fn fourier_fixture(length: usize) -> (Array1<f64>, Array1<Complex<f64>>) {
    let count = convert::<usize, f64>(length);
    let tones = [(3, 0.75, 0.25), (17, -0.5, 0.125), (length / 3, 0.25, -0.375)];
    let impulses = [(length / 7, 0.75), (length / 2, -1.25), (length - 1, 0.375)];
    let phase = |bin: usize, index: usize| TAU * convert::<usize, f64>((bin * index) % length) / count;
    let input = Array1::from_shape_fn(length, |index| {
        0.25 + tones.iter().map(|&(bin, cosine, sine)| f64::mul_add(sine, phase(bin, index).sin(), cosine * phase(bin, index).cos())).sum::<f64>()
            + impulses.iter().filter_map(|&(at, amplitude)| (at == index).then_some(amplitude)).sum::<f64>()
    });
    let expected = Array1::from_shape_fn(length / 2 + 1, |bin| {
        let dc = if bin == 0 { 0.25 * count } else { 0.0 };
        let harmonic: Complex<f64> = tones.iter().filter_map(|&(at, cosine, sine)| (at == bin).then_some(Complex::new(cosine, -sine) * (count / 2.0))).sum();
        let broadband: Complex<f64> = impulses.iter().map(|&(at, amplitude)| Complex::cis(-phase(bin, at)) * amplitude).sum();
        Complex::from(dc) + harmonic + broadband
    });
    (input, expected)
}

// --- [CONVOLUTION]

fn convolution_cases(length: usize, taps: usize, block: usize) -> [Case; 2] {
    let data = excitation(length);
    let decay = (-5.0 / convert::<usize, f64>(taps)).exp();
    let truncated = decay.powf(convert::<usize, f64>(taps));
    let normalization = (1.0 - decay) / (1.0 - truncated);
    let kernel = series(Array1::from_shape_fn(taps, |index| normalization * decay.powf(convert::<usize, f64>(index))));
    let sample = |index: usize| data.samples.get(index).copied().unwrap_or_default();
    let expected = (0..length + taps - 1)
        .scan(0.0, |prior, index| {
            let entering = sample(index);
            let leaving = index.checked_sub(taps).map_or(0.0, sample);
            let next = decay.mul_add(*prior, truncated.mul_add(-leaving, entering));
            *prior = next;
            Some(normalization * next)
        })
        .collect::<Vec<_>>();
    let blocks = data.samples.axis_chunks_iter(Axis(0), block).map(|chunk| series(chunk.to_owned())).collect::<Vec<_>>();
    let full_expected = expected.clone();
    let boundary = Boundary { .. };
    [
        Case::new(
            format!("convolution/whole-fft/{length}/{taps}"),
            convert(length),
            (data, kernel.clone()),
            move |(data, kernel)| Ok(convolve(data, kernel, Product::Convolution, boundary)?),
            move |(data, _), output| Ok(verified_convolution(data, &full_expected, 0.0, output)),
        ),
        Case::new(
            format!("convolution/composed-overlap-add/{length}/{taps}/{block}"),
            convert(length),
            (blocks, kernel),
            move |(blocks, kernel)| {
                let mut output = vec![0.0; length + taps - 1];
                blocks.iter().enumerate().try_for_each(|(index, input)| {
                    let part = convolve(input, kernel, Product::Convolution, boundary)?;
                    let offset = index * block;
                    for (slot, value) in iter::zip(&mut output[offset..], &*part.series.samples) {
                        *slot += value;
                    }
                    Ok::<_, Failure>(())
                })?;
                Ok(Array1::from_vec(output))
            },
            move |_, output| Ok(verified_samples(&expected, output)),
        ),
    ]
}
