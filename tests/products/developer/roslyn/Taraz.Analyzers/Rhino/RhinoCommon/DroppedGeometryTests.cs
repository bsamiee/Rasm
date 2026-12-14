using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DroppedGeometryTests : CSharpAnalyzerVerifier<DroppedGeometryRule> {
    [Fact]
    public Task ReportsAValueReadAfterADroppedOutcome() => VerifyAnalyzerAsync(
        """
        using Rhino.Geometry;

        internal static class Sites {
            internal static Vector3d Turned(Transform transform, Vector3d up) {
                _ = {|TRZ2028:transform.GetQuaternion(out Quaternion turn)|};
                return turn.Rotate(up);
            }

            internal static Point3d Nearest(Curve curve, Point3d point) {
                {|TRZ2028:curve.ClosestPoint(point, out double parameter)|};
                return curve.PointAt(parameter);
            }

            internal static Point3d? Tested(Curve curve, Point3d point) =>
                curve.ClosestPoint(point, out double parameter) ? curve.PointAt(parameter) : null;

            internal static bool Open(Mesh mesh) {
                mesh.IsManifold(topologicalTest: true, out bool oriented, out bool boundary);
                return boundary && oriented;
            }

            internal static double Scaled(System.Collections.Generic.Dictionary<int, double> held) {
                held.TryGetValue(1, out double value);
                return value;
            }
        }
        """);
}
