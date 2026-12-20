using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WarpMaps {
    internal static Fin<KernelDispatch> Encode(PixelPass.Warped warped)
        => from samples in warped.Samples.TraverseM(static sample =>
               from map in Lower(sample.Map)
               let record = Parameters.Of(new Warp_sample_parameters { gains = sample.Gains }).Record(map.Steps)
               select (Record: record, Work: map.Work + map.FinalReads)).As()
           let arguments = Parameters.Of(bind => new Warped_parameters {
               share = warped.Share.Parameters(plane => bind(plane)), samples = (uint)samples.Count,
           })
           select arguments.Record(samples.Map(static sample => sample.Record)).Called(warped, taps: samples.Sum(static sample => sample.Work));

    internal static Fin<Work> Encode(ProceduralField.STMap field)
        => from map in Lower(field.Map)
           let arguments = Parameters.Of(new St_map_parameters { width = (uint)field.Source.Width, height = (uint)field.Source.Height })
           select (Work)new Work.Kernel(arguments.Record(Parameters.NoArguments.Record(map.Steps)).Called(field, taps: map.Work));

    private static Trampoline<Seq<CoordinateMap>> Components(Seq<CoordinateMap> pending, Seq<CoordinateMap> steps)
        => pending switch {
            [] => Trampoline.Pure(steps),
            [CoordinateMap.Composed pair, ..] => Trampoline.More(() => Components(pair.First.Cons(pair.Second.Cons(pending.Tail)), steps)),
            [var next, ..] => Trampoline.More(() => Components(pending.Tail, next.Cons(steps))),
        };

    private static Fin<(Seq<Parameters> Steps, long Work, long FinalReads)> Lower(CoordinateMap map) {
        Sampling sampling = map.Sampling;
        long window = long.Max(1L, 4L * sampling.Reach * sampling.Reach);
        Map_parameters header = new() {
            sampling = sampling.Map(
                nearest: metal_sampling_code.nearest, linear: metal_sampling_code.linear, cubic: metal_sampling_code.cubic, lanczos: metal_sampling_code.lanczos),
            across = map.Wrap.Across.Code(), down = map.Wrap.Down.Code(), reach = sampling.Reach,
        };
        return map switch {
            CoordinateMap.Composed composed => Components([composed], []).Run().TraverseM(Lower).As()
                .Map(parts => (parts.Bind(static part => part.Steps), parts.Sum(static part => part.Work), parts[^1].FinalReads)),
            CoordinateMap.STMap st => (Seq(Parameters.Of(bind => new St_map_map_parameters {
                map = header with { kind = Coordinate_map_code.st_map }, coordinates = bind(st.Coordinates),
            })), 4L, window),
            CoordinateMap.Offsets offsets => (Seq(Parameters.Of(bind => new Offsets_map_parameters {
                map = header with { kind = Coordinate_map_code.offsets }, plane = bind(offsets.Plane), gain = offsets.Gain,
            })), window, window),
            CoordinateMap.Gradient gradient => (Seq(Parameters.Of(bind => new Gradient_map_parameters {
                map = header with { kind = Coordinate_map_code.gradient }, height = bind(gradient.Height), gain = gradient.Gain,
                plane = gradient.Plane.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                light = gradient.Light.Map(light => bind(light)).IfNone(default(metal_table_texture)),
                refraction = gradient.Refraction, dispersion = gradient.Dispersion,
            })), (gradient.Plane.IsSome ? 9L : 8L) * window,
                (gradient.Light.IsNone ? 1L : gradient.Dispersion is 0f ? 3L : 7L) * window),
            CoordinateMap.Planar planar => (Seq(Parameters.Of(new Planar_map_parameters {
                map = header with { kind = Coordinate_map_code.planar }, homography = planar.Homography,
            })), 1L, window),
            CoordinateMap.Reprojection reprojection =>
                from output in Window(reprojection.Output)
                from input in Window(reprojection.Input)
                select (Seq(Parameters.Of(bind => new Reprojection_map_parameters {
                    map = header with { kind = Coordinate_map_code.reprojection },
                    output = reprojection.Output.Parameters(), input = reprojection.Input.Parameters(), turn = reprojection.Turn,
                    output_window = output.Map(pass => bind(pass)).IfNone(default(metal_table_texture)),
                    input_window = input.Map(pass => bind(pass)).IfNone(default(metal_table_texture)),
                })), 1L, window),
            CoordinateMap.Displacement displacement =>
                from field in Lower(displacement.Field)
                let record = Parameters.Of(new Displacement_map_parameters {
                    map = header with { kind = Coordinate_map_code.displacement }, center = displacement.Center, field = field.Code,
                }).Record(field.Value)
                select (Seq(record), field.Work, window),
            CoordinateMap.Polar polar => (Seq(Parameters.Of(new Polar_map_parameters {
                map = header with { kind = Coordinate_map_code.polar },
                inverse = polar.Inverse.Flag, center = polar.Center, feather = (float)polar.Feather.Revolutions,
            })), 1L, (polar.Inverse && polar.Feather.Revolutions > 0 ? 2L : 1L) * window),
            CoordinateMap.Shaken shaken => (Seq(Parameters.Of(new Shaken_map_parameters {
                map = header with { kind = Coordinate_map_code.shaken },
                shake = shaken.Shake.Parameters(), time = shaken.Time, motion = shaken.Motion, placed = shaken.Placed,
            })), 1L, window),
        };
    }

    private static Fin<Option<PixelPass>> Window(Projection lens)
        => lens is Projection.Fitted fitted
            ? PixelExtent.Validated(int.Max(fitted.Extent.Width, fitted.Extent.Height) + 1, 4).Map(extent => Some<PixelPass>(new PixelPass.Filtered(
                new PixelPass.Kernel(new PixelKernel<Fitted_edges>(new Fitted_edges { lens = fitted.Distorted.Parameters() }), [], extent), new ImageFilter.RowMinimum())))
            : Option<PixelPass>.None;

    private static Fin<(Displacement_code Code, Parameters Value, long Work)> Lower(Displacement field)
        => field switch {
            Displacement.Twirl twirl => (Displacement_code.twirl, Parameters.Of(twirl.Parameters()), 1L),
            Displacement.Bulge bulge => (Displacement_code.bulge, Parameters.Of(bulge.Parameters()), 1L),
            Displacement.Wave wave => (Displacement_code.wave, Parameters.Of(new Wave_parameters {
                profile = wave.Profile.Code(), count = wave.Count, wavelength = new Vector2(wave.Wavelength.Low, wave.Wavelength.High),
                amplitude = new Vector2(wave.Amplitude.Low, wave.Amplitude.High), amount = wave.Amount, direction = wave.Direction, spread = wave.Spread, shift = wave.Shift,
                decay = wave.Decay, turn = wave.Rings.Map(static ring => (float)ring.Turn.Radians).IfNone(0f),
                radius = wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f), seed = wave.Seed.Parameters(),
            }), long.Max(wave.Count, 1)),
            Displacement.Turbulence turbulence => turbulence.Source.Parameters(turbulence.Time)
                .Map(source => (Displacement_code.turbulence, Parameters.Of(new Turbulence_parameters {
                    source = source, amount = turbulence.Amount, seed = turbulence.Seed.Parameters(),
                }), 1L + 2L * (long)float.Ceiling(source.octaves.detail))),
            Displacement.Kaleidoscope kaleidoscope => (Displacement_code.kaleidoscope, Parameters.Of(kaleidoscope.Parameters()), 1L),
        };
}
