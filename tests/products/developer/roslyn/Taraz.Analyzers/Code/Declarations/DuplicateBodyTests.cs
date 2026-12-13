using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DuplicateBodyTests : CSharpAnalyzerVerifier<DuplicateBodyAnalyzer> {
    [Fact]
    public Task MatchesRenamedBindingsAndResolvedCalls() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq;

        internal static class Rows {
            private static int {|#0:Sum|}(int[] values, int stride) {
                var start = Math.Abs(stride);
                return values.Where(item => item > start).Sum();
            }

            private static int Total(int[] input, int padding) {
                int limit = int.Abs(padding);
                return input.Where(number => number > limit).Sum();
            }

            private static int {|#1:Combined|}(int[] input, int padding) {
                int limit = Math.Abs(padding);
                return Enumerable.Where(input, candidate => candidate > limit).Sum();
            }
        }
        """,
        Diagnostic("TRZ3037").WithLocation(1).WithLocation(0).WithArguments("Combined", "Sum"));

    [Fact]
    public Task MatchesExpressionBodiesAndReturnsAcrossPartialFiles() => VerifyAsync(new CSharpAnalyzerTest<DuplicateBodyAnalyzer> {
        TestState = {
            Sources = {
                ("Orders.cs", """
                internal static partial class Rows {
                    private static int {|#0:Rounded|}(int position, int stride) => (position + stride - 1) / stride;
                }
                """),
                ("Routes.cs", """
                internal static partial class Rows {
                    private static int {|#1:Ceiling|}(int offset, int width) {
                        return (offset + width - 1) / width;
                    }
                }
                """),
            },
        },
    }, Diagnostic("TRZ3037").WithLocation(1).WithLocation(0).WithArguments("Ceiling", "Rounded"));

    [Fact]
    public Task MatchesSwitchBindingsWithoutConfusingFields() => VerifyAnalyzerAsync(
        """
        internal sealed class Recorders {
            private readonly int _floor = 2;
            private readonly int _limit = 3;

            private record Box(int Length);

            private int {|#0:Measured|}(Box value) => value switch {
                { Length: var length } when length > _floor => length - _floor,
                _ => 0,
            };

            private int {|#1:Verified|}(Box input) => input switch {
                { Length: var remaining } when remaining > _floor => remaining - _floor,
                _ => 0,
            };

            private int Trimmed(Box input) => input switch {
                { Length: var remaining } when remaining > _limit => remaining - _limit,
                _ => 0,
            };
        }
        """,
        Diagnostic("TRZ3037").WithLocation(1).WithLocation(0).WithArguments("Verified", "Measured"));

    [Fact]
    public Task PreservesDifferentCalleeBindingsEffectsAndContracts() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;

        internal class Rows {
            private static int Lower(int start, int width) => unchecked(start + width - 1);
            private static int Upper(int start, int width) => checked(start + width - 1);
            private static int Changed(int start, int width) => unchecked(width + start - 1);
            private static int Other(int start, int width) => unchecked(start + width - 2);
            private static double Signed(int item) => item / -0.0 + item;
            private static double Unsigned(int item) => item / 0.0 + item;
            private static int Method(int value) => Math.Abs(value) + 1;
            private static int SameName(int value) => int.Abs(value) + 1;
            private static string Text(int row) => Show(row + 1);
            private static string OtherText(int line) => Show(line + 1);
            private static string Show(int value, [CallerArgumentExpression(nameof(value))] string text = "") => text;
            private static Expression<Func<int, int>> Quoted() => row => Math.Abs(row) + 1;
            private static Expression<Func<int, int>> OtherQuoted() => col => Math.Abs(col) + 1;
            public static int PublicOne(int value) => Math.Abs(value) + 1;
            public static int PublicTwo(int value) => Math.Abs(value) + 1;
            private static int ForwardOne(int value) => Method(value);
            private static int ForwardTwo(int value) => Method(value);
            private static int LocalOne(int value) => value switch { > 0 => value - 1, _ => value + 1 };
            private static int LocalTwo(int value) => value switch { > 1 => value - 1, _ => value + 1 };
            private static int LocalThree(int value) => value switch { >= 0 => value - 1, _ => value + 1 };
        }
        """);
}
