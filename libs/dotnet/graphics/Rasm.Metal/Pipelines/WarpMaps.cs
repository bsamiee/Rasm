using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WarpMaps {
    internal static Seq<Seq<WarpSample>> Groups(Seq<WarpSample> samples)
        => samples.Filter(static sample => sample.Gains != Vector4.Zero).Fold(Seq<Seq<WarpSample>>(), static (groups, sample) =>
            groups.Last.Filter(open => open.Count < (int)InternalMetalTypes.warp_group_samples && Grouped(sample) && Grouped(open[0]))
                .Map(open => groups.Init.Add(open.Add(sample))).IfNone(() => groups.Add([sample])));

    internal static Fin<KernelDispatch> Encode(PixelPass.Warped warped)
        => from samples in warped.Samples.Filter(static sample => sample.Gains != Vector4.Zero).TraverseM(sample =>
               from map in Lower(Baked(map => new PixelPass.Placed(warped.Input, map), sample.Map, kept: 0))
               let record = Parameters.Of(new Warp_sample_parameters { gains = sample.Gains }).Record(map.Steps)
               let trace = map.Work + (warped.Share.IsVarying ? 4L : 0L)
               select (Record: record, Work: WarpCost(sample.Map, trace, map.FinalReads, warped.Share))).As()
           let arguments = Parameters.Of(bind => new Warped_parameters {
               share = warped.Share.IsVarying ? warped.Share.Parameters(plane => bind(plane)) : new metal_varying_parameters { value = warped.Share.Value },
               weight = warped.Weight, samples = (uint)samples.Count,
           })
           select arguments.Record(samples.Map(static sample => sample.Record))
               .Called(samples.Count > 1 ? "warped_group" : "warped", taps: samples.Sum(static sample => sample.Work));

    internal static Fin<KernelDispatch> Encode(PixelPass.Placed placed)
        => Coordinates(new St_map_parameters { open = 1u }, map => new PixelPass.Placed(placed.Input, map), placed.Map);

    internal static Fin<Work> Encode(ProceduralField.STMap field, PixelExtent extent)
        => Coordinates(new St_map_parameters { width = (uint)field.Source.Width, height = (uint)field.Source.Height, open = field.Open.Flag },
                map => new PixelPass.Generated(extent, new ProceduralField.STMap(map, extent) { Open = true }), field.Map)
            .Map<Work>(static dispatch => new Work.Kernel(dispatch));

    private static Fin<KernelDispatch> Coordinates(St_map_parameters record, Func<CoordinateMap, PixelPass> placed, CoordinateMap map)
        => Lower(Baked(placed, map, kept: 1)).Map(lowered =>
            Parameters.Of(record).Record(Parameters.NoArguments.Record(lowered.Steps)).Called("st_map", taps: lowered.Work));

    private static CoordinateMap Baked(Func<CoordinateMap, PixelPass> placed, CoordinateMap map, int kept) {
        Seq<CoordinateMap> parts = Components([map], []).Run().Strict();
        Seq<int> turbulent = parts.Map(static (part, index) => (part, index)).Filter(static held => held.part is CoordinateMap.Displacement { Field: Displacement.Turbulence })
            .Map(static held => held.index).Strict();
        return turbulent.Count <= kept ? map : Composed(
            new CoordinateMap.STMap(placed(Composed(parts.Take(turbulent[^(kept + 1)] + 1))), parts[turbulent[^(kept + 1)]].Sampling, parts[turbulent[^(kept + 1)]].Wrap)
                .Cons(parts.Skip(turbulent[^(kept + 1)] + 1)));
    }

    private static CoordinateMap Composed(Seq<CoordinateMap> parts)
        => parts.Tail.Fold(parts[0], static (applied, next) => new CoordinateMap.Composed(First: next, Second: applied));

    private static bool Grouped(WarpSample sample)
        => 2 * int.Max(1, sample.Map.Sampling.Reach) + 1 <= (int)InternalMetalTypes.warp_group_axis
            && Components([sample.Map], []).Run() is { Count: <= (int)InternalMetalTypes.warp_group_maps } parts
            && parts[^1] switch {
                CoordinateMap.Gradient gradient => gradient.Light.IsNone && gradient.Dispersion is 0f,
                CoordinateMap.Polar polar => !polar.Inverse || polar.Feather.Revolutions <= 0,
                _ => true,
            };

    private static Trampoline<Seq<CoordinateMap>> Components(Seq<CoordinateMap> pending, Seq<CoordinateMap> steps)
        => pending switch {
            [] => Trampoline.Pure(steps),
            [CoordinateMap.Composed pair, ..] => Trampoline.More(() => Components(pair.First.Cons(pair.Second.Cons(pending.Tail)), steps)),
            [var next, ..] => Trampoline.More(() => Components(pending.Tail, next.Cons(steps))),
        };

    private static long WarpCost(CoordinateMap map, long trace, long sample, VaryingNumber share) {
        double limit = 2d * int.Max(1, map.Sampling.Reach) + 1d;
        long footprint = map is CoordinateMap.Planar { Homography: { M14: 0f, M24: 0f, M44: > 0f } matrix }
            && share is { Value: 1f, IsVarying: false }
            ? Axis(matrix.M11, matrix.M12, matrix.M44) * Axis(matrix.M21, matrix.M22, matrix.M44)
            : (long)(limit * limit);
        return map.Sampling == Sampling.Nearest ? trace + sample
            : 5L * trace + footprint * sample;

        long Axis(float x, float y, float divisor) => long.CreateSaturating(double.Clamp(double.Ceiling(double.Hypot(x, y) / divisor), 1d, limit));
    }

    private static Fin<(Seq<Parameters> Steps, long Work, long FinalReads)> Lower(CoordinateMap map) {
        Sampling sampling = map.Sampling;
        long window = long.Max(1L, 4L * sampling.Reach * sampling.Reach);
        long read = sampling == Sampling.Linear && map.Wrap.Across == map.Wrap.Down && map.Wrap.Across != WrapMode.Black ? 1L : window;
        Map_parameters header = new() {
            sampling = sampling.Code,
            across = map.Wrap.Across.Code, down = map.Wrap.Down.Code, reach = sampling.Reach,
        };
        return map switch {
            CoordinateMap.Composed composed => Components([composed], []).Run().TraverseM(Lower).As()
                .Map(parts => (parts.Bind(static part => part.Steps), parts.Sum(static part => part.Work), parts[^1].FinalReads)),
            CoordinateMap.STMap st => (Seq(Parameters.Of(bind => new St_map_map_parameters {
                map = header with { kind = Coordinate_map_code.st_map }, coordinates = bind(st.Coordinates),
            })), map.Wrap.Across == WrapMode.Periodic || map.Wrap.Down == WrapMode.Periodic ? 5L : 4L, read),
            CoordinateMap.Offsets offsets => (Seq(Parameters.Of(bind => new Offsets_map_parameters {
                map = header with { kind = Coordinate_map_code.offsets }, plane = bind(offsets.Plane), gain = offsets.Gain,
            })), window, read),
            CoordinateMap.Gradient gradient => (Seq(Parameters.Of(bind => new Gradient_map_parameters {
                map = header with { kind = Coordinate_map_code.gradient }, slopes = bind(new PixelPass.Filtered(gradient.Height, new ImageFilter.Slopes())), gain = gradient.Gain,
                plane = gradient.Plane.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                light = gradient.Light.Map(light => bind(light)).IfNone(default(metal_table_texture)),
                refraction = gradient.Refraction, dispersion = gradient.Dispersion,
            })), (gradient.Plane.IsSome ? 2L : 1L) * window,
                (gradient.Dispersion is 0f ? 1L : 3L) * (read + (gradient.Light.IsSome ? window : 0L)) + (gradient.Light.IsSome ? read : 0L)),
            CoordinateMap.Planar planar => (Seq(Parameters.Of(new Planar_map_parameters {
                map = header with { kind = Coordinate_map_code.planar }, homography = planar.Homography,
            })), 1L, read),
            CoordinateMap.Reprojection reprojection =>
                from output in Window(reprojection.Output)
                from input in Window(reprojection.Input)
                select (Seq(Parameters.Of(bind => new Reprojection_map_parameters {
                    map = header with { kind = Coordinate_map_code.reprojection },
                    output = reprojection.Output.Parameters(), input = reprojection.Input.Parameters(), turn = reprojection.Turn,
                    output_window = output.Map(pass => bind(pass)).IfNone(default(metal_table_texture)),
                    input_window = input.Map(pass => bind(pass)).IfNone(default(metal_table_texture)),
                })), 1L + 4L * (output.IsSome.Flag + input.IsSome.Flag), read),
            CoordinateMap.Displacement displacement =>
                from field in Lower(displacement.Field)
                let record = Parameters.Of(new Displacement_map_parameters {
                    map = header with { kind = Coordinate_map_code.displacement }, center = displacement.Center, field = field.Code,
                }).Record(field.Value)
                select (Seq(record), field.Work, read),
            CoordinateMap.Polar polar => (Seq(Parameters.Of(new Polar_map_parameters {
                map = header with { kind = Coordinate_map_code.polar },
                inverse = polar.Inverse.Flag, center = polar.Center, feather = (float)polar.Feather.Revolutions,
            })), 1L, (polar.Inverse && polar.Feather.Revolutions > 0 ? 2L : 1L) * read),
            CoordinateMap.Shaken shaken => PixelExtent.Validated(1, 1).Map(texel => (Seq(Parameters.Of(bind => new Posed_map_parameters {
                map = header with { kind = Coordinate_map_code.posed },
                pose = bind(new PixelPass.Kernel(new PixelKernel<Shake_pose>(
                    new Shake_pose { shake = shaken.Shake.Parameters(), time = shaken.Time }, 8L * (1L + (long)float.Ceiling(shaken.Shake.Octaves.Detail))), [], texel)),
                motion = shaken.Motion, placed = shaken.Placed,
            })), 1L, read)),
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
                profile = wave.Profile.Code, count = wave.Count, wavelength = new Vector2(wave.Wavelength.Low, wave.Wavelength.High),
                amplitude = new Vector2(wave.Amplitude.Low, wave.Amplitude.High), amount = wave.Amount, direction = wave.Direction, spread = wave.Spread, shift = wave.Shift,
                decay = wave.Decay, turn = wave.Rings.Map(static ring => (float)ring.Turn.Radians).IfNone(0f),
                radius = wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f), seed = wave.Seed.Parameters(),
            }), long.Max(wave.Count, 1)),
            Displacement.Turbulence turbulence => turbulence.Source.Parameters(turbulence.Time)
                .Map(source => (Displacement_code.turbulence, Parameters.Of(new Turbulence_parameters {
                    source = source, amount = turbulence.Amount, seed = turbulence.Seed.Parameters(),
                }), (source is { basis: metal_noise_basis_code.perlin, perlin.fractal: metal_fractal_code.fbm } ? 2L : 4L) * source.Units)),
            Displacement.Brush brush => (Displacement_code.brush, Parameters.Of(brush.Parameters()), 1L),
            Displacement.EdgeCurl edges => (Displacement_code.edge_curl, Parameters.Of(edges.Parameters()), 1L),
            Displacement.Kaleidoscope kaleidoscope => (Displacement_code.kaleidoscope, Parameters.Of(kaleidoscope.Parameters()), 1L),
        };
}
