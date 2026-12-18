using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.CallResult;

public sealed class DroppedStructEditTests : CodeFixVerifier<DroppedStructEditRule, CSharpCodeFix, CSharpCodeFixTest<DroppedStructEditRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsAWritingStructMethodCalledOnACopy()
        => VerifyAnalyzerAsync(
            """
            using System.Drawing;

            internal struct Counter {
                private int _count;

                internal readonly int Count => _count;

                internal void Bump() => _count++;
            }

            internal static class Sites {
                private static readonly Point s_origin = Point.Empty;

                internal static Counter Current => default;

                internal static void Moved(Rectangle bounds) {
                    {|TRZ3048:bounds.Location.Offset(1, 2)|};
                }

                internal static void Shifted() {
                    {|TRZ3048:s_origin.Offset(1, 2)|};
                }

                internal static void Each(Point[] points) {
                    foreach (Point point in points) {|TRZ3048:point.Offset(1, 2)|};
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
            using System.Drawing;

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

                internal static Point Moved(Rectangle bounds) {
                    Point start = bounds.Location;
                    start.Offset(1, 2);
                    Current.Show();
                    Current.Split(out int half);
                    Held.Dispose();
                    Pinned.Close();
                    return new Point(start.X + half, start.Y);
                }
            }
            """);

    [Fact]
    public Task OnlyWritableReferencesCarryTheEditBackToTheArray()
        => VerifyAnalyzerAsync(
            """
            using System.Drawing;

            internal static class Path {
                private static ref Point Edit(Point[] points) => ref points[0];
                private static ref readonly Point Read(Point[] points) => ref points[0];

                internal static void Defensive(in Point point) => {|TRZ3048:point.Offset(1, 2)|};

                internal static void Writable(ref Point point) => point.Offset(1, 2);

                internal static void Move(Point[] points) {
                    Edit(points).Offset(1, 2);
                    {|TRZ3048:Read(points).Offset(1, 2)|};
                    foreach (ref Point point in System.MemoryExtensions.AsSpan(points)) point.Offset(1, 2);
                }
            }
            """);

    [Fact]
    public Task ASourceMethodCanWriteThroughAnotherMemberOrMerelyObserveTheReceiver()
        => VerifyAnalyzerAsync(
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
