using System.ComponentModel;
using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Populations {
    private const int MostTiles = 1 << 10;
    private const int PitchesPerTile = 8;
    private const string TileControl = $"{nameof(effect_population.emission)}.{nameof(effect_population_emission.tile)}";

    private static readonly Vector2 s_down = new(1f, -1f);

    // --- [PICTURES]

    [Description("The elements over nothing. What is behind them is laid under the picture this makes")]
    internal static Fin<Work> Encode(ProceduralField.PopulationLayer layer, PixelExtent extent)
        => from outline in layer.Outline.Traverse(static held => KernelRecord.Plain(held.Field, Matrix3x2.CreateScale(s_down))).As()
           let program = outline.Map(static held => held.Header).IfNone(default(field_program))
           from fits in DrawnEffect.Fits(nameof(Planners.effect_population_layer_fits),
               bind => Record(layer with { Crowding = Crowded(layer.Points, layer.Crowding) }, program, bind), layer.Window.Map(static held => held.Extent).IfNone(extent))
           let elements = Followed(
               new FieldGraph { Time = (float)layer.Points.Elements.Time }, layer.Points.Elements, Field.Offset(static (ref effect_population_scatter held) => ref held.elements))
           let followed = layer.Points.Clusters.Fold(elements, static (graph, clusters) =>
               Followed(graph, clusters.Places, Field.Offset(static (ref effect_population_scatter held) => ref held.clusters)))
           from drawn in DrawnEffect.Of(ShaderFunction.EffectPopulationLayer, ShaderFunction.EffectPopulationLayerVaried, bind => Record(layer, program, bind), followed,
               DrawnEffect.Inks([.. layer.Colors.Samples, layer.Ink]), layer.Window.Map(held => (extent, held.Extent, held.Origin)), outline.Map(KernelRecord.Walked).IfNone([]))
           select (Work)new Work.Kernel(drawn, [new Picture.Filtered(KernelRecord.Clear, new ImageFilter.Scale(extent, Resampling.Linear))]);

    [Description("Elements from which a level is drawn as its mean, as a count of places takes it. None does where density follows a field, as that thins the level elsewhere")]
    internal static float Crowded(PointPopulation points, float crowding) => points.Elements.Density.IsVarying ? 0f : crowding;

    private static effect_population_layer Record(ProceduralField.PopulationLayer layer, field_program program, Func<Picture, shading_texture_table> bind)
        => new() {
            population = Downward(layer.Points.Parameters(bind), Vector2.Transform(layer.Center, Matrix3x2.CreateRotation(-(float)layer.Turn.Radians))),
            turn = -(float)double.Ieee754Remainder((double)layer.Turn.Radians, double.Tau),
            sprite = new effect_population_sprite {
                program = program, style = layer.Style.Map(held => held.Style.Parameters(layer.Points.Elements.Seed, held.Band)).IfNone(() => new effect_population_style { edge = NoiseSource.Default.Field(1f, layer.Points.Elements.Seed) }),
                lens = layer.Lens.Map(static lens => new effect_population_lens {
                    bokeh = new effect_bokeh { iris = lens.Aperture.Parameters(), fringe = lens.Fringe, clipping = lens.Clipping, rim = lens.Rim, rim_width = lens.RimWidth },
                    defocus = lens.Defocus, focus = lens.Focus, spread = lens.Spread,
                }).IfNone(default(effect_population_lens)),
                wind = new effect_population_wind { strength = layer.Wind.Strength, eddy = layer.Wind.Eddy, evolution = layer.Wind.Turns },
                radius = layer.Outline.Map(static held => held.Radius).IfNone(1f), softness = layer.Softness, thinness = layer.Thinness, additivity = layer.Additivity, crowding = layer.Crowding,
                colors = (uint)layer.Colors.Samples.Length,
            },
        };

    [Description("The same places in a picture whose rows run down, about a middle in short sides from that of the picture, up")]
    internal static effect_population_scatter Downward(effect_population_scatter population, Vector2 center) {
        return population with { elements = Placed(population.elements), clusters = Placed(population.clusters) };

        shading_scatter_settings Placed(shading_scatter_settings places)
            => places with {
                travel = (places.travel + center) * s_down,
                fall = places.fall * s_down,
                attitude = places.attitude with { turn = places.attitude.turn * new Vector3(-1f, 1f, 1f) },
            };
    }

    // --- [FIELDS]

    [Description("The graph with what the density, radius, light and pull of a scatter follow, each read at the place of an element. The scatter starts so many bytes into the record")]
    internal static FieldGraph Followed(FieldGraph graph, PointScatter places, int start)
        => graph.Following(places.Density, static (ref shading_scatter_settings held) => ref held.density, start, FieldReach.Element)
            .Following(places.Size, static (ref shading_scatter_settings held) => ref held.size, start, FieldReach.Element)
            .Following(places.Gain, static (ref shading_scatter_settings held) => ref held.gain, start, FieldReach.Element)
            .Following(places.Attractor, static (ref shading_scatter_settings held) => ref held.attractor, start, FieldReach.Element);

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
            => KernelRecord.Of(new effect_population_relaxation { seed = seed, round = (uint)round, reach = relaxation.Reach, step = relaxation.Step }).Called(ShaderFunction.PopulationRelax);
    }

    [Description("Elements a population stands for. Their number is found first, for a buffer of exact room, and the places it was found by serve the elements too")]
    private static IO<ReadOnlyMemory<effect_population_element>> Emitted(MetalRenderer renderer, effect_population_emission emission) {
        return (from extent in IO.lift(PixelExtent.Validated((int)emission.tiles, (int)emission.tiles))
                from room in IO.lift(() => Stated([effect_population_role.starts], 0u).Asked(extent))
                from held in use(IO.lift(() => renderer.Textures.Leased((nuint)room.Bytes)))
                let starts = new KernelRows.Held(held, (int)(room.Bytes / sizeof(uint)), sizeof(uint))
                from counted in renderer.Measured(Stated([effect_population_role.count, effect_population_role.starts], 0u)
                    .Run(extent, None, KernelOutput.Rows.Of<uint>(1), new KernelOutput.Updated(starts)).Rows().Read<uint>())
                let found = counted.Span[0]
                from elements in found is 0u ? IO.pure(ReadOnlyMemory<effect_population_element>.Empty)
                    : renderer.Measured(Stated([effect_population_role.elements], found, [(effect_population_role.starts, starts)])
                        .Run(extent, None, KernelOutput.Rows.Of<effect_population_element>((int)found)).Rows().Read<effect_population_element>())
                select (ReadOnlyMemory<effect_population_element>)elements.ToArray().Where(static element => element.share > 0f).ToArray()).Bracket();

        PlannedOperation Stated(Seq<effect_population_role> written, uint capacity, Seq<(effect_population_role Role, PlannedSource Source)> read = default)
            => PlannedOperation.Of(nameof(Planners.effect_population_plan), _ => new effect_population { emission = emission with { capacity = capacity } }, written, read);
    }

    extension(effect_population_element element) {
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
        public IO<ReadOnlyMemory<effect_population_element>> Elements(PointPopulation population, float side = 1f, Vector2 center = default, float clearance = 0f, float contact = 0f) {
            int tiles = int.CreateSaturating(double.Ceiling(side / (PitchesPerTile * population.Pitch)));
            return from valid in IO.lift(Fault.Unless(
                       side is > 0f and < float.PositiveInfinity && tiles is >= 1 and <= MostTiles && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center))
                       && clearance >= 0f && contact is >= 0f and <= 1f, ImagingReason.Range, (side, center, clearance, contact)))
                   from whole in IO.lift(Fault.Unless(population.Uniform, ImagingReason.Unsupported, population))
                   from held in +Emitted(renderer, Cut(tiles)).Catch(error => Finer(error).IsSome, error => Emitted(renderer, Cut(Finer(error).IfNone(tiles))))
                   select held;

            effect_population_emission Cut(int count) => new() {
                population = population.Parameters(static _ => default), origin = center - new Vector2(side / 2f), tile = side / count, clearance = clearance, contact = contact, tiles = (uint)count,
            };

            Option<int> Finer(Error error)
                => error.FindFault(MetalReason.Invalid).Bind(static fault => fault.SubjectAs<RefusedPlace>()).Filter(static place => place.Subject is TileControl).Bind(static place => place.Limits)
                    .Map(limits => int.CreateSaturating(double.Ceiling(side / limits.Most))).Filter(static count => count <= MostTiles);
        }
    }
}
