use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;
use core::range::{Range, RangeInclusive};

use criterion::Throughput;
use itertools::{Itertools as _, iproduct};
use ndarray::{Array1, Axis};
use num_complex::Complex;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_signal_processing::{
    Average, Band, Boundary, Decay, Direction, Lundeby, Pass, Product, Rate, Samples, Scaling, Series, Spectrum, Stage, Taper, Welch, banded, bands, bank, convolve, deconvolve, estimate, filter,
    interaural, reverberation, signal, spectrum,
};
use strum::{IntoStaticStr, VariantArray};
use uom::si::f64::{Frequency, Time};
use uom::si::frequency::hertz;
use uom::si::ratio::ratio;
use uom::si::time::second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Radix {
    #[strum(serialize = "radix-2")]
    Two,
    Mixed,
    Prime,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Statistic {
    Mean,
    Median,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Filtering {
    Forward,
    ZeroPhase,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Inversion {
    Direct,
    Deconvolve,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Acoustics {
    T30,
    Iacc,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x7369_676E_616C_7321;
const SAMPLE_RATE: f64 = 48_000.0;
const SEGMENT: NonZero<usize> = NonZero::new(1024).unwrap();
const FLOOR: f64 = 1.0e-3;
const TONE: f64 = 1.0;
const OCTAVE: NonZero<u8> = NonZero::<u8>::MIN;
const SAMPLES: [usize; 2] = [10_000, 1_000_000];
const CUTOFF: f64 = 3000.0;
const ORDER: NonZero<u8> = NonZero::new(4).unwrap();
const TONES: [(f64, f64); 2] = [(500.0, 1.0), (9000.0, 0.5)];
const BANK_OCTAVES: RangeInclusive<i32> = RangeInclusive { start: -4, last: 3 };

// --- [MODELS] --------------------------------------------------------------------------

struct Periodogram {
    series: Series,
    welch: Welch,
    expected: Vec<f64>,
}

struct Banded {
    spectrum: Spectrum,
    bands: Vec<Band>,
    expected: Vec<f64>,
}

struct Response {
    expected: Vec<f64>,
    series: Series,
    direction: Direction,
    margin: usize,
    tolerance: f64,
}

struct Recording {
    inversion: Inversion,
    excitation: Series,
    kernel: Series,
    captured: Series,
}

struct Impulse {
    acoustics: Acoustics,
    response: Series,
    reverberation: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn series(samples: Array1<f64>) -> Series { Series { rate: must(Rate::try_new(Frequency::new::<hertz>(SAMPLE_RATE))), samples: must(Samples::try_new(samples)) } }

fn band([start, last]: [f64; 2]) -> Band { must(Band::try_new(RangeInclusive { start: Frequency::new::<hertz>(start), last: Frequency::new::<hertz>(last) })) }

const fn sides(bin: usize, length: usize) -> f64 {
    match (bin, 2 * bin == length) {
        (0, _) | (_, true) => 1.0,
        _ => 2.0,
    }
}

fn excitation(length: usize) -> Series {
    let mut rng = ChaCha8Rng::seed_from_u64(SEED);
    series(Array1::from_shape_fn(length, |index| {
        let time = index as f64;
        let envelope = 0.5_f64.mul_add((TAU * time / 1024.0).cos(), 0.5);
        envelope.mul_add(0.35_f64.mul_add((TAU * time / 5.0).cos(), (TAU * time / 97.0).sin()), 0.2_f64.mul_add(rng.random::<f64>() - 0.5, 0.1))
    }))
}

fn fourier(length: usize) -> (Array1<f64>, Array1<Complex<f64>>) {
    let count = length as f64;
    let tones = [(3, 0.75, 0.25_f64), (17, -0.5, 0.125), (length / 3, 0.25, -0.375)];
    let impulses = [(length / 7, 0.75), (length / 2, -1.25), (length - 1, 0.375)];
    let phase = |bin: usize, index: usize| TAU * ((bin * index) % length) as f64 / count;
    let input = Array1::from_shape_fn(length, |index| {
        0.25 + tones.iter().map(|&(bin, cosine, sine)| sine.mul_add(phase(bin, index).sin(), cosine * phase(bin, index).cos())).sum::<f64>()
            + impulses.iter().filter_map(|&(at, amplitude)| (at == index).then_some(amplitude)).sum::<f64>()
    });
    let expected = Array1::from_shape_fn(length / 2 + 1, |bin| {
        let harmonic = tones.iter().filter_map(|&(at, cosine, sine)| (at == bin).then_some(Complex::new(cosine, -sine) * (count / 2.0))).sum::<Complex<f64>>();
        let broadband = impulses.iter().map(|&(at, amplitude)| Complex::cis(-phase(bin, at)) * amplitude).sum::<Complex<f64>>();
        Complex::from(0.25 * count * f64::from(bin == 0)) + harmonic + broadband
    });
    (input, expected)
}

fn recursed(samples: Vec<f64>, [b0, b1, b2]: [f64; 3], [a1, a2]: [f64; 2]) -> Vec<f64> {
    samples
        .into_iter()
        .scan([0.0; 4], |history, sample| {
            let [x1, x2, y1, y2] = *history;
            let output = a2.mul_add(-y2, a1.mul_add(-y1, b2.mul_add(x2, b1.mul_add(x1, b0 * sample))));
            *history = [sample, x1, output, y1];
            Some(output)
        })
        .collect()
}

fn compared(actual: impl IntoIterator<Item = f64>, expected: impl IntoIterator<Item = f64>, tolerance: f64, fact: &'static str) -> Result<(), Refused> {
    iter::zip(actual, expected).try_for_each(|(actual, expected)| Refused::near(actual, expected, tolerance * (1.0 + expected.abs()), fact))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let transforms = iproduct!(Radix::VARIANTS, [1_usize << 10, 1 << 17]).map(|(&radix, scale)| {
        let length = match radix {
            Radix::Two => scale,
            Radix::Mixed => scale / 16 * 15,
            Radix::Prime =>
                must((scale..=2 * scale).find(|&candidate| (2..=candidate.isqrt()).all(|divisor| !candidate.is_multiple_of(divisor))).or_refuse("a prime lies between the scale and its double")),
        };
        Case::new(
            Id::new("fft", radix.into(), Size::new(length.strict_cast::<u64>(), "samples")),
            Throughput::Elements(length.strict_cast::<u64>()),
            move || fourier(length),
            |(input, _)| spectrum(input, Axis(0), []),
            |(input, expected), output| {
                let output = output.as_ref().or_refuse("real FFT transforms the signal")?;
                Refused::equal(output.len(), expected.len(), "FFT returns the half spectrum")?;
                iter::zip(output, expected).try_for_each(|(actual, exact)| Refused::near((actual - exact).norm(), 0.0, 1.0e-9 * (1.0 + exact.norm()), "FFT matches the analytic spectrum"))?;
                let energy = input.iter().map(|sample| sample * sample).sum::<f64>();
                let spectral = output.iter().enumerate().map(|(bin, coefficient)| coefficient.norm_sqr() * sides(bin, input.len())).sum::<f64>() / input.len() as f64;
                Refused::near(spectral, energy, 1.0e-10 * energy, "FFT conserves Parseval energy")?;
                compared(signal(output, Axis(0), input.len(), []).or_refuse("inverse FFT returns the signal")?, input.iter().copied(), 1.0e-9, "inverse FFT returns the signal")?;
                Ok(digest(output.iter().flat_map(|coefficient| [coefficient.re, coefficient.im]).map(f64::to_le_bytes)))
            },
        )
        .pooled()
    });
    let periodograms = iproduct!(Statistic::VARIANTS, [15_usize, 1501]).map(|(&statistic, frames)| {
        Case::new(
            Id::new("welch", statistic.into(), Size::new(frames.strict_cast::<u64>(), "frames")),
            Throughput::Elements((frames * SEGMENT.get()).strict_cast::<u64>()),
            move || {
                let (waveform, transform) = fourier(SEGMENT.get());
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let gains = Vec::from_fn(frames, |frame| 4.0_f64.mul_add(f64::from(frame.is_multiple_of(17)), 0.6 + rng.random::<f64>()));
                let squares = gains.iter().map(|gain| gain.powi(2)).sorted_unstable_by(f64::total_cmp).collect::<Vec<_>>();
                let order = frames.div_ceil(2);
                let (power, average) = match statistic {
                    Statistic::Mean => (squares.iter().sum::<f64>() / frames as f64, Average::Mean),
                    Statistic::Median => (squares[order - 1] / (order..=frames).map(|rank| (rank as f64).recip()).sum::<f64>(), Average::Median),
                };
                Periodogram {
                    series: series(gains.iter().flat_map(|&gain| waveform.iter().map(move |&sample| gain * sample)).collect()),
                    welch: Welch { segment: SEGMENT, taper: Taper::Rectangular, detrend: None, average, .. },
                    expected: transform.iter().enumerate().map(|(bin, coefficient)| sides(bin, SEGMENT.get()) * power * coefficient.norm_sqr() / (SAMPLE_RATE * SEGMENT.get() as f64)).collect(),
                }
            },
            |periodogram| estimate(&periodogram.series, periodogram.welch),
            |periodogram, result| {
                let result = result.as_ref().or_refuse("Welch estimates the power density")?;
                let width = SAMPLE_RATE / SEGMENT.get() as f64;
                Refused::unless(matches!(result.scaling, Scaling::Density) && result.frequencies.len() == periodogram.expected.len(), "Welch keeps the density scaling and bin count")?;
                result.frequencies.iter().enumerate().try_for_each(|(bin, frequency)| Refused::near(frequency.get::<hertz>(), bin as f64 * width, 1.0e-9, "Welch calibrates every bin"))?;
                compared(result.powers.iter().copied(), periodogram.expected.iter().copied(), 1.0e-8, "Welch matches the calibrated analytic power")?;
                Ok(digest(result.powers.iter().map(|power| power.to_le_bytes())))
            },
        )
        .pooled()
    });
    let banded_powers = [1024_usize, 131_072].into_iter().map(|bins| {
        Case::new(
            Id::new("band-power", "octave", Size::new(bins.strict_cast::<u64>(), "bins")),
            Throughput::Elements(bins.strict_cast::<u64>()),
            move || {
                let width = SAMPLE_RATE / (2 * (bins - 1)) as f64;
                let tone = bins / 3;
                let frequencies = Array1::from_shape_fn(bins, |bin| Frequency::new::<hertz>(bin as f64 * width));
                let octaves = must(bands(OCTAVE, band([31.5, 16_000.0])));
                let expected = octaves
                    .iter()
                    .map(|octave| {
                        let count = ((octave.last.get::<hertz>() / width).floor() - (octave.start.get::<hertz>() / width).ceil() + 1.0).max(0.0);
                        FLOOR.mul_add(count, TONE * f64::from(octave.contains(&frequencies[tone]))) * width
                    })
                    .collect();
                let powers = Array1::from_shape_fn(bins, |bin| TONE.mul_add(f64::from(bin == tone), FLOOR));
                Banded { spectrum: Spectrum { frequencies, powers, scaling: Scaling::Density }, bands: octaves, expected }
            },
            |fixture| banded(&fixture.spectrum, &fixture.bands),
            |fixture, powers| {
                Refused::equal(powers.len(), fixture.expected.len(), "band power covers every octave")?;
                compared(powers.iter().copied(), fixture.expected.iter().copied(), 1.0e-9, "band sums hold the floor and the known tone")?;
                Ok(digest(powers.iter().map(|power| power.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let filters = iproduct!(Filtering::VARIANTS, SAMPLES).map(|(&filtering, samples)| {
        Case::new(
            Id::new("iir", filtering.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || match filtering {
                Filtering::Forward => {
                    let series = excitation(samples);
                    let order = ORDER.get();
                    let prewarp = (PI * CUTOFF / SAMPLE_RATE).tan();
                    let expected = (0..order / 2).fold(series.samples.to_vec(), |input, pole| {
                        let damping = 2.0 * (PI * f64::from(2 * pole + 1) / f64::from(2 * order)).sin();
                        let squared = prewarp * prewarp;
                        let normalization = damping.mul_add(prewarp, 1.0) + squared;
                        let feedforward = squared / normalization;
                        recursed(input, [feedforward, 2.0 * feedforward, feedforward], [2.0 * (squared - 1.0) / normalization, (damping.mul_add(-prewarp, 1.0) + squared) / normalization])
                    });
                    Response { expected, series, direction: Direction::Forward, margin: 0, tolerance: 1.0e-9 }
                }
                Filtering::ZeroPhase => {
                    let phase = |frequency: f64, index: usize| (TAU * frequency * index as f64 / SAMPLE_RATE).sin();
                    let weighted = TONES.map(|(frequency, amplitude)| {
                        (frequency, amplitude * (1.0 + ((PI * frequency / SAMPLE_RATE).tan() / (PI * CUTOFF / SAMPLE_RATE).tan()).powi(2 * i32::from(ORDER.get()))).recip())
                    });
                    Response {
                        expected: Vec::from_fn(samples, |index| weighted.iter().map(|&(frequency, amplitude)| amplitude * phase(frequency, index)).sum()),
                        series: series(Array1::from_shape_fn(samples, |index| TONES.iter().map(|&(frequency, amplitude)| amplitude * phase(frequency, index)).sum())),
                        direction: Direction::ZeroPhase,
                        margin: 1000,
                        tolerance: 1.0e-6,
                    }
                }
            },
            |response| filter(&response.series, [Stage::Butterworth { pass: Pass::Low(Frequency::new::<hertz>(CUTOFF)), order: ORDER }], response.direction),
            |response, output| {
                let output = output.as_ref().or_refuse("filter runs")?;
                Refused::unless(output.rate == response.series.rate && output.samples.len() == response.expected.len(), "filter keeps the rate and length")?;
                let kept = response.expected.len() - 2 * response.margin;
                compared(
                    output.samples.iter().copied().skip(response.margin).take(kept),
                    response.expected.iter().copied().skip(response.margin).take(kept),
                    response.tolerance,
                    "filter matches the direct-form reference",
                )?;
                Ok(digest(output.samples.iter().map(|sample| sample.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let banks = SAMPLES.into_iter().map(|samples| {
        Case::new(
            Id::new("iir", "bank", Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || excitation(samples),
            |series| bank(series, OCTAVE, band([63.0, 8000.0]), ORDER, Direction::Forward),
            |series, output| {
                let filtered = output.as_ref().or_refuse("bank filters every band")?;
                Refused::equal(filtered.len(), BANK_OCTAVES.iter().count(), "bank covers every octave band")?;
                let recorded = series.samples.to_vec();
                Iterator::try_collect::<Vec<_>>(&mut iter::zip(filtered, BANK_OCTAVES).map(|(passed, octave)| {
                    let edges = [-0.5, 0.5].map(|half| 1000.0 * 10.0_f64.powf(0.3 * (f64::from(octave) + half)));
                    iter::zip([passed.band.start, passed.band.last], edges)
                        .try_for_each(|(actual, edge)| Refused::near(actual.get::<hertz>(), edge, 1.0e-9 * edge, "bank splits its span at base-ten octaves"))?;
                    let reference = {
                        let order = ORDER.get();
                        let [low, high] = edges.map(|edge| (PI * edge / SAMPLE_RATE).tan());
                        let width = high - low;
                        (0..order / 2)
                            .flat_map(|pole| {
                                let shift = Complex::cis(PI * f64::from(2 * pole + 1 + order) / f64::from(2 * order)) * (width / 2.0);
                                let offset = (shift.powi(2) - low * high).sqrt();
                                [shift + offset, shift - offset]
                            })
                            .fold(recorded.clone(), |input, root| {
                                let (damping, squared) = (-2.0 * root.re, root.norm_sqr());
                                let normalization = 1.0 + damping + squared;
                                let feedforward = width / normalization;
                                recursed(input, [feedforward, 0.0, -feedforward], [2.0 * (squared - 1.0) / normalization, (1.0 - damping + squared) / normalization])
                            })
                    };
                    Refused::equal(passed.series.samples.len(), reference.len(), "bank keeps the series length")?;
                    compared(passed.series.samples.iter().copied(), reference.iter().copied(), 1.0e-9, "bank matches the direct-form band-pass")?;
                    let energy = reference.iter().map(|sample| sample * sample).sum::<f64>() / SAMPLE_RATE;
                    Refused::near(passed.energy, energy, 1.0e-7 * energy, "band energy integrates its series").map(|()| passed.energy)
                }))
                .map(|energies| digest(energies.iter().map(|energy| energy.to_le_bytes())))
            },
        )
        .pooled()
    });
    let convolutions = iproduct!(Inversion::VARIANTS, SAMPLES).map(|(&inversion, samples)| {
        Case::new(
            Id::new("convolution", inversion.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let taps = samples / 16;
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let excitation = Array1::from_shape_fn(samples, |_| rng.random_range(-1.0..1.0));
                let decay = (-5.0 / taps as f64).exp();
                let truncated = decay.powi(taps.strict_cast::<i32>());
                let normalization = (1.0 - decay) / (1.0 - truncated);
                let kernel = Array1::from_shape_fn(taps, |index| normalization * decay.powi(index.strict_cast::<i32>()));
                let sample = |index: usize| excitation.get(index).copied().unwrap_or_default();
                let captured = (0..samples + taps - 1)
                    .scan(0.0, |prior, index| {
                        *prior = decay.mul_add(*prior, truncated.mul_add(-index.checked_sub(taps).map_or(0.0, sample), sample(index)));
                        Some(normalization * *prior)
                    })
                    .collect::<Array1<f64>>();
                Recording { inversion, excitation: series(excitation), kernel: series(kernel), captured: series(captured) }
            },
            |recording| match recording.inversion {
                Inversion::Direct => convolve(&recording.excitation, &recording.kernel, Product::Convolution, Boundary { .. }),
                Inversion::Deconvolve => deconvolve(&recording.captured, &recording.excitation, 0.0),
            },
            |recording, output| {
                let output = output.as_ref().or_refuse("convolution runs")?;
                let length = recording.excitation.samples.len();
                let (lag, expected) = match recording.inversion {
                    Inversion::Direct => (0.0, recording.captured.samples.to_vec()),
                    Inversion::Deconvolve =>
                        (-((length - 1) as f64) / SAMPLE_RATE, iter::repeat_n(0.0, length - 1).chain(recording.kernel.samples.iter().copied()).chain(iter::repeat_n(0.0, length - 1)).collect()),
                };
                let peak = expected.iter().copied().map(f64::abs).fold(0.0, f64::max);
                Refused::unless(output.series.rate == recording.excitation.rate && output.series.samples.len() == expected.len(), "convolution keeps the rate and full length")?;
                Refused::near(output.lag.get::<second>(), lag, 1.0e-12, "convolution reports its lag")?;
                iter::zip(output.series.samples.iter(), &expected).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, 1.0e-8 * peak, "convolution pairs with the direct sum"))?;
                Ok(digest(output.series.samples.iter().map(|sample| sample.to_le_bytes())))
            },
        )
        .pooled()
    });
    let decays = iproduct!(Acoustics::VARIANTS, SAMPLES).map(|(&acoustics, samples)| {
        Case::new(
            Id::new("decay", acoustics.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let reverberation = samples as f64 / SAMPLE_RATE / 2.0;
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let floor: f64 = match acoustics {
                    Acoustics::T30 => 0.0,
                    Acoustics::Iacc => 1.0e-3,
                };
                Impulse {
                    acoustics,
                    response: series(Array1::from_shape_fn(samples, |index| {
                        let envelope = 10.0_f64.powf(-60.0 / 20.0 * index as f64 / SAMPLE_RATE / reverberation);
                        let sign = f64::from(rng.random_bool(0.5)).mul_add(2.0, -1.0);
                        floor.mul_add(3.0_f64.sqrt() * rng.random_range(-1.0..1.0), sign * envelope)
                    })),
                    reverberation,
                }
            },
            |impulse| {
                let truncation = match impulse.acoustics {
                    Acoustics::T30 => None,
                    Acoustics::Iacc => Some(Lundeby { .. }),
                };
                Decay::new(&impulse.response, truncation)
            },
            |impulse, decay| {
                let decay = decay.as_ref().or_refuse("decay integrates the response")?;
                match impulse.acoustics {
                    Acoustics::T30 => Refused::near(
                        reverberation(decay, RangeInclusive { start: -5.0, last: -35.0 }).or_refuse("T30 regression finds the decay")?.time.get::<second>(),
                        impulse.reverberation,
                        1.0e-3 * impulse.reverberation,
                        "T30 recovers the synthetic T60",
                    ),
                    Acoustics::Iacc => Refused::unless(decay.noise.is_some(), "truncation finds the noise floor").and_then(|()| {
                        let window = Range { start: Time::new::<second>(0.0), end: Time::new::<second>(impulse.response.samples.len() as f64 / SAMPLE_RATE) };
                        Refused::near(
                            interaural(decay, &impulse.response, &impulse.response, window).or_refuse("IACC correlates both ears")?.get::<ratio>(),
                            1.0,
                            1.0e-9,
                            "identical ears correlate fully",
                        )
                    }),
                }?;
                Ok(digest(decay.curve.series.samples.iter().map(|level| level.to_le_bytes())))
            },
        )
    });
    transforms.chain(periodograms).chain(banded_powers).chain(filters).chain(banks).chain(convolutions).chain(decays)
}
