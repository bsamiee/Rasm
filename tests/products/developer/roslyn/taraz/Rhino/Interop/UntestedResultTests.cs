using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Results;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UntestedResultTests : CodeFixVerifier<UntestedResultRule, RhinoCodeFix, CSharpCodeFixTest<UntestedResultRule, RhinoCodeFix>, DefaultVerifier> {
    private static readonly (string Path, string Content) s_nullResults = MetadataReferences.Table(typeof(RhinoCodeFix).Assembly, "NullResults.Rhino.txt");

    [Fact]
    public Task AnUnsuccessfulSearchCannotSupplyAnArrayIndex()
        => VerifyAsync("""
        using Grasshopper2.Geometry.SpatialTree;

        internal static class Stations {
            internal static string? Nearest(SpatialTree<int> tree, int key, string[] names) {
                int index = tree.NearestItem(key);
                if (index >= names.Length) return null;
                return {|#0:names[index]|};
            }

            internal static string? WithinRange(SpatialTree<int> tree, int key, string[] names) {
                int index = tree.NearestItem(key);
                return index >= 0 && index < names.Length ? names[index] : null;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("SpatialTree.NearestItem", "names[index]", "-1"));

    [Fact]
    public Task ANullGuardMustDominateTheReadEvenForAnUnannotatedHostResult()
        => VerifyAsync("""
        using System;
        using Rhino.Geometry;

        internal static class Results {
            internal static int Pieces(Brep[] solids, double tolerance, bool check) {
                Brep[] union = Brep.CreateBooleanUnion(solids, tolerance);
                if (check && union is null) return 0;
                return {|#0:union.Length|};
            }

            internal static int Required(Brep[] solids, double tolerance) {
                Brep[] union = Brep.CreateBooleanUnion(solids, tolerance);
                ArgumentNullException.ThrowIfNull(union);
                return union.Length;
            }

            internal static int Optional(Brep[] solids, double tolerance)
                => Brep.CreateBooleanUnion(solids, tolerance)?.Length ?? 0;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Brep.CreateBooleanUnion", "union.Length", "null"));

    [Fact]
    public Task RulingOutNullDoesNotProveThatAJoinProducedACurve()
        => VerifyAsync("""
        using Rhino.Geometry;

        internal static class Results {
            internal static Curve? First(Curve[] pieces, double tolerance) {
                Curve[] joined = Curve.JoinCurves(pieces, tolerance);
                if (joined is null) return null;
                return {|#0:joined[0]|};
            }

            internal static Curve? FirstOrNone(Curve[] pieces, double tolerance)
                => Curve.JoinCurves(pieces, tolerance) is { Length: > 0 } joined ? joined[0] : null;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Curve.JoinCurves", "joined[0]", "an empty array"));

    [Fact]
    public Task ExcludingOneCollapseFailureStillLeavesANegativeArraySize()
        => VerifyAsync("""
        using Rhino.Geometry;

        internal static class Edges {
            internal static int[] Indices(Mesh mesh, double edge) {
                int count = mesh.CollapseFacesByEdgeLength(true, edge);
                int size = count;
                return size == -1 ? [] : {|TRH0401:new int[size]|};
            }

            internal static int[] Allocated(Mesh mesh, double edge) {
                int count = mesh.CollapseFacesByEdgeLength(true, edge);
                return count < 0 ? [] : new int[count];
            }
        }
        """);

    [Fact]
    public Task ReassigningAValidatedJoinInvalidatesItsLengthTest()
        => VerifyAsync("""
        using Rhino.Geometry;

        internal static class Joins {
            internal static Curve? First(Curve[] a, Curve[] b, double tolerance) {
                Curve[] result = Curve.JoinCurves(a, tolerance);
                if (result.Length == 0) return null;
                Curve saved = result[0];
                result = Curve.JoinCurves(b, tolerance);
                return saved.IsClosed ? saved : {|TRH0401:result[0]|};
            }
        }
        """);

    private static Task VerifyAsync(string source, params DiagnosticResult[] expected) {
        CSharpCodeFixTest<UntestedResultRule, RhinoCodeFix> test = new() {
            TestState = { AdditionalFiles = { s_nullResults } },
            TestCode = source,
        };
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
