using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One element of a scatter, in the coordinates of its population")]
public readonly record struct PopulationElement {
    private readonly effect_population_element _element;

    internal PopulationElement(effect_population_element element) => _element = element;

    [Description("Identity the element keeps throughout its life")] public uint Key => _element.key;
    public Vector2 Site => _element.site;
    public float Radius => _element.size;
    [Description("Light or weight")] public float Gain => _element.gain;
    [Description("Each unit quarters the share of elements ranked above this one")] public float Magnitude => _element.magnitude;
    [Description("Presence from 0 to 1 as the element appears, fades or thins out")] public float Share => _element.share;
    [Description("Fraction of its life elapsed")] public float Age => _element.age;
    [Description("Level of cells that holds it")] public float Depth => _element.depth;
    [Description("Size of its layer relative to the nearest layer")] public float Scale => _element.scale;

    [Description("Four uniform draws from 0 to 1. The first two follow rank as far as the population ties tint and phase to it")]
    public Vector4 Draws => new Vector4(_element.draw[0] & ushort.MaxValue, _element.draw[0] >> 16, _element.draw[1] & ushort.MaxValue, _element.draw[1] >> 16) / ushort.MaxValue;

    [Description("Rotation out of the plane facing the viewer")]
    public Quaternion Turn {
        get {
            uint packed = _element.attitude;
            Vector3 rest = new Vector3(Part(0), Part(10), Part(20)) / (511f * float.Sqrt(2f));
            float largest = float.Sqrt(float.Max(0f, 1f - rest.LengthSquared()));
            return (packed >> 30) switch {
                0u => new Quaternion(largest, rest.X, rest.Y, rest.Z),
                1u => new Quaternion(rest.X, largest, rest.Y, rest.Z),
                2u => new Quaternion(rest.X, rest.Y, largest, rest.Z),
                _ => new Quaternion(rest, largest),
            };

            float Part(int shift) => unchecked((int)(packed << (22 - shift))) >> 22;
        }
    }
}

