using System.ComponentModel;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Populations {
    private const int MostTiles = 1 << 10;
    private const int PitchesPerTile = 8;

    internal static Population_layer Layer(ProceduralField.PopulationLayer layer, Func<PixelPass, metal_table_texture> bind, metal_field_program_parameters program)
        => new() {
            population = layer.Points.Parameters(bind),
            sprite = new population_sprite {
                frame = layer.Frame, within = layer.Shares, program = program, radius = layer.Radius, softness = layer.Softness,
                thinness = layer.Thinness, additivity = layer.Additivity, crowding = layer.Crowding, colors = (uint)layer.Colors.Samples.Length,
            },
        };

    internal static Fin<long> Visits(ProceduralField.PopulationLayer layer) =>
        Visits(layer.Points, layer.Points.Elements.Largest, Pixel(layer.Frame), layer.Crowding, PopulationTypes.population_most_painted);

    internal static Fin<long> Visits(ProceduralField.Starfield field) {
        (Starfield sky, PointScatter stars, double pixel) = (field.Settings, field.Stars.Elements, Pixel(field.Frame));
        double shutter = sky.Shutter.TotalSeconds;
        double approach = double.Log(2d) * sky.Flight * shutter;
        double smeared = Vector2.Transform(Vector2.Zero, field.Frame).Length() * double.Abs(approach);
        return Visits(field.Stars,
            level => (sky.Reach(stars, level, pixel) + sky.Velocity.Length() * shutter * double.Exp2(double.Max(sky.Parallax, 0f) * (level + 1)) + smeared) / double.Max(1d - double.Max(approach, 0d), float.Epsilon),
            pixel, sky.Crowding, ShadingTypes.metal_star_budget);
    }

    private static double Pixel(Matrix3x2 frame) => double.Sqrt(float.Abs(frame.GetDeterminant()));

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

        KernelDispatch Round(int round)
            => Parameters.Of(new population_relaxation { seed = seed, round = (uint)round, reach = relaxation.Reach, step = relaxation.Step }).Called("population_relax", 25L);
    }

    extension(population_element element) {
        [Description("Four uniform draws, the first two following rank as far as the population ties tint and phase to it")]
        public unsafe Vector4 Draws => new Vector4(element.draw[0] & ushort.MaxValue, element.draw[0] >> 16, element.draw[1] & ushort.MaxValue, element.draw[1] >> 16) / ushort.MaxValue;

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

    extension(PassEncoder encoder) {
        public IO<ReadOnlyMemory<population_element>> Elements(PointPopulation population, float side = 1f, Vector2 center = default, float clearance = 0f, float contact = 0f) {
            int tiles = int.CreateSaturating(double.Ceiling(side / (PitchesPerTile * population.Pitch)));
            return from valid in IO.lift(Fault.Unless(
                       side is > 0f and < float.PositiveInfinity && tiles is >= 1 and <= MostTiles && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center))
                       && clearance >= 0f && contact is >= 0f and <= 1f, ImagingReason.Range, (side, center, clearance, contact)))
                   from whole in IO.lift(Fault.Unless(population.Uniform, ImagingReason.Unsupported, population))
                   from visits in IO.lift(Visits(population, static _ => 0d, side / tiles * double.Sqrt(0.5d)))
                   let widest = contact * Enumerable.Range(0, population.Elements.Places.Levels).Max(population.Elements.Largest)
                   from neighbors in IO.lift(clearance + widest > 0d ? Visits(population, level => contact * population.Elements.Largest(level), clearance + widest) : 0L)
                   from held in encoder.Emitted(
                       new population_emission {
                           population = population.Parameters(static _ => default), origin = center - new Vector2(side / 2f), tile = side / tiles, clearance = clearance, contact = contact,
                       }, tiles, ((population.Elements.Places.Levels + 1) * population.Elements.Places.Layers) + 1,
                       visits, neighbors)
                   select held;
        }
    }
}
