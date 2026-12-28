using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Populations {
    private const int MostTiles = 1 << 10;
    private const int PitchesPerTile = 8;

    private static readonly Vector2 s_down = new(1f, -1f);

    // --- [PICTURES]

    [Description("The elements over nothing. What is behind them is laid under the picture this makes")]
    internal static Fin<Work> Encode(ProceduralField.PopulationLayer layer, PixelExtent extent)
        => from visits in Visits(layer, 1d / layer.Window.Map(static held => held.Extent).IfNone(extent).ShortSide)
           from outline in layer.Outline.Traverse(static held => DistanceProgram.Of(held.Field, Matrix3x2.CreateScale(s_down))).As()
           let followed = Seq((Places: Some(layer.Points.Elements), Name: nameof(metal_population_parameters.elements)), (layer.Points.Clusters.Map(static held => held.Places), nameof(metal_population_parameters.clusters)))
               .Fold(new FieldGraph<Picture> { Time = (float)layer.Points.Elements.Time }, static (graph, row) => row.Places.Fold(graph, (held, places) => Followed(held, places, (int)Marshal.OffsetOf<metal_population_parameters>(row.Name))))
           from drawn in DrawnEffect.Of(ShaderFunction.EffectPopulationLayer, ShaderFunction.EffectPopulationLayerVaried, bind => Record(layer, outline.Map(static held => held.Header).IfNone(default(metal_field_program_parameters)), plane => bind(plane)), followed,
               DrawnEffect.Inks([.. layer.Colors.Samples, layer.Ink]), layer.Window.Map(held => (extent, held.Extent, held.Origin)), outline.Map(KernelRecord.Walked).IfNone([]))
           select (Work)new Work.Kernel(drawn, [new Picture.Filtered(KernelRecord.Clear, new ImageFilter.Scale(extent, Sampling.Linear))]);

    private static effect_population_layer Record(ProceduralField.PopulationLayer layer, metal_field_program_parameters program, Func<Picture, metal_table_texture> bind)
        => new() {
            population = Downward(layer.Points.Parameters(bind), Vector2.Transform(layer.Center, Matrix3x2.CreateRotation(-(float)layer.Turn.Radians))),
            turn = -(float)double.Ieee754Remainder((double)layer.Turn.Radians, double.Tau),
            sprite = new population_sprite {
                program = program, style = layer.Style.Map(held => held.Style.Parameters(Matrix3x2.Identity, layer.Points.Elements.Seed, held.Band)).IfNone(() => new Shape_layer { edge = NoiseSource.Default.Field(1f, layer.Points.Elements.Seed) }),
                lens = layer.Lens.Map(static lens => new population_lens {
                    iris = lens.Aperture.Parameters(), defocus = lens.Defocus, focus = lens.Focus, spread = lens.Spread, fringe = lens.Fringe, clipping = lens.Clipping, rim = lens.Rim, rim_width = lens.RimWidth,
                }).IfNone(default(population_lens)),
                wind = new population_wind { strength = layer.Wind.Strength, eddy = layer.Wind.Eddy, evolution = layer.Wind.Turns },
                radius = layer.Outline.Map(static held => held.Radius).IfNone(1f), softness = layer.Softness, thinness = layer.Thinness, additivity = layer.Additivity, crowding = layer.Crowding,
                colors = (uint)layer.Colors.Samples.Length,
            },
        };

    [Description("The same places in a picture whose rows run down, about a middle in short sides from that of the picture, up")]
    internal static metal_population_parameters Downward(metal_population_parameters population, Vector2 center) {
        return population with { elements = Placed(population.elements), clusters = Placed(population.clusters) };

        metal_scatter_parameters Placed(metal_scatter_parameters places)
            => places with {
                travel = (places.travel + center) * s_down,
                fall = places.fall * s_down,
                attitude = places.attitude with { turn = places.attitude.turn * new Vector3(-1f, 1f, 1f) },
            };
    }

    // --- [FIELDS]

    [Description("The graph with what the density, radius, light and pull of a scatter follow, each read at the place of an element. The scatter starts so many bytes into the record")]
    internal static FieldGraph<Picture> Followed(FieldGraph<Picture> graph, PointScatter places, int start)
        => Seq(
                (Number: places.Density, Name: nameof(metal_scatter_parameters.density)), (places.Size, nameof(metal_scatter_parameters.size)),
                (places.Gain, nameof(metal_scatter_parameters.gain)), (places.Attractor, nameof(metal_scatter_parameters.attractor)))
            .Filter(static row => row.Number.IsVarying).Fold(graph, (held, row) => row.Number.Coverage.Map(picture => held with {
                Fields = held.Fields.Add(FieldNode<Picture>.Of(picture, row.Number.Value, row.Number.Least)),
                Followers = held.Followers.Add(new FieldFollower(new field_control {
                    field = (uint)held.Fields.Count + 1u, lane = field_lane.x, lanes = 1u, scalar = parameter_scalar.float32, reach = field_reach.element,
                    offset = (uint)(start + (int)Marshal.OffsetOf<metal_scatter_parameters>(row.Name)), response = new() { blend = field_blend.linear },
                })),
            }).IfNone(held));

    // --- [COST]

    private static Fin<long> Visits(ProceduralField.PopulationLayer layer, double pixel) {
        Scatter places = layer.Points.Elements.Places;
        double farthest = double.Pow(places.Recession, 1 - places.Layers);
        double rim = layer.Style.Map(static held => (double)float.Abs(held.Style.OutlineOffset.Share) + held.Style.OutlineWidth.Share + float.Abs(held.Style.Roughness.Share) + held.Band / 2f).IfNone(0d);
        return Visits(layer.Points, level => layer.Wind.Strength + layer.Lens.Match(Some: lens => Opened(lens, layer.Points.Elements.Largest(level)), None: () => layer.Points.Elements.Largest(level) + rim),
            pixel, layer.Crowding, PopulationTypes.population_most_painted);

        double Opened(PopulationLens lens, double size) {
            double radius = size + lens.Defocus * double.Max(double.Abs(1d - lens.Focus), double.Abs(farthest / lens.Spread - lens.Focus));
            (double across, double down) = lens.Aperture.Footprint(radius, double.Max(pixel, radius * layer.Softness));
            return double.Max(across, down);
        }
    }

    internal static Fin<long> Visits(ProceduralField.Starfield field, PixelExtent extent) {
        (Starfield sky, PointScatter stars, double pixel) = (field.Settings, field.Stars.Elements, 1d / extent.ShortSide);
        double shutter = sky.Shutter.TotalSeconds;
        double approach = double.Log(2d) * sky.Flight * shutter;
        double smeared = (new Vector2(extent.Width, extent.Height).Length() / (2d * extent.ShortSide) + Starfields.Center(sky, extent).Length()) * double.Abs(approach);
        return Visits(field.Stars,
            level => (sky.Reach(stars, level, pixel) + sky.Velocity.Length() * shutter * double.Exp2(double.Max(sky.Parallax, 0f) * (level + 1)) + smeared) / double.Max(1d - double.Max(approach, 0d), float.Epsilon),
            pixel, sky.Crowding, InternalMetalTypes.effect_star_most_visits);
    }

    private static Fin<long> Visits(PointPopulation points, Func<int, double> reach, double margin, double crowding = 0d, long most = ShadingTypes.metal_population_budget) {
        metal_population_parameters population = (points with {
            Clusters = points.Clusters.Map(static held => held with {
                Places = held.Places with { Places = held.Places.Places with { Sizes = Ended(held.Places.Places.Sizes), Lights = Ended(held.Places.Places.Lights) } },
            }),
        }).Parameters(static _ => new metal_table_texture { handle = ulong.MaxValue });
        metal_population_visits visits = ShadingTypes.metal_population_visited(population, new metal_population_reach {
            levels = Enumerable.Range(0, points.Elements.Places.Levels).Select(level => (float)reach(level)).ToArray(),
            margin = (float)margin, crowd = crowding > 0d ? (float)(2d * crowding / (margin * margin)) : float.PositiveInfinity,
        });
        float count = visits.elements + visits.clusters + visits.members;
        (float _, string part, string control) = Seq(
            (visits.members, nameof(Clustering), nameof(Clustering.Members)),
            (visits.elements, nameof(PointPopulation.Elements), nameof(Scatter.Spacing)),
            (visits.clusters, nameof(PointPopulation.Clusters), nameof(Scatter.Spacing))).MaxBy(static row => row.Item1);
        return Fault.Unless(count <= most, ImagingReason.Range, new { Visits = count, Limit = most, Part = part, Control = control })
            .Map(_ => (long)count);

        static Distribution Ended(Distribution law) => law with { Most = (float)law.Largest(0d) };
    }

    internal static IO<Unit> Relaxed(CommandScope scope, (ProceduralField.ScatterSites Sites, PixelExtent Extent) state, MPSImage destination) {
        ((uint seed, Relaxation relaxation), PixelExtent extent) = state;
        return (from valid in IO.lift(Fault.Unless(relaxation is { Rounds: >= 0, Reach: > 0f and <= 2f, Step: >= 0f and <= 1f }, ImagingReason.Range, relaxation))
                from filled in scope.Scratch(extent)
                from drawn in scope.Dispatch(Round(0), filled, [])
                from held in toSeq(Range(1, relaxation.Rounds)).FoldM(filled, (prior, round) =>
                    scope.Chain(extent, prior, (read, write) => scope.Dispatch(Round(round), write, [read])))
                from settled in scope.Copy(held, destination, extent)
                select settled).Bracket();

        KernelRecord Round(int round)
            => KernelRecord.Of(new population_relaxation { seed = seed, round = (uint)round, reach = relaxation.Reach, step = relaxation.Step }).Called(ShaderFunction.PopulationRelax);
    }

    private static unsafe IO<ReadOnlyMemory<population_element>> Emitted(MetalRenderer renderer, population_emission emission) {
        return (from extent in IO.lift(PixelExtent.Validated((int)emission.tiles, (int)emission.tiles))
                from session in IO.lift(() => GraphicsSession.Of(renderer))
                from draw in CommandStream.Shared(renderer.Device, (nuint)sizeof(population_draw))
                from counted in Run(session, extent, 0u, Asked(effect_population_role.starts, None), Asked(effect_population_role.draw, Some<IMTLResource>(draw)))
                from starts in use(IO.lift(counted.Find((0, (uint)effect_population_role.starts)).ToFin(Fault.Of(MetalReason.Missing, effect_population_role.starts))))
                let found = ((population_draw*)draw.Contents)->count
                from stored in CommandStream.Shared(renderer.Device, nuint.Max(1u, found) * (nuint)sizeof(population_element))
                from written in when(found > 0u, Run(session, extent, found, Asked(effect_population_role.starts, Some(starts)) with { Filled = true },
                    Asked(effect_population_role.elements, Some<IMTLResource>(stored))).Map(static _ => unit)).As()
                select (ReadOnlyMemory<population_element>)toSeq(new ReadOnlySpan<population_element>((void*)stored.Contents, (int)found).ToArray()).Filter(static element => element.share > 0f).ToArray()).Bracket();

        IO<HashMap<(int Operation, uint Role), IMTLResource>> Run(GraphicsSession session, PixelExtent extent, uint capacity, params Seq<PlannedResource> resources)
            => session.Run([new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.effect_population_plan)),
                pins => (nint)pins.Of<effect_population>(new[] { new effect_population { emission = emission, capacity = capacity } }), extent, resources) {
                Wanted = resources.Filter(static resource => !resource.Filled).Fold(0UL, static (wanted, resource) => wanted | resource.Bit),
            }], renderer.Pace, nameof(effect_population));

        static PlannedResource Asked(effect_population_role role, Option<IMTLResource> held) => new((uint)role, held, Filled: false);
    }

    extension(population_element element) {
        [Description("Four uniform draws, the first two following rank as far as the population ties tint and phase to it")]
        public Vector4 Draws => new Vector4(element.draw[0] & ushort.MaxValue, element.draw[0] >> 16, element.draw[1] & ushort.MaxValue, element.draw[1] >> 16) / ushort.MaxValue;

        [Description("Rotation out of the plane facing the viewer")]
        public Quaternion Turn {
            get {
                Vector3 rest = new Vector3(Part(0), Part(10), Part(20)) / (511f * float.Sqrt(2f));
                float largest = float.Sqrt(float.Max(0f, 1f - rest.LengthSquared()));
                return (element.attitude >> 30) switch {
                    0u => new Quaternion(largest, rest.X, rest.Y, rest.Z),
                    1u => new Quaternion(rest.X, largest, rest.Y, rest.Z),
                    2u => new Quaternion(rest.X, rest.Y, largest, rest.Z),
                    _ => new Quaternion(rest, largest),
                };

                float Part(int shift) => (int)(element.attitude << (22 - shift)) >> 22;
            }
        }
    }

    extension(MetalRenderer renderer) {
        public IO<ReadOnlyMemory<population_element>> Elements(PointPopulation population, float side = 1f, Vector2 center = default, float clearance = 0f, float contact = 0f) {
            int tiles = int.CreateSaturating(double.Ceiling(side / (PitchesPerTile * population.Pitch)));
            return from valid in IO.lift(Fault.Unless(
                       side is > 0f and < float.PositiveInfinity && tiles is >= 1 and <= MostTiles && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center))
                       && clearance >= 0f && contact is >= 0f and <= 1f, ImagingReason.Range, (side, center, clearance, contact)))
                   from whole in IO.lift(Fault.Unless(population.Uniform, ImagingReason.Unsupported, population))
                   from visits in IO.lift(Visits(population, static _ => 0d, side / tiles * double.Sqrt(0.5d)))
                   let widest = contact * Enumerable.Range(0, population.Elements.Places.Levels).Max(population.Elements.Largest)
                   from neighbors in IO.lift(clearance + widest > 0d ? Visits(population, level => contact * population.Elements.Largest(level), clearance + widest) : 0L)
                   from held in Emitted(renderer, new population_emission {
                       population = population.Parameters(static _ => default), origin = center - new Vector2(side / 2f), tile = side / tiles, clearance = clearance, contact = contact, tiles = (uint)tiles,
                   })
                   select held;
        }
    }
}
