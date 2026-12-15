using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DroppedStructEditTests : CSharpAnalyzerVerifier<DroppedStructEditRule> {
    [Fact]
    public Task ReportsAWritingStructMethodCalledOnACopy()
        => VerifyAnalyzerAsync(
            """
            using Rhino.Geometry;

            internal struct Counter {
                private int _count;

                internal readonly int Count => _count;

                internal void Bump() => _count++;
            }

            internal static class Sites {
                private static readonly Point3d s_origin = Point3d.Origin;

                internal static Counter Current => default;

                internal static void Moved(Curve curve, Transform transform) {
                    {|#0:curve.PointAtStart.Transform(transform)|};
                }

                internal static void Shifted(Transform transform) {
                    {|#1:s_origin.Transform(transform)|};
                }

                internal static void Each(Point3d[] points, Transform transform) {
                    foreach (Point3d point in points) {|#2:point.Transform(transform)|};
                }

                internal static void Counted() {
                    {|#3:Current.Bump()|};
                }
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("Transform", "curve.PointAtStart"),
            Diagnostic().WithLocation(1).WithArguments("Transform", "s_origin"),
            Diagnostic().WithLocation(2).WithArguments("Transform", "point"),
            Diagnostic().WithLocation(3).WithArguments("Bump", "Current"));

    [Fact]
    public Task KeepsLocalsReadonlyMethodsOutArgumentsReleasesAndHandles()
        => VerifyAnalyzerAsync(
            """
            using System;
            using Rhino.Geometry;

            internal struct Counter {
                private int _count;

                internal readonly int Count => _count;

                internal readonly void Show() => Console.WriteLine(_count);

                internal void Split(out int half) => _count = half = _count / 2;
            }

            internal struct Lease : IDisposable {
                private int _count;

                internal readonly int Count => _count;

                public void Dispose() => _count = 0;
            }

            internal struct Native {
                private nint _handle;

                internal readonly nint Handle => _handle;

                internal void Close() => _handle = 0;
            }

            internal static class Sites {
                internal static Counter Current => default;

                internal static Lease Held => default;

                internal static Native Pinned => default;

                internal static Point3d Moved(Curve curve, Transform transform) {
                    Point3d start = curve.PointAtStart;
                    start.Transform(transform);
                    Current.Show();
                    Current.Split(out int half);
                    Held.Dispose();
                    Pinned.Close();
                    return start + new Vector3d(half, 0d, 0d);
                }
            }
            """);
}
