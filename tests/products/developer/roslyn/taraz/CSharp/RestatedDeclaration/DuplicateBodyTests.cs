using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.CSharp.Declarations;
using Xunit;

namespace Taraz.Tests.CSharp.RestatedDeclaration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DuplicateBodyTests : CSharpRuleTest<DuplicateBodyRule> {
    [Fact]
    public Task MatchesRenamedBindingsAndResolvedCalls()
        => VerifyAnalyzerAsync(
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
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(1).WithLocation(0));

    [Fact]
    public Task EveryCopyPointsToTheFirstDeclarationAcrossPartialFiles()
        => new CSharpCodeFixTest<DuplicateBodyRule, CSharpCodeFix> {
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
                    ("Totals.cs", """
                internal static partial class Rows {
                    private static int {|#2:Blocks|}(int count, int capacity) => (count + capacity - 1) / capacity;
                }
                """),
                },
            },
            ExpectedDiagnostics = {
                new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(1).WithLocation(0),
                new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(2).WithLocation(0),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task MatchesSwitchBindingsWithoutConfusingFields()
        => VerifyAnalyzerAsync(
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
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(1).WithLocation(0));

    [Fact]
    public Task MatchesListPatternsAndRecordCopiesWithTheSameSlots()
        => VerifyAnalyzerAsync(
            """
        internal static class Inventory {
            private record Bin(int Stored, int Reserved);

            private static int {|#0:Stock|}(int[] amounts) =>
                amounts is [var start, .. var remainder] ? start + remainder.Length : 0;

            private static int {|#1:Available|}(int[] quantities) =>
                quantities is [var first, .. var rest] ? first + rest.Length : 0;

            private static int Balance(int[] quantities) =>
                quantities is [.. var rest, var last] ? last + rest.Length : 0;

            private static Bin {|#2:Stocked|}(Bin entry, int count) => entry with { Stored = entry.Stored + count };
            private static Bin {|#3:Received|}(Bin previous, int quantity) => previous with { Stored = previous.Stored + quantity };
            private static Bin Allocated(Bin previous, int quantity) => previous with { Reserved = previous.Stored + quantity };

            private static int {|#4:Usable|}(Bin? item) => item switch {
                (var stock, var reserved) => stock - reserved,
                null => throw new System.ArgumentNullException(),
            };
            private static int {|#5:Free|}(Bin? entry) => entry switch {
                (var stored, var held) => stored - held,
                null => throw new System.ArgumentNullException(),
            };
            private static int Held(Bin? entry) => entry switch {
                (var stored, var held) => held - stored,
                null => throw new System.ArgumentNullException(),
            };
        }
        """,
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(1).WithLocation(0),
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(3).WithLocation(2),
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(5).WithLocation(4));

    [Fact]
    public Task MatchesInterpolatedValuesAndOutVariablesWhilePreservingFormatAndDeclarationIdentity()
        => VerifyAnalyzerAsync(
            """
        using System.Reflection;

        internal static class Readings {
            private static string {|#0:Formatted|}(int reading) => $"Reading {reading + 1,4:X}";
            private static string {|#1:Rendered|}(int sample) => $"Reading {sample + 1,4:X}";
            private static string FormattedDecimal(int reading) => $"Reading {reading + 1,4:D}";
            private static string FormattedRight(int reading) => $"Reading {reading + 1,-4:X}";

            private static int {|#2:Load|}(string text) => int.TryParse(text, out int amount) ? amount + 1 : 0;
            private static int {|#3:Parse|}(string source) => int.TryParse(source, out int result) ? result + 1 : 0;
            private static int LoadTwo(string first, string second) =>
                int.TryParse(first, out int start) && int.TryParse(second, out int finish) ? start + finish : 0;
            private static int ParseTwo(string first, string second) =>
                int.TryParse(first, out int start) && int.TryParse(second, out int finish) ? start + start : 0;

            private static string Exact() => MethodBase.GetCurrentMethod()!.Name.ToUpperInvariant();
            private static string Display() => MethodBase.GetCurrentMethod()!.Name.ToUpperInvariant();
        }
        """,
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(1).WithLocation(0),
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(3).WithLocation(2));

    [Fact]
    public Task PreservesDifferentCalleeBindingsEffectsAndContracts()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;

        internal class Rows {
            private static int Lower(int start, int width) => unchecked(start + width - 1);
            private static int Upper(int start, int width) => checked(start + width - 1);
            private static int Changed(int start, int width) => unchecked(width + start - 1);
            private static int Other(int start, int width) => unchecked(start + width - 2);
            private static decimal Cents(decimal amount) => amount * 1.00m;
            private static decimal Units(decimal amount) => amount * 1m;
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

    [Fact]
    public Task IdenticalCalculationsWithDifferentReceiverOrNullContractsAreNotDuplicates()
        => VerifyAnalyzerAsync(
            """
        internal struct Labels {
            internal readonly string Title(string text) => text.Trim().ToUpperInvariant();
            internal string Mutable(string text) => text.Trim().ToUpperInvariant();
            internal static string Static(string text) => text.Trim().ToUpperInvariant();
            internal readonly string? Optional(string text) => text.Trim().ToUpperInvariant();
        }
        """);

    [Fact]
    public Task ProtectedImplementationsShareABodyWhileVirtualDispatchStaysDistinct()
        => VerifyAnalyzerAsync(
            """
        public class Grid {
            protected int {|#0:Page|}(int item, int width) => (item - 1) / width;
            protected int {|#1:Row|}(int offset, int columns) => (offset - 1) / columns;
            protected virtual int Section(int index, int count) => (index - 1) / count;
        }
        """,
            new DiagnosticResult("TNET0106", DiagnosticSeverity.Error).WithLocation(1).WithLocation(0));
}