[Description("Scatter artwork of unit radius. Guides cover the square, with density in red, directions in red and green and signed distances in pixels")]
public sealed record VectorScatter(PointPopulation Population, float Side, Vector2 Center) {
    public Option<Picture> Density { get; init; }
    public Option<Picture> Directions { get; init; }
    public Option<Picture> Outline { get; init; }
    public Option<Picture> Lines { get; init; }
    public float Margin { get; init; }
    public float Reach { get; init; }
    public float Weight { get; init; }
    public float Angle { get; init; }
    public float Clearance { get; init; }
    public Fraction Contact { get; init; } = Fraction.MaxValue;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Populations {
    private const int MostTiles = 1 << 10;
    private const int PitchesPerTile = 8;
    private const string TileControl = $"{nameof(effect_population.emission)}.{nameof(effect_population_emission.tile)}";

    private static readonly Vector2 s_down = new(1f, -1f);

    // --- [PICTURES]

    [Description("The elements over nothing. What is behind them is laid under the picture this makes")]
    internal static unsafe Fin<Work> Encode(PopulationLayer layer, PixelExtent extent)
        => Outline(layer).Bind(outline => DrawnEffect.Of(
            nameof(Planners.effect_population_layer_plan), (effect_population_layer_role.picture, effect_population_layer_role.followed),
            BoundRecord.Of<effect_population_layer>(bind => Record(layer, outline, source => bind(source))),
            layer.Points.Clusters.Fold(Followed(new FieldGraph { Time = (float)layer.Points.Elements.Time }, layer.Points.Elements, Field.Offset(static (ref effect_population_scatter held) => ref held.elements)),
                static (graph, clusters) => Followed(graph, clusters.Places, Field.Offset(static (ref effect_population_scatter held) => ref held.clusters))),
            DrawnEffect.Inks([.. layer.Colors.Samples, layer.Ink]), extent,
            static (effect_population_layer drawn, nint steps, effect_canvas canvas) => new effect_population_layer_scene { layer = drawn, outline = (void*)steps, canvas = canvas },
            layer.Window, outline.Map(static held => new BoundRecord(default, []).Followed(KernelRecord.Walked(held)).Bytes).IfNone(ReadOnlyMemory<byte>.Empty)));

    internal static unsafe Fin<EffectReach> Reach(PopulationLayer layer, PixelExtent whole)
        => Outline(layer).Map(outline => {
            effect_population_layer record = Record(layer, outline, static _ => new shading_texture_table { handle = 1 });
            float radius = ((delegate* unmanaged<effect_population_layer*, uint, uint, float>)BundledNativeLibrary.Export(nameof(PopulationTypes.effect_population_layer_reach)))(
                &record, (uint)whole.Width, (uint)whole.Height);
            return new EffectReach(int.CreateSaturating(float.Ceiling(radius)));
        });

    private static Fin<Option<DistanceProgram>> Outline(PopulationLayer layer)
        => layer.Outline.Traverse(static held => KernelRecord.Plain(held.Field, Matrix3x2.CreateScale(s_down))).As();

    private static Vector4 Stream(PointScatter scatter)
        => scatter.StreamArea.Map(static part => {
            Vector2 size = part.High.Vector - part.Low.Vector;
            return new Vector4(part.Low.Vector, size.X, size.Y);
        }).IfNone(Vector4.Zero);

    private static effect_population_layer Record(PopulationLayer layer, Option<DistanceProgram> outline, Func<Picture, shading_texture_table> bind)
        => new() {
            population = Downward(layer.Points.Parameters(bind), Vector2.Transform(layer.Center, Matrix3x2.CreateRotation(-(float)layer.Turn.Radians))),
            turn = -(float)double.Ieee754Remainder((double)layer.Turn.Radians, double.Tau),
            stream_window = Stream(layer.Points.Elements), cluster_window = layer.Points.Clusters.Map(static group => Stream(group.Places)).IfNone(Vector4.Zero),
            sprite = new effect_population_sprite {
                program = outline.Map(static held => held.Header).IfNone(default(field_program)),
                style = layer.Style.Map(held => held.Style.Parameters(layer.Points.Elements.Seed, held.Band)).IfNone(() => new effect_population_style { edge = NoiseSource.Default.Field(1f, layer.Points.Elements.Seed) }),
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

    [Description("Coverage, gain, draw and age of the top element. Within gives the place along its axes in radii, its draw and radius. The field clock adds to the time already on the scatter")]
    public static Field Drawn(this PointScatter scatter, bool within = false, float softness = 0f, Vector2 drift = default, Option<Field> clock = default) {
        RecordField<field_scatter> scattered = Field.Of<field_scatter>(bind => new() {
            elements = Downward(new effect_population_scatter { elements = scatter.Parameters(picture => bind(picture)) }, Vector2.Zero).elements,
            place = new field_placement { basis = field_basis.side }, softness = softness, drift = drift * s_down,
            reading = within ? field_scatter_reading.within : field_scatter_reading.covered,
        }).Following(static (ref field_scatter row) => ref row.elements.density, scatter.Density)
            .Following(static (ref field_scatter row) => ref row.elements.size, scatter.Size)
            .Following(static (ref field_scatter row) => ref row.elements.gain, scatter.Gain)
            .Following(static (ref field_scatter row) => ref row.elements.attractor, scatter.Attractor);
        return clock.Fold(scattered, static (held, time) => held.Reading(static (ref field_scatter row) => ref row.clock, time));
    }

    [Description("The graph with what the density, radius, light and pull of a scatter follow, each read at the place of an element. The scatter starts so many bytes into the record")]
    internal static FieldGraph Followed(FieldGraph graph, PointScatter places, int start)
        => graph.Following(places.Density, static (ref shading_scatter_settings held) => ref held.density, start, FieldReach.Element)
            .Following(places.Size, static (ref shading_scatter_settings held) => ref held.size, start, FieldReach.Element)
            .Following(places.Gain, static (ref shading_scatter_settings held) => ref held.gain, start, FieldReach.Element)
            .Following(places.Attractor, static (ref shading_scatter_settings held) => ref held.attractor, start, FieldReach.Element);

    // --- [PLACES]

    [Description("Places of a tile that repeats, pushed apart round by round")]
    internal static PlannedOperation Stated(ScatterSites sites)
        => PlannedOperation.Of(nameof(Planners.effect_population_sites_plan), sites.Relaxation.Parameters(sites.Seed), effect_population_sites_role.sites);

    [Description("Elements a population stands for. Their number is found first, for a buffer of exact room, and the places it was found by serve the elements too")]
    private static IO<ReadOnlyMemory<T>> Emitted<T>(MetalRenderer renderer, effect_population_emission emission, effect_population_role result,
        effect_population_marks marks = default, Seq<(effect_population_role Role, PlannedSource Source)> guides = default) where T : unmanaged {
        return (from extent in IO.lift(PixelExtent.Validated((int)emission.tiles, (int)emission.tiles))
                from room in IO.lift(() => Stated([effect_population_role.starts], 0u).Asked(extent))
                from held in use(IO.lift(() => renderer.Textures.Leased((nuint)room.Bytes)))
                let starts = new KernelRows.Held(held, (int)(room.Bytes / sizeof(uint)), sizeof(uint))
                from counted in renderer.Measured(Stated([effect_population_role.count, effect_population_role.starts], 0u)
                    .Run(extent, None, KernelOutput.Rows.Of<uint>(1), new KernelOutput.Updated(starts)).Rows().Read<uint>())
                let found = counted.Span[0]
                from elements in found is 0u ? IO.pure(ReadOnlyMemory<T>.Empty)
                    : renderer.Measured(Stated([result], found, [(effect_population_role.starts, starts), .. guides])
                        .Run(extent, None, KernelOutput.Rows.Of<T>((int)found)).Rows().Read<T>())
                select elements).Bracket();

        PlannedOperation Stated(Seq<effect_population_role> written, uint capacity, Seq<(effect_population_role Role, PlannedSource Source)> read = default)
            => PlannedOperation.Of(nameof(Planners.effect_population_plan), _ => new effect_population { emission = emission with { capacity = capacity }, marks = marks }, written, read);
    }

    extension(MetalRenderer renderer) {
        public Rasm.Geometry.PointDistribution Sites(PointPopulation population)
            => (side, center, clearance, contact) => renderer.Elements(population, side, center, clearance, contact).Map(elements =>
                toSeq(Enumerable.Range(0, elements.Length)).Map(index => elements.Span[index]).Map(static element => (element.Site, element.Radius, element.Draws)).Strict());

        public IO<ReadOnlyMemory<PopulationElement>> Elements(PointPopulation population, float side = 1f, Vector2 center = default, float clearance = 0f, float contact = 0f)
            => renderer.Spaced(population, side, center, clearance, contact, emission =>
                Emitted<effect_population_element>(renderer, emission, effect_population_role.elements).Map(elements =>
                    (ReadOnlyMemory<PopulationElement>)Enumerable.Range(0, elements.Length).Select(index => elements.Span[index])
                        .Where(static element => element.share > 0f).Select(static element => new PopulationElement(element)).ToArray()));

        public IO<VectorDrawing> Scattered(VectorDrawing artwork, VectorScatter scatter)
            => renderer.Spaced(scatter.Population, scatter.Side, scatter.Center, scatter.Clearance, scatter.Contact, emission =>
                Emitted<vector_placement>(renderer, emission, effect_population_role.marks,
                    new effect_population_marks { angle = scatter.Angle, margin = scatter.Margin, reach = scatter.Reach, weight = scatter.Weight },
                    [(effect_population_role.density, scatter.Density), (effect_population_role.directions, scatter.Directions),
                        (effect_population_role.outline, scatter.Outline), (effect_population_role.lines, scatter.Lines)]).Map<VectorDrawing>(marks =>
                    new VectorDrawing.Group(toSeq(marks.ToArray()).Filter(static mark => mark.tint.W > 0f).Map(mark => artwork with {
                        Transform = artwork.Transform * mark.transform,
                        Opacity = Fraction.Clamped(artwork.Opacity * mark.tint.W),
                    }).Strict())));

        private IO<T> Spaced<T>(PointPopulation population, float side, Vector2 center, float clearance, float contact, Func<effect_population_emission, IO<T>> emit) {
            int tiles = int.CreateSaturating(double.Ceiling(side / (PitchesPerTile * population.Pitch)));
            return from valid in IO.lift(Fault.Unless(
                       side is > 0f and < float.PositiveInfinity && tiles is >= 1 and <= MostTiles && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center))
                       && clearance >= 0f && contact is >= 0f and <= 1f, ImagingReason.Range, (side, center, clearance, contact)))
                   from whole in IO.lift(Fault.Unless(population.Uniform, ImagingReason.Unsupported, population))
                   from held in +emit(Cut(tiles)).Catch(error => Finer(error).IsSome, error => emit(Cut(Finer(error).IfNone(tiles))))
                   select held;

            effect_population_emission Cut(int count) => new() {
                population = population.Parameters(static _ => default), within = Matrix3x2.CreateTranslation(-center) * Matrix3x2.CreateScale(1f / side) * Matrix3x2.CreateTranslation(new Vector2(0.5f)),
                origin = center - new Vector2(side / 2f), tile = side / count, clearance = clearance, contact = contact, tiles = (uint)count,
            };

            Option<int> Finer(Error error)
                => error.FindFault(MetalReason.Invalid).Bind(static fault => fault.SubjectAs<RefusedPlace>()).Filter(static place => place.Subject is TileControl).Bind(static place => place.Limits)
                    .Map(limits => int.CreateSaturating(double.Ceiling(side / limits.Most))).Filter(static count => count <= MostTiles);
        }
    }
}
