using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WarpMaps {
    internal static Seq<Seq<WarpSample>> Groups(Seq<WarpSample> samples)
        => samples.Filter(static sample => sample.Gains != Vector4.Zero).Fold(Seq<Seq<WarpSample>>(), static (groups, sample) =>
            groups.Last.Filter(open => open.Count < (int)InternalMetalTypes.warp_group_samples && Grouped(sample) && Grouped(open[0]))
                .Map(open => groups.Init.Add(open.Add(sample))).IfNone(() => groups.Add([sample])));

    internal static Fin<KernelDispatch> Encode(PixelPass.Warped warped)
        => from samples in warped.Samples.Filter(static sample => sample.Gains != Vector4.Zero).TraverseM(sample =>
               from map in Prepared(warped.Input, sample.Map)
               let record = Parameters.Of(new Warp_sample_parameters { gains = sample.Gains }).Record(map.Steps)
               select (Record: record, Work: WarpCost(sample.Map, map.Work, map.FinalReads, warped.Share))).As()
           let arguments = Parameters.Of(bind => new Warped_parameters {
               share = warped.Share.IsVarying ? warped.Share.Parameters(plane => bind(plane)) : new metal_varying_parameters { value = warped.Share.Value },
               weight = warped.Weight, samples = (uint)samples.Count,
           })
           select arguments.Record(samples.Map(static sample => sample.Record))
               .Called(samples.Count > 1 ? "warped_group" : "warped", taps: samples.Sum(static sample => sample.Work));

    internal static Fin<KernelDispatch> Encode(PixelPass.Placed placed)
        => Coordinates(new St_map_parameters { open = placed.Open.Flag, raw = placed.Probe.IsSome.Flag, offset = placed.Probe.IfNone(Vector2.Zero) }, placed.Map,
            prefix => new PixelPass.Placed(placed.Input, prefix) { Probe = Some(placed.Probe.IfNone(Vector2.Zero)), Open = false });

    internal static Fin<Work> Encode(ProceduralField.STMap field, PixelExtent extent)
        => Coordinates(new St_map_parameters { width = (uint)field.Source.Width, height = (uint)field.Source.Height, open = field.Open.Flag, raw = (!field.Normalized).Flag },
            field.Map, prefix => new PixelPass.Generated(extent, new ProceduralField.STMap(prefix, extent) { Normalized = false }))
            .Map<Work>(static dispatch => new Work.Kernel(dispatch));

    private static Fin<KernelDispatch> Coordinates(St_map_parameters record, CoordinateMap map, Func<CoordinateMap, PixelPass> preceding) {
        (Seq<CoordinateMap> prefix, Seq<CoordinateMap> suffix) = Sections(map, includeField: true);
        Parameters coordinates = prefix.IsEmpty ? Parameters.Of(record) : Parameters.Of(bind => record with { previous = bind(preceding(Composed(prefix))) });
        return Lower(Composed(suffix)).Map(lowered => coordinates.Record(Parameters.NoArguments.Record(lowered.Steps)).Called("st_map", taps: lowered.Work));
    }

    private static Fin<(Seq<Parameters> Steps, long Work, long FinalReads)> Prepared(PixelPass frame, CoordinateMap map) {
        (Seq<CoordinateMap> prefix, Seq<CoordinateMap> suffix) = Sections(map, includeField: false);
        return prefix.IsEmpty ? Lower(map) : Placed(Composed(prefix));

        Fin<(Seq<Parameters>, long, long)> Placed(CoordinateMap section) {
            PixelPass Probe(Vector2 offset) => new PixelPass.Placed(frame, section) { Probe = Some(offset) };
            bool nearest = map.Sampler.Sampling == Sampling.Nearest;
            Parameters points = Parameters.Of(bind => new Placed_map_parameters {
                map = Header(section) with { kind = Coordinate_map_code.placed },
                center = bind(Probe(Vector2.Zero)),
                left = nearest ? default : bind(Probe(-0.5f * Vector2.UnitX)),
                right = nearest ? default : bind(Probe(0.5f * Vector2.UnitX)),
                top = nearest ? default : bind(Probe(-0.5f * Vector2.UnitY)),
                bottom = nearest ? default : bind(Probe(0.5f * Vector2.UnitY)),
            });
            return suffix.IsEmpty ? (Seq(points), 1L, Texels(section))
                : Lower(Composed(suffix)).Map(tail => (points.Cons(tail.Steps), tail.Work + 1L, tail.FinalReads));
        }
    }

    private static bool Turbulent(CoordinateMap map) => map is CoordinateMap.Displaced { Field: Turbulence };

    private static (Seq<CoordinateMap> Prefix, Seq<CoordinateMap> Suffix) Sections(CoordinateMap map, bool includeField) {
        Seq<CoordinateMap> empty = [];
        (Seq<CoordinateMap> prefix, Seq<CoordinateMap> field, Seq<CoordinateMap> tail) = Components([map], []).Run()
            .Fold((Prefix: empty, Field: empty, Tail: empty), (held, step) => Turbulent(step) || held.Tail.Count >= (int)InternalMetalTypes.warp_map_limit / 2 - 1
                ? (held.Prefix + held.Field, held.Tail.Add(step), empty) : (held.Prefix, held.Field, held.Tail.Add(step)));
        return includeField ? (prefix, field + tail) : (prefix + field, tail);
    }

    private static CoordinateMap Composed(Seq<CoordinateMap> parts)
        => parts.Tail.Fold(parts[0], static (before, after) => new CoordinateMap.Composed(after, before));

    private static bool Grouped(WarpSample sample)
        => 2 * int.Max(1, sample.Map.Sampler.Sampling.Reach) + 1 <= (int)InternalMetalTypes.warp_group_axis
            && Components([sample.Map], []).Run() is { Count: <= (int)InternalMetalTypes.warp_group_maps } parts
            && !parts.Exists(Turbulent)
            && ImageReads(parts[^1]) is 1L;

    private static long Wavelengths(CoordinateMap.Gradient gradient) => gradient.Dispersion is 0f ? 1L : ShadingTypes.metal_spectral_visible_wavelengths;

    private static long ImageReads(CoordinateMap map)
        => map switch {
            CoordinateMap.Composed composed => ImageReads(Components([composed], []).Run()[^1]),
            CoordinateMap.Gradient gradient => gradient.Light.IsSome ? 2L * Wavelengths(gradient) + 1L : Wavelengths(gradient),
            CoordinateMap.Displaced { Field: PolarCoordinates { ToRectangular: false, Feather.Revolutions: > 0d } } => 2L,
            CoordinateMap.STMap or CoordinateMap.Offsets or CoordinateMap.Planar or CoordinateMap.Reprojection or CoordinateMap.Displaced or CoordinateMap.Shaken => 1L,
        };

    private static Trampoline<Seq<CoordinateMap>> Components(Seq<CoordinateMap> pending, Seq<CoordinateMap> steps)
        => pending switch {
            [] => Trampoline.Pure(steps),
            [CoordinateMap.Composed pair, ..] => Trampoline.More(() => Components(pair.First.Cons(pair.Second.Cons(pending.Tail)), steps)),
            [var next, ..] => Trampoline.More(() => Components(pending.Tail, next.Cons(steps))),
        };

    private static long WarpCost(CoordinateMap map, long trace, long sample, VaryingNumber share) {
        long reads = ImageReads(map);
        double limit = double.Min(2d * map.Sampler.Sampling.Reach + 1d, double.Floor(double.Sqrt(InternalMetalTypes.warp_axis_limit * InternalMetalTypes.warp_axis_limit / reads)));
        long footprint = map is CoordinateMap.Planar { Homography: { M14: 0f, M24: 0f, M44: > 0f } matrix }
            && share is { Value: 1f, IsVarying: false }
            ? Axis(matrix.M11, matrix.M12, matrix.M44) * Axis(matrix.M21, matrix.M22, matrix.M44)
            : (long)(limit * limit);
        long traces = map.Sampler.Sampling == Sampling.Nearest ? 1L : 5L;
        long coverage = share.IsVarying ? long.Max(9L, 4L * (traces is 1L ? 1L : traces + footprint)) : 0L;
        return traces * trace + footprint * sample + coverage;

        long Axis(float x, float y, float divisor) => long.CreateSaturating(double.Clamp(double.Ceiling(double.Hypot(x, y) / divisor), 1d, limit));
    }

    private static Map_parameters Header(CoordinateMap map)
        => new() { sampling = map.Sampler.Sampling.Code, across = map.Sampler.Across.Code, down = map.Sampler.Down.Code, reach = map.Sampler.Sampling.Reach };

    private static long Support(Sampling sampling) => long.Max(1L, 4L * sampling.Reach * sampling.Reach);

    private static long Texels(CoordinateMap map)
        => map.Sampler.Sampling == Sampling.Linear && map.Sampler.Across == map.Sampler.Down && map.Sampler.Across != WrapMode.Black ? 1L : Support(map.Sampler.Sampling);

    private static Fin<(Seq<Parameters> Steps, long Work, long FinalReads)> Lower(CoordinateMap map) {
        long window = Support(map.Sampler.Sampling);
        long read = Texels(map);
        Map_parameters header = Header(map);
        return map switch {
            CoordinateMap.Composed composed => Components([composed], []).Run().TraverseM(Lower).As()
                .Map(parts => (parts.Bind(static part => part.Steps), parts.Sum(static part => part.Work), parts[^1].FinalReads)),
            CoordinateMap.STMap st => (Seq(Parameters.Of(bind => new St_map_map_parameters {
                map = header with { kind = Coordinate_map_code.st_map }, coordinates = bind(st.Coordinates),
            })), map.Sampler.Across == WrapMode.Periodic || map.Sampler.Down == WrapMode.Periodic ? 5L : 4L, read),
            CoordinateMap.Offsets offsets => (Seq(Parameters.Of(bind => new Offsets_map_parameters {
                map = header with { kind = Coordinate_map_code.offsets }, plane = bind(offsets.Plane), gain = offsets.Gain,
            })), window, read),
            CoordinateMap.Gradient gradient => (Seq(Parameters.Of(bind => new Gradient_map_parameters {
                map = header with { kind = Coordinate_map_code.gradient }, slopes = bind(new PixelPass.Filtered(gradient.Height, new ImageFilter.Slopes())), gain = gradient.Gain,
                plane = gradient.Plane.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                light = gradient.Light.Map(light => bind(light)).IfNone(default(metal_table_texture)),
                refraction = gradient.Refraction, dispersion = gradient.Dispersion,
            })), (gradient.Plane.IsSome ? 2L : 1L) * window,
                Wavelengths(gradient) * (read + (gradient.Light.IsSome ? window : 0L)) + (gradient.Light.IsSome ? read : 0L)),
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
            CoordinateMap.Displaced displaced => Moved(displaced, header, read),
            CoordinateMap.Shaken shaken => PixelExtent.Validated(1, 1).Map(texel => (Seq(Parameters.Of(bind => new Posed_map_parameters {
                map = header with { kind = Coordinate_map_code.posed },
                pose = bind(new PixelPass.Kernel(new PixelKernel<Shake_pose>(
                    new Shake_pose { shake = shaken.Shake.Parameters(HashSeed.Of<Shake>(shaken.Shake.Seed).Parameters()), time = shaken.Time }, 8L * (1L + (long)float.Ceiling(shaken.Shake.Octaves.Detail))), [], texel)),
                motion = shaken.Motion, placed = shaken.Placed,
            })), 1L, read)),
        };
    }

    private static Fin<Option<PixelPass>> Window(Projection lens)
        => lens is Projection.Fitted fitted
            ? PixelExtent.Validated(int.Max(fitted.Extent.Width, fitted.Extent.Height) + 1, 4).Map(extent => Some<PixelPass>(new PixelPass.Filtered(
                new PixelPass.Kernel(new PixelKernel<Fitted_edges>(new Fitted_edges { lens = fitted.Distorted.Parameters() }), [], extent), new ImageFilter.RowMinimum())))
            : Option<PixelPass>.None;

    private static Fin<(Seq<Parameters> Steps, long Work, long FinalReads)> Moved(CoordinateMap.Displaced displaced, Map_parameters header, long read) {
        return displaced.Field switch {
            PolarCoordinates polar => (Seq(Parameters.Of(new Polar_map_parameters {
                map = header with { kind = Coordinate_map_code.polar },
                inverse = (!polar.ToRectangular).Flag, center = polar.Center, feather = (float)polar.Feather.Revolutions,
            })), 1L, ImageReads(displaced) * read),
            Twirl twirl => Step(Displacement_code.twirl, Parameters.Of(twirl.Parameters()), 1L),
            Bulge bulge => Step(Displacement_code.bulge, Parameters.Of(bulge.Parameters()), 1L),
            WaveWarp wave => Step(Displacement_code.wave, Parameters.Of(new Wave_parameters {
                profile = wave.Profile.Code, count = wave.Count, wavelength = new Vector2(wave.MinWavelength, wave.MaxWavelength),
                amplitude = new Vector2(wave.MinAmplitude, wave.MaxAmplitude), amount = wave.Amount,
                direction = (float)wave.Direction.Radians, spread = (float)wave.Spread.Radians,
                shift = (float)wave.Phase.Revolutions - wave.Rate * (float)displaced.Time, decay = wave.Decay,
                turn = wave.Ring.Map(static turn => (float)turn.Radians).IfNone(0f), radius = wave.Ring.Map(_ => (float)wave.Radius).IfNone(0f),
                seed = HashSeed.Of<WaveWarp>(wave.Seed).Parameters(),
            }), long.Max(wave.Count, 1)),
            Turbulence turbulence => turbulence.Noise.Parameters(displaced.Time)
                .Map(source => Step(Displacement_code.turbulence, Parameters.Of(new Turbulence_parameters {
                    source = source, amount = turbulence.Amount, seed = HashSeed.Of<Turbulence>(turbulence.Seed).Parameters(),
                }), (source is { basis: metal_noise_basis_code.perlin, perlin.fractal: metal_fractal_code.fbm } ? 2L : 4L) * source.Units)),
            BrushStroke stroke => Step(Displacement_code.brush, Parameters.Of(new Brush_stroke {
                travel = stroke.Travel, radius = stroke.Radius, pressure = stroke.Pressure, turn = (float)stroke.Turn.Radians, falloff = stroke.Falloff,
            }), 1L),
            EdgeCurl edges => Step(Displacement_code.edge_curl, Parameters.Of(new Edge_curl {
                half_height = 0.5f * displaced.Frame.Height / displaced.Frame.ShortSide, band = edges.Band, curl = edges.Curl, pinch = edges.Pinch,
            }), 1L),
            Kaleidoscope kaleidoscope => Step(Displacement_code.kaleidoscope, Parameters.Of(kaleidoscope.Parameters()), 1L),
        };

        (Seq<Parameters> Steps, long Work, long FinalReads) Step(Displacement_code field, Parameters value, long work)
            => (Seq(Parameters.Of(new Displacement_map_parameters {
                map = header with { kind = Coordinate_map_code.displacement }, center = displaced.Field.Center, field = field,
            }).Record(value)), work, read);
    }
}
