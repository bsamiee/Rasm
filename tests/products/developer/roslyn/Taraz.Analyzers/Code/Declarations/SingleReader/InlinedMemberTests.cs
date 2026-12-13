using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations.SingleReader;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InlinedMemberTests : CSharpCodeFixVerifier<SingleReaderAnalyzer, SingleReaderCodeFix> {
    [Fact]
    public Task PreservesCallerInformationOverflowContextAndValueCopies() => VerifyAnalyzerAsync(
        """
        using System.Runtime.CompilerServices;

        internal struct Cell {
            internal int Value;
        }

        internal static class Readings {
            private const int Limit = 5;

            internal static string DescribeLimit() => Describe(Limit);

            internal static string GetName() {
                string readCaller = ReadCaller();
                return readCaller;
            }

            internal static int Add(int value) {
                checked {
                    int twice = Twice(value);
                    return twice;
                }
            }

            internal static int UpdateCopy(Cell held) {
                int updated = Updated(held);
                return held.Value + updated;
            }

            private static string ReadCaller() => Caller();

            private static int Twice(int value) => value + value;

            private static int Updated(Cell held) => ++held.Value;

            internal static string Caller([CallerMemberName] string name = "") => name;

            internal static string Describe(int limit, [CallerArgumentExpression(nameof(limit))] string expression = "") => expression;
        }
        """);

    [Fact]
    public Task SubstitutesBothTheConstructedTypeAndItsArgumentWhenInlining() => VerifyCodeFixAsync(
        """
        internal static class Types {
            internal static string IntType(int source) {
                string described = {|#1:Described(source)|};
                return described;
            }

            private static string {|#0:Described|}<T>(T value) => typeof(T).Name + value;
        }
        """,
        [Diagnostic("TRZ3001").WithLocation(0).WithLocation(1).WithArguments("Described", "IntType")],
        """
        internal static class Types {
            internal static string IntType(int source) {
                string described = typeof(int).Name + source;
                return described;
            }
        }
        """);

    [Fact]
    public Task InlinesMembersReadOnceIntoTheLocalOfTheirNameAndKeepsOneReadUnderAnotherName() => VerifyCodeFixAsync(
        """
        using System;
        using System.Linq;

        internal sealed class Inlined(int offset, int width, int height) {
            internal static int Called(int value) {
                int doubled = Inlined.Doubled(value);
                return doubled + 1;
            }

            internal static int Reordered(int left, int right) {
                int difference = Difference(right: right, left: left);
                return difference;
            }

            internal static int Underscored(int value) {
                int raised = Raised(value);
                return raised;
            }

            internal int[] Grouped(int[] values) {
                Func<int, int> moved = Moved;
                return [.. values.Select(moved)];
            }

            internal int Size() {
                int area = Area;
                return area + offset;
            }

            internal static int Renamed(int value) => Halved(value);

            private int {|#0:Area|} => width * height;

            private int {|#1:Moved|}(int value) => value + offset;

            private static int {|#2:Doubled|}(int value) => value * 2;

            private static int {|#3:Difference|}(int left, int right) => left - right;

            private static int {|#4:Raised|}(int _) => _ + 1;

            private static int Halved(int value) => value / 2;
        }
        """,
        [
            Diagnostic("TRZ3001").WithLocation(0).WithArguments("Area", "Size").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
            Diagnostic("TRZ3001").WithLocation(1).WithArguments("Moved", "Grouped").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
            Diagnostic("TRZ3001").WithLocation(2).WithArguments("Doubled", "Called").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
            Diagnostic("TRZ3001").WithLocation(3).WithArguments("Difference", "Reordered").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
            Diagnostic("TRZ3001").WithLocation(4).WithArguments("Raised", "Underscored").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        ],
        """
        using System;
        using System.Linq;

        internal sealed class Inlined(int offset, int width, int height) {
            internal static int Called(int value) {
                int doubled = value * 2;
                return doubled + 1;
            }

            internal static int Reordered(int left, int right) {
                int difference = left - right;
                return difference;
            }

            internal static int Underscored(int value) {
                int raised = value + 1;
                return raised;
            }

            internal int[] Grouped(int[] values) {
                Func<int, int> moved = value => value + offset;
                return [.. values.Select(moved)];
            }

            internal int Size() {
                int area = width * height;
                return area + offset;
            }

            internal static int Renamed(int value) => Halved(value);

            private static int Halved(int value) => value / 2;
        }
        """);

    [Fact]
    public Task IgnoresMembersWhoseBodyWouldReadDifferentlyInTheLocal() => VerifyAnalyzerAsync(
        """
        internal static class Substituted {
            private static int count;
            private static readonly int factor = 4;

            internal static int Squared(int value) {
                int square = Square(value + 1);
                return square;
            }

            internal static long Widened(int value) {
                long wide = Wide(value);
                return wide;
            }

            internal static int Divided(int divisor) {
                int logged = Logged(10 / divisor);
                return logged;
            }

            internal static int Shadowed(int factor) {
                int scaled = Scaled(2);
                return scaled + factor;
            }

            internal static int Wrapped(int value) {
                int combined = Combined(value);
                return combined;
            }

            private static int Square(int value) => value * value;

            private static long Wide(long value) => value * 4;

            private static int Logged(int value) => ++count + value;

            private static int Scaled(int value) => value * factor;

            private static int Combined(int value) =>
                value
                + 1;
        }
        """);

    [Fact]
    public Task ReportsAGenericMemberAndIgnoresMembersTheReaderCannotHoldOrAnotherReadKeeps() => VerifyAnalyzerAsync(
        """
        internal readonly struct Grid(int width) {
            internal int Shifted(int row) {
                int offset = Offset(row);
                return offset;
            }

            private int Offset(int row) => row * width;
        }

        internal static class Kept {
            internal static int Copied(int[] values) {
                int first = First(values);
                return first;
            }

            internal static int Doubled(int value) {
                int twice = Twice(value);
                return twice;
            }

            internal static string Name => nameof(Twice);

            private static T {|#0:First|}<T>(T[] values) => values[0];

            private static int Twice(int value) => value * 2;

            private static int Outer(int value) => value + 1;

            internal static class Nested {
                internal static int Read(int value) {
                    int outer = Outer(value);
                    return outer;
                }
            }
        }

        internal static class Pointers {
            internal static int Read(nint address) {
                int pointed = Pointed(address);
                return pointed;
            }

            private static unsafe int Pointed(nint address) => *(int*)address;
        }
        """,
        Diagnostic("TRZ3001").WithLocation(0).WithArguments("First", "Copied").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations));
}
