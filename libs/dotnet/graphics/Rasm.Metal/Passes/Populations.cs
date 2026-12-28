using System.ComponentModel;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Populations {
    private const int MostTiles = 1 << 10;
    private const int PitchesPerTile = 8;
    private const string TileControl = $"{nameof(effect_population.emission)}.{nameof(population_emission.tile)}";

    private static readonly Vector2 s_down = new(1f, -1f);

    // --- [PICTURES]

    [Description("The elements over nothing. What is behind them is laid under the picture this makes")]
    internal static Fin<Work> Encode(ProceduralField.PopulationLayer layer, PixelExtent extent)
        => from outline in layer.Outline.Traverse(static held => KernelRecord.Plain(held.Field, Matrix3x2.CreateScale(s_down))).As()
           let program = outline.Map(static held => held.Header).IfNone(default(metal_field_program_parameters))
           from fits in DrawnEffect.Fits(nameof(Planners.effect_population_layer_fits),
               bind => Record(layer with { Crowding = Crowded(layer.Points, layer.Crowding) }, program, bind), layer.Window.Map(static held => held.Extent).IfNone(extent))
           let elements = Followed(
               new FieldGraph { Time = (float)layer.Points.Elements.Time }, layer.Points.Elements, FieldRecord.Offset(static (ref metal_population_parameters held) => ref held.elements))
           let followed = layer.Points.Clusters.Fold(elements, static (graph, clusters) =>
               Followed(graph, clusters.Places, FieldRecord.Offset(static (ref metal_population_parameters held) => ref held.clusters)))
           from drawn in DrawnEffect.Of(ShaderFunction.EffectPopulationLayer, ShaderFunction.EffectPopulationLayerVaried, bind => Record(layer, program, plane => bind(plane)), followed,
               DrawnEffect.Inks([.. layer.Colors.Samples, layer.Ink]), layer.Window.Map(held => (extent, held.Extent, held.Origin)), outline.Map(KernelRecord.Walked).IfNone([]))
           select (Work)new Work.Kernel(drawn, [new Picture.Filtered(KernelRecord.Clear, new ImageFilter.Scale(extent, Resampling.Linear))]);

    [Description("Elements from which a level is drawn as its mean, as a count of places takes it. None does where density follows a field, as that thins the level elsewhere")]
    internal static float Crowded(PointPopulation points, float crowding) => points.Elements.Density.IsVarying ? 0f : crowding;

    private static effect_population_layer Record(ProceduralField.PopulationLayer layer, metal_field_program_parameters program, Func<Picture, metal_table_texture> bind)
        => new() {
            population = Downward(layer.Points.Parameters(bind), Vector2.Transform(layer.Center, Matrix3x2.CreateRotation(-(float)layer.Turn.Radians))),
            turn = -(float)double.Ieee754Remainder((double)layer.Turn.Radians, double.Tau),
            sprite = new population_sprite {
                program = program, style = layer.Style.Map(held => held.Style.Parameters(layer.Points.Elements.Seed, held.Band)).IfNone(() => new population_style { edge = NoiseSource.Default.Field(1f, layer.Points.Elements.Seed) }),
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
    internal static FieldGraph Followed(FieldGraph graph, PointScatter places, int start)
        => graph.Following(places.Density, static (ref metal_scatter_parameters held) => ref held.density, start, field_reach.element)
            .Following(places.Size, static (ref metal_scatter_parameters held) => ref held.size, start, field_reach.element)
            .Following(places.Gain, static (ref metal_scatter_parameters held) => ref held.gain, start, field_reach.element)
            .Following(places.Attractor, static (ref metal_scatter_parameters held) => ref held.attractor, start, field_reach.element);

    // --- [PLACES]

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
                   from held in +Emitted(renderer, Cut(tiles)).Catch(error => Finer(error).IsSome, error => Emitted(renderer, Cut(Finer(error).IfNone(tiles))))
                   select held;

            population_emission Cut(int count) => new() {
                population = population.Parameters(static _ => default), origin = center - new Vector2(side / 2f), tile = side / count, clearance = clearance, contact = contact, tiles = (uint)count,
            };

            Option<int> Finer(Error error)
                => error.FindFault(MetalReason.Invalid).Bind(static fault => fault.SubjectAs<RefusedPlace>()).Filter(static place => place.Subject is TileControl).Bind(static place => place.Limits)
                    .Map(limits => int.CreateSaturating(double.Ceiling(side / limits.Most))).Filter(static count => count <= MostTiles);
        }
    }
}
