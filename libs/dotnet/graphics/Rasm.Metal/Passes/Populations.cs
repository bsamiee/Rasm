using System.ComponentModel;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Populations {
    private const int MostTiles = 1 << 10;
    private const int PitchesPerTile = 8;

    internal static long Taps(PointPopulation points)
        => 9L * points.Elements.Places.Levels * (points.Elements.Places.Layers + points.Clusters.Map(static held => 1L + held.Shape.KnotCount).IfNone(0L));

    internal static Population_layer Layer(ProceduralField.PopulationLayer layer, Func<PixelPass, metal_table_texture> bind, metal_field_program_parameters program)
        => new() {
            population = layer.Points.Parameters(bind),
            sprite = new population_sprite {
                frame = Matrix3x2.CreateTranslation(-0.5f, -0.5f) * layer.Frame, within = layer.Shares, program = program, radius = layer.Radius, softness = layer.Softness,
                thinness = layer.Thinness, additivity = layer.Additivity, crowding = layer.Crowding, colors = (uint)layer.Colors.Samples.Length,
            },
        };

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

    extension(PassEncoder encoder) {
        public IO<ReadOnlyMemory<population_element>> Elements(PointPopulation population, float side = 1f, Vector2 center = default, float clearance = 0f, float contact = 0f) {
            uint tiles = uint.CreateSaturating(double.Ceiling(side / (PitchesPerTile * population.Pitch)));
            return from valid in IO.lift(Fault.Unless(
                       side is > 0f and < float.PositiveInfinity && tiles is >= 1u and <= MostTiles && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center))
                       && clearance >= 0f && contact is >= 0f and <= 1f, ImagingReason.Range, (side, center, clearance, contact)))
                   from whole in IO.lift(Fault.Unless(population.Uniform, ImagingReason.Unsupported, population))
                   from held in encoder.Emitted(
                       new population_emission {
                           population = population.Parameters(static _ => default), origin = center - new Vector2(side / 2f), tile = side / tiles, clearance = clearance, contact = contact, tiles = tiles,
                       }, ((population.Elements.Places.Levels + 1) * population.Elements.Places.Layers) + 1)
                   select held;
        }
    }
}
