using System.Globalization;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModelingFixtures {
    internal const double Storey = 3.6d;

    internal static Tolerances Tolerances { get; } = Tolerances.Validated(0.001d, 0.01d, 0.001d).ThrowIfFail();

    internal static Seq<int> GridDivisions { get; } = [40, 100];

    internal static Seq<Curve> Floors(int count)
        => toSeq<Curve>(from level in Enumerable.Range(0, count)
                        let spin = double.SinCos(level * double.Pi / 90d)
                        let half = 12d + (4d * double.Sin(level * 0.15d))
                        select new Rectangle3d(
                            new Plane(new Point3d(0d, 0d, level * Storey), new Vector3d(spin.Cos, spin.Sin, 0d), new Vector3d(-spin.Sin, spin.Cos, 0d)),
                            new Interval(-half, half), new Interval(-half * 0.6d, half * 0.6d)).ToNurbsCurve()).Strict();

    internal static (Mesh Lower, Mesh Upper) Grids(int side, double gap, uint seed) {
        Mesh upper = DeterministicFixtures.CreateGridMesh(side, side, extent: 60d, perturbation: 1d, seed: seed + 1u);
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"grid-{side}-upper"), upper.Translate(new Vector3d(0d, 0d, gap)));
        return (DeterministicFixtures.CreateGridMesh(side, side, extent: 60d, perturbation: 1d, seed: seed), upper);
    }

    internal static int Faces(Seq<Brep> breps)
        => breps.Fold(0, static (count, brep) => {
            using (brep)
                return count + brep.Faces.Count;
        });

}
