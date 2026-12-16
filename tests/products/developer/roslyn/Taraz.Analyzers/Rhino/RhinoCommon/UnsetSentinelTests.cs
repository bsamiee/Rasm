extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnsetSentinelTests : CSharpAnalyzerVerifier<UnsetSentinelRule> {
    [Fact]
    public Task ReportsASentinelReadAsAFallbackOrAnEqualityTest()
        => VerifyAnalyzerAsync("""
        using LanguageExt;
        using Rhino;
        using Rhino.Geometry;

        internal static class Sentinels {
            internal static bool SignedValue(double length) => length != {|#0:RhinoMath.UnsetValue|};

            internal static Point3d Position(Option<Point3d> centre, Point3d origin) =>
                centre.Map(point => point + (origin - Point3d.Origin)).IfNone({|#1:Point3d.Unset|});

            internal static bool IsMissingLength(double length) => length is {|#2:RhinoMath.UnsetValue|};

            internal static bool Indirect(float distance) {
                float missing = RhinoMath.UnsetSingle;
                return distance != {|#3:missing|};
            }

            internal static bool TestsFiniteSentinel(Interval range, double value) {
                double fraction = range.NormalizedParameterAt(value);
                return !{|#4:double.IsNaN(fraction)|} && RhinoMath.IsValidDouble(fraction);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("length != RhinoMath.UnsetValue", "RhinoMath.UnsetValue", "an equality test"),
        Diagnostic().WithLocation(1).WithArguments("Point3d.Unset", "Point3d.Unset", "a fallback"),
        Diagnostic().WithLocation(2).WithArguments("length is RhinoMath.UnsetValue", "RhinoMath.UnsetValue", "an equality test"),
        Diagnostic().WithLocation(3).WithArguments("distance != missing", "RhinoMath.UnsetSingle", "an equality test"),
        Diagnostic().WithLocation(4).WithArguments("double.IsNaN(fraction)", "Interval.NormalizedParameterAt", "an ordinary number"));

    [Fact]
    public Task KeepsSentinelsTheSdkTakesAndValidityPredicates()
        => VerifyAnalyzerAsync("""
        using LanguageExt;
        using Rhino;
        using Rhino.DocObjects;
        using Rhino.Geometry;
        using Rhino.UI;

        internal static class Sentinels {
            internal static int Update(RhinoDoc doc, Option<int> position, string label) =>
                StatusBar.UpdateProgressMeter(doc.RuntimeSerialNumber, label, position.IfNone(RhinoMath.UnsetIntIndex), true);

            internal static double Encode(Option<double> length) => length.IfNone(RhinoMath.UnsetValue);

            internal static void Clear(SectionStyle style, bool erase) =>
                style.HatchIndex = erase ? RhinoMath.UnsetIntIndex : style.HatchIndex;

            internal static bool HasHatch(SectionStyle style) => style.HatchIndex != RhinoMath.UnsetIntIndex;

            internal static bool RejectsInvalidPlane() => !HasFrame(Plane.Unset);

            internal static bool IsMissingIndex(int index) => index is RhinoMath.UnsetIntIndex;

            internal static bool IsUnclassified(PointContainment state) => state is PointContainment.Unset;

            internal static bool ChecksInvalidAndNonFinite(float distance) => RhinoMath.IsValidSingle(distance);

            internal static bool TestsAnOrdinaryNumber(Interval range) => double.IsFinite(range.Length);

            private static bool HasFrame(Plane plane) => plane.IsValid;
        }
        """);
}
