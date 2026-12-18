using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.CallResult;

public sealed class DroppedStructEditTests : CodeFixVerifier<DroppedStructEditRule, CSharpCodeFix, CSharpCodeFixTest<DroppedStructEditRule, CSharpCodeFix>, DefaultVerifier> {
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
                    {|TRZ3048:curve.PointAtStart.Transform(transform)|};
                }

                internal static void Shifted(Transform transform) {
                    {|TRZ3048:s_origin.Transform(transform)|};
                }

                internal static void Each(Point3d[] points, Transform transform) {
                    foreach (Point3d point in points) {|TRZ3048:point.Transform(transform)|};
                }

                internal static void Counted() {
                    {|TRZ3048:Current.Bump()|};
                }
            }
            """);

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

    [Fact]
    public Task OnlyWritableReferencesCarryTheEditBackToTheArray()
        => VerifyAnalyzerAsync(
            """
            using Rhino.Geometry;

            internal static class Path {
                private static ref Point3d Edit(Point3d[] points) => ref points[0];
                private static ref readonly Point3d Read(Point3d[] points) => ref points[0];

                internal static void Defensive(in Point3d point, Transform change) => {|TRZ3048:point.Transform(change)|};

                internal static void Writable(ref Point3d point, Transform change) => point.Transform(change);

                internal static void Move(Point3d[] points, Transform change) {
                    Edit(points).Transform(change);
                    {|TRZ3048:Read(points).Transform(change)|};
                    foreach (ref Point3d point in System.MemoryExtensions.AsSpan(points)) point.Transform(change);
                }
            }
            """);

    [Fact]
    public Task ASourceMethodCanWriteThroughAnotherMemberOrMerelyObserveTheReceiver() => VerifyAnalyzerAsync(
        """
        internal struct Count {
            private int _value;
            internal void Step() => Increment();
            private void Increment() => _value++;
            internal void Inspect() => System.Console.WriteLine(_value);
        }

        internal static class Cells {
            internal static void Update(in Count snapshot, ref Count stored) {
                snapshot.Inspect();
                {|TRZ3048:snapshot.Step()|};
                stored.Step();
            }
        }
        """);
}
