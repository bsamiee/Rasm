using Rasm.Benchmarking;
using Rasm.Rhino.Document.Units;

namespace Rasm.Rhino.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModelingFixtures {
    internal const double Storey = 3.6d;

    internal static Tolerances Tolerances { get; } = Tolerances.Validated(0.001d, 0.01d, 0.001d).ThrowIfFail();

    internal static Seq<Curve> Floors(int count)
        => toSeq(Range(0, count)).Map(static level => Plate(level * double.Pi / 90d, 12d + (4d * double.Sin(level * 0.15d)), level * Storey)).Strict();

    internal static (Mesh Lower, Mesh Upper) Grids(int side, double gap, uint seed) {
        Mesh upper = DeterministicFixtures.CreateGridMesh(side, side, extent: 60d, perturbation: 1d, seed: seed + 1u);
        DigestValidator.Require($"grid-{side}-upper", upper.Translate(new Vector3d(0d, 0d, gap)));
        return (DeterministicFixtures.CreateGridMesh(side, side, extent: 60d, perturbation: 1d, seed: seed), upper);
    }

    internal static int Faces(Seq<Brep> breps)
        => breps.Fold(0, static (count, brep) => {
            using (brep)
                return count + brep.Faces.Count;
        });

    private static Curve Plate(double angle, double half, double height)
        => new Rectangle3d(
            new Plane(new Point3d(0d, 0d, height), new Vector3d(double.Cos(angle), double.Sin(angle), 0d), new Vector3d(-double.Sin(angle), double.Cos(angle), 0d)),
            new Interval(-half, half),
            new Interval(-half * 0.6d, half * 0.6d)).ToNurbsCurve();
}
