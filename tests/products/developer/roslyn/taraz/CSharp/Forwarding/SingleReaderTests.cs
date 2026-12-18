using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Forwarding;

public sealed class SingleReaderTests : CodeFixVerifier<SingleReaderRule, CSharpCodeFix, CSharpCodeFixTest<SingleReaderRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FoldsMembersReadOnceWithTheirArgumentsInPlaceOfTheirParameters()
        => VerifyCodeFixAsync(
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

            private int {|#5:Moved|}(int value) => value + offset;

            private static int {|#1:Doubled|}(int value) => value * 2;

            private static int {|#2:Difference|}(int left, int right) => left - right;

            private static int {|#3:Raised|}(int _) => _ + 1;

            private static int {|#4:Halved|}(int value) => value / 2;
        }
        """,
            [
                Diagnostic("TRZ3001").WithLocation(0).WithArguments("Area", "Size"),
                Diagnostic("TRZ3001").WithLocation(1).WithArguments("Doubled", "Called"),
                Diagnostic("TRZ3001").WithLocation(2).WithArguments("Difference", "Reordered"),
                Diagnostic("TRZ3001").WithLocation(3).WithArguments("Raised", "Underscored"),
                Diagnostic("TRZ3001").WithLocation(4).WithArguments("Halved", "Renamed"),
                Diagnostic("TRZ3001").WithLocation(5).WithArguments("Moved", "Grouped"),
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

            internal static int Renamed(int value) => value / 2;
        }
        """);

    [Fact]
    public Task KeepsConstantsNamingTheirLiteralsReadOnce()
        => VerifyAnalyzerAsync(
            """
        internal static class NamedConstants {
            internal static int Run() => Attempt(Retries) + Attempt(DefaultWidth) + Attempt(Flags) + (int)Scale;

            internal static string Tagged(string name) {
                string prefix = Prefix;
                return prefix + name + Marker;
            }

            internal static int Attempt(int retries) => retries;

            private const int Retries = 3;

            private const int DefaultWidth = -18;

            private const int Flags = 0x0001 | 0x00000008 | 0x01000000;

            private static readonly float Scale = 1e3f;

            private const string Prefix = "tag:";

            private static readonly char Marker = '\u2319';
        }
        """);

    [Fact]
    public Task FoldsTwoAdjacentFieldsAfterTheOpeningBraceAloneOrTogether()
        => VerifyCodeFixAsync(
            """
        using System;

        internal static class Joined {
            private static readonly Type {|#0:s_first|} = typeof(string);

            private static readonly Type {|#1:s_second|} = typeof(int);

            internal static string Read() => s_first.Name + s_second.Name;
        }
        """,
            [
                Diagnostic("TRZ3001").WithLocation(0).WithArguments("s_first", "Read"),
                Diagnostic("TRZ3001").WithLocation(1).WithArguments("s_second", "Read"),
            ],
            """
        using System;

        internal static class Joined {
            internal static string Read() => typeof(string).Name + typeof(int).Name;
        }
        """);

    [Fact]
    public Task FoldsGenericAndNestedReadsButNotStructInstanceNamedOrUnsafeMembers()
        => VerifyAnalyzerAsync(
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

            private static int {|#1:Outer|}(int value) => value + 1;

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
            Diagnostic("TRZ3001").WithLocation(0).WithArguments("First", "Copied"),
            Diagnostic("TRZ3001").WithLocation(1).WithArguments("Outer", "Read"));

    [Fact]
    public Task KeepsAMemberTakingTheAddressOfAParameterItsReaderWouldCapture()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal static unsafe class Addresses {
            internal static Func<int, int> Offsets(int source) => offset => Read(source, offset);

            private static int Read(int source, int offset) => *&source + offset;
        }
        """);

    [Fact]
    public Task KeepsFoldsPastThreeLevelsOrNeedingACastParenthesesOrTypeArguments()
        => VerifyAnalyzerAsync(
            """
        using System.Linq;

        internal static class Budgets {
            internal static object[] Mutable(string value) => Box(value);

            private static object[] Box(object value) => Enumerable.Repeat(value, 1).ToArray();

            internal static int Deep(int[] values) {
                int total = 0;
                foreach (int value in values)
                    foreach (int other in values)
                        total += Pick(value, other);

                return total;
            }

            internal static long Cast(int size) => Wide(size) * 2;

            internal static int Grouped(int left, int right) => Sum(left, right) * 2;

            private static int Pick(int value, int other) => value > other ? value > 0 ? 1 : 2 : 3;

            private static long Wide(int size) => size;

            private static int Sum(int left, int right) => left + right;
        }
        """);

    [Fact]
    public Task FoldsAnInstanceMemberReadThroughAnotherInstanceOntoThatInstance()
        => VerifyCodeFixAsync(
            """
        internal sealed class Scaled(int width) {
            private readonly int _width = width;

            internal int Width => _width;

            internal int Compare(Scaled other) => other.Doubled();

            private int {|#0:Doubled|}() => _width * 2;
        }
        """,
            [Diagnostic("TRZ3001").WithLocation(0).WithArguments("Doubled", "Compare")],
            """
        internal sealed class Scaled(int width) {
            private readonly int _width = width;

            internal int Width => _width;

            internal int Compare(Scaled other) => other._width * 2;
        }
        """);

    [Fact]
    public Task FoldsAGenericMemberWithTheTypeArgumentsOfItsRead()
        => VerifyCodeFixAsync(
            """
        internal static class Budgets {
            internal static string Typed() => Described<int>();

            private static string {|#0:Described|}<T>() => typeof(T).Name;
        }
        """,
            [Diagnostic("TRZ3001").WithLocation(0).WithArguments("Described", "Typed")],
            """
        internal static class Budgets {
            internal static string Typed() => typeof(int).Name;
        }
        """);

    [Fact]
    public Task KeepsMembersWhoseBodyWouldReadDifferentlyAtTheReader()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal static class Substituted {
            private static int count;
            private static readonly int factor = Environment.ProcessorCount;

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

            internal static int Ordered(Func<int> next) => Difference(right: next(), left: next());

            private static int Difference(int left, int right) => left - right;

            private static int Square(int value) => value * value;

            private static long Wide(long value) => value * 4;

            private static int Logged(int value) => ++count + value;

            private static int Scaled(int value) => value * factor;
        }
        """);

    [Fact]
    public Task KeepsCallerInformationOverflowContextAndValueCopies()
        => VerifyAnalyzerAsync(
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
    public Task KeepsMembershipCallsRepresentableInAnExpressionTree()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq;
        using System.Linq.Expressions;

        internal static class Filter {
            private static readonly int[] Selected = [8, 13];

            internal static Expression<Func<int, bool>> Create() => value => Selected.Contains(value);
        }
        """);

    [Fact]
    public Task RewritesASetReadOnceToAPatternWithTheSameMembershipButNotASetWithAComparerOwnContainsOrWiderElement()
        => VerifyCodeFixAsync(
            """
        using System;
        using System.Collections.Frozen;
        using System.Collections.Generic;
        using System.Linq;

        public static class ContainedSets {
            private static readonly string[] {|#0:Known|} = ["png", "jpg"];
            private static readonly FrozenSet<char> {|#1:Separators|} = new[] { ',', ';' }.ToFrozenSet();
            private static readonly long[] Counts = [1L, 2L];
            private static readonly HashSet<string> {|#2:Kinds|} = new() { "a", "b" };
            private static readonly FrozenSet<string> Frozen = new[] { "a" }.ToFrozenSet(StringComparer.OrdinalIgnoreCase);
            private static readonly HashSet<string> Folded = new(StringComparer.OrdinalIgnoreCase) { "a" };
            private static readonly CustomSet Custom = new() { "a" };
            private static readonly ICollection<string> Folding = new FoldingSet { "a" };

            public static bool Unsupported(string extension) => !Known.Contains(extension);

            public static bool Split(char letter) => Separators.Contains(letter);

            public static bool Counted(int value) => Counts.Contains(value);

            public static bool Kind(string text) => Kinds.Contains(text);

            public static bool FrozenContains(string value) => Frozen.Contains(value);

            public static bool Seen(string text) => Folded.Contains(text);

            public static bool Found(string value) => Custom.Contains(value);

            public static bool Matched(string value) => Folding.Contains(value);
        }

        public sealed class CustomSet : HashSet<string> {
            internal new bool Contains(string value) => false;
        }

        public sealed class FoldingSet() : HashSet<string>(StringComparer.OrdinalIgnoreCase);

        namespace Custom {
            internal static class Membership {
                internal static bool Contains(this string[] values, string value) => false;
            }

            internal static class Values {
                private static readonly string[] Names = ["a"];

                internal static bool Found(string value) => Names.Contains(value);
            }
        }
        """,
            [
                Diagnostic("TRZ3001").WithLocation(0).WithArguments("Known", "Unsupported"),
                Diagnostic("TRZ3001").WithLocation(1).WithArguments("Separators", "Split"),
                Diagnostic("TRZ3001").WithLocation(2).WithArguments("Kinds", "Kind"),
            ],
            """
        using System;
        using System.Collections.Frozen;
        using System.Collections.Generic;
        using System.Linq;

        public static class ContainedSets {
            private static readonly long[] Counts = [1L, 2L];
            private static readonly FrozenSet<string> Frozen = new[] { "a" }.ToFrozenSet(StringComparer.OrdinalIgnoreCase);
            private static readonly HashSet<string> Folded = new(StringComparer.OrdinalIgnoreCase) { "a" };
            private static readonly CustomSet Custom = new() { "a" };
            private static readonly ICollection<string> Folding = new FoldingSet { "a" };

            public static bool Unsupported(string extension) => extension is not "png" and not "jpg";

            public static bool Split(char letter) => letter is ',' or ';';

            public static bool Counted(int value) => Counts.Contains(value);

            public static bool Kind(string text) => text is "a" or "b";

            public static bool FrozenContains(string value) => Frozen.Contains(value);

            public static bool Seen(string text) => Folded.Contains(text);

            public static bool Found(string value) => Custom.Contains(value);

            public static bool Matched(string value) => Folding.Contains(value);
        }

        public sealed class CustomSet : HashSet<string> {
            internal new bool Contains(string value) => false;
        }

        public sealed class FoldingSet() : HashSet<string>(StringComparer.OrdinalIgnoreCase);

        namespace Custom {
            internal static class Membership {
                internal static bool Contains(this string[] values, string value) => false;
            }

            internal static class Values {
                private static readonly string[] Names = ["a"];

                internal static bool Found(string value) => Names.Contains(value);
            }
        }
        """);

    [Fact]
    public Task FoldingARecursiveStepPreservesTheExitAndLeavesAnUnreachableCycleAlone()
        => VerifyCodeFixAsync(
            """
            internal static class Walk {
                internal static int Start(int remaining) => Count(remaining);

                private static int Count(int remaining) => remaining > 0 ? Step(remaining) : 0;

                private static int {|#0:Step|}(int remaining) => Count(remaining - 1);

                private static int Even(int n) => n == 0 ? 1 : Odd(n - 1);

                private static int Odd(int n) => n == 0 ? 0 : Even(n - 1);
            }
            """,
            [Diagnostic("TRZ3001").WithLocation(0).WithArguments("Step", "Count")],
            """
            internal static class Walk {
                internal static int Start(int remaining) => Count(remaining);

                private static int Count(int remaining) => remaining > 0 ? Count(remaining - 1) : 0;

                private static int Even(int n) => n == 0 ? 1 : Odd(n - 1);

                private static int Odd(int n) => n == 0 ? 0 : Even(n - 1);
            }
            """);

    [Fact]
    public Task FoldsAChainOfSingleReaderMembersDownToItsNamedConstant()
        => VerifyCodeFixAsync(
            """
        internal static class Sample {
            internal static int Value => ReadRead();

            private const int ReadValue = 1;

            private static int {|TRZ3001:ReadRead|}() => Read();

            private static int {|TRZ3001:Read|}() => ReadReadRead();

            private static int {|TRZ3001:ReadReadRead|}() => ReadValue;
        }
        """,
            """
        internal static class Sample {
            internal static int Value => ReadValue;

            private const int ReadValue = 1;
        }
        """);

    [Fact]
    public Task FixAllRespectsDocumentProjectAndSolutionBoundaries()
        => new CSharpCodeFixTest<SingleReaderRule, CSharpCodeFix> {
            NumberOfFixAllInDocumentIterations = 3,
            NumberOfFixAllInProjectIterations = 2,
            NumberOfFixAllIterations = 1,
            TestState = {
                Sources = {
                    ("/First.cs", """
                internal static class First {
                    internal static int Value => Read(1);

                    private static int {|TRZ3001:Read|}(int read) => read;
                }
                """),
                    ("/Second.cs", """
                internal static class Second {
                    internal static int Value => Read(2);

                    private static int {|TRZ3001:Read|}(int read) => read + 1;
                }
                """),
                },
                AdditionalProjects = {
                    ["Other"] = {
                        Sources = {
                            ("/Other/First.cs", """
                        internal static class First {
                            internal static int Value => Read(3);

                            private static int {|TRZ3001:Read|}(int read) => read * 2;
                        }
                        """),
                        },
                    },
                },
            },
            FixedState = {
                Sources = {
                    ("/First.cs", """
                internal static class First {
                    internal static int Value => 1;
                }
                """),
                    ("/Second.cs", """
                internal static class Second {
                    internal static int Value => 2 + 1;
                }
                """),
                },
                AdditionalProjects = {
                    ["Other"] = {
                        Sources = {
                            ("/Other/First.cs", """
                        internal static class First {
                            internal static int Value => 3 * 2;
                        }
                        """),
                        },
                    },
                },
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task KeepsAMethodWhoseLambdaWouldNestInsideTheLambdaOfAnOverloadedGenericCall()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Generic;
        using System.Linq;

        internal static class Totals {
            internal static IEnumerable<int> Each(IEnumerable<int[]> rows) => rows.Select(row => Total(row));

            private static int Total(int[] values) => values.Sum(cell => cell * 2);
        }
        """);

    [Fact]
    public Task AUserConversionInAStaticFieldMustNotRunAgainAtEveryRead()
        => VerifyAnalyzerAsync(
            """
        internal readonly record struct Ticket(int Id) {
            private static int issued;

            public static implicit operator Ticket(int seed) => new(seed + ++issued);
        }

        internal static class Queue {
            private static readonly Ticket First = 1;

            internal static Ticket Peek() => First;
        }
        """);
}
