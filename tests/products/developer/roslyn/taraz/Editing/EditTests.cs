using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.Editing;

public sealed class EditTests : CodeFixVerifier<SingleReaderRule, CSharpCodeFix, CSharpCodeFixTest<SingleReaderRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RepeatingTupleNamesCanSpendOnlyTheTwoNamesFreedByTheMethodAndParameter()
        => VerifyCodeFixAsync("""
        public static class Offsets {
            public static bool Spatial() => Three(default((int East, int North, int Up)[]));
            public static bool Planar() => Two(default((int East, int North, int)[]));

            private static bool Three((int, int, int)[]? points) => ReferenceEquals(points, points);
            private static bool {|TRZ3001:Two|}((int, int, int)[]? points) => ReferenceEquals(points, points);
        }
        """,
        """
        public static class Offsets {
            public static bool Spatial() => Three(default((int East, int North, int Up)[]));
            public static bool Planar() => ReferenceEquals(default((int East, int North, int)[]), default((int East, int North, int)[]));

            private static bool Three((int, int, int)[]? points) => ReferenceEquals(points, points);
        }
        """);

    public static TheoryData<string, string> RepeatedOperands
        => new() {
            { "(int)2L", "int" },
            { "(1 + 1)", "int" },
            { "Units.Pair", "int" },
            { "Units<int>.Pair", "System.Int32" },
            { "default(\n            int)", "int" },
        };

    [Theory]
    [MemberData(nameof(RepeatedOperands))]
    public Task FoldingAConstantCannotIncreaseAnyIndividualCost(string operand, string type)
        => VerifyAnalyzerAsync(
            $$"""
            public static class Units { public const int Pair = 2; }
            public static class Units<T> { public const int Pair = 2; }

            public static class Totals {
                public static int Sum() => Scale({{operand}});
                private static {{type}} Scale({{type}} n) => n + n + n;
            }
            """);

    [Fact]
    public Task CrossingFilesMovesTheCastAndRemovesOnlyItsDeclaration()
        => new CSharpCodeFixTest<SingleReaderRule, CSharpCodeFix> {
            TestState = {
                Sources = {
                    ("/Totals.cs", """
                    public static partial class Totals {
                        public static long Cost(int count) => Wide(count) * count;
                    }
                    """),
                    ("/Units.cs", """
                    public static partial class Totals {
                        public const int Minimum = 1;
                        private static long {|TRZ3001:Wide|}(int units) => (long)units;
                    }
                    """),
                },
            },
            FixedState = {
                Sources = {
                    ("/Totals.cs", """
                    public static partial class Totals {
                        public static long Cost(int count) => (long)count * count;
                    }
                    """),
                    ("/Units.cs", """
                    public static partial class Totals {
                        public const int Minimum = 1;
                    }
                    """),
                },
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task MovingAnImportedConstantCannotBindItToTheReadersImport()
        => new CSharpCodeFixTest<SingleReaderRule, CSharpCodeFix> {
            TestState = {
                Sources = {
                    ("/Retail.cs", """
                    using static Retail;

                    public static class Retail { public const int Fee = 20; }
                    public static partial class Pricing {
                        public static int Charge(int cents) => Fee + Cost(cents);
                    }
                    """),
                    ("/Wholesale.cs", """
                    using static Wholesale;

                    public static class Wholesale { public const int Fee = 5; }
                    public static partial class Pricing {
                        private static int Cost(int cents) => cents + Fee;
                    }
                    """),
                },
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task SubstitutionCannotCaptureTheOuterPriceAsTheLambdaParameter()
        => VerifyAnalyzerAsync("""
        using System;

        public static class Pricing {
            public static Func<int, bool> Rule(int price) => Above(price);
            private static Func<int, bool> Above(int limit) => price => price > limit;
        }
        """);

    [Fact]
    public Task RemovingAnImplicitWideningWouldSelectTheDollarsOverload()
        => VerifyAnalyzerAsync("""
        public static class Pricing {
            public static decimal Charge(int cents) => Rate(Wide(cents));
            private static long Wide(int cents) => cents;
            public static decimal Rate(int dollars) => dollars;
            public static decimal Rate(long cents) => cents / 100m;
        }
        """);

    [Fact]
    public Task ABranchCanOpenTheThirdLevelButCannotOpenAFourth()
        => VerifyCodeFixAsync("""
        public static class Charges {
            public static int Local(int amount, bool valid, bool taxable)
                => valid ? taxable ? LocalFee(amount) : amount : 0;
            public static int Total(int amount, bool valid, bool taxable, bool local)
                => valid ? taxable ? local ? Fee(amount) : amount : 0 : -1;

            private static int {|TRZ3001:LocalFee|}(int amount) => amount > 0 ? amount : 0;
            private static int Fee(int amount) => amount > 0 ? amount : 0;
        }
        """,
        """
        public static class Charges {
            public static int Local(int amount, bool valid, bool taxable)
                => valid ? taxable ? amount > 0 ? amount : 0 : amount : 0;
            public static int Total(int amount, bool valid, bool taxable, bool local)
                => valid ? taxable ? local ? Fee(amount) : amount : 0 : -1;

            private static int Fee(int amount) => amount > 0 ? amount : 0;
        }
        """);
}

public sealed class NestedEditTests : CodeFixVerifier<MapFlattenRule, CSharpCodeFix, CSharpCodeFixTest<MapFlattenRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FixAllRetainsBothNestedEditsInEvaluationOrderInOnePass()
        => new CSharpCodeFixTest<MapFlattenRule, CSharpCodeFix> {
            TestCode = """
                using LanguageExt;

                public static class Pricing {
                    public static Option<int> Total(Option<string> input)
                        => {|TRZ1012:{|TRZ1012:input.Map(Parse).Flatten()|}.Map(Discount).Flatten()|};

                    private static Option<int> Parse(string value) => value.Length;
                    private static Option<int> Discount(int amount) => amount / 2;
                }
                """,
            FixedCode = """
                using LanguageExt;

                public static class Pricing {
                    public static Option<int> Total(Option<string> input)
                        => input.Bind(Parse).Bind(Discount);

                    private static Option<int> Parse(string value) => value.Length;
                    private static Option<int> Discount(int amount) => amount / 2;
                }
                """,
            NumberOfIncrementalIterations = 2,
            NumberOfFixAllIterations = 1,
        }.RunAsync(TestContext.Current.CancellationToken);
}
