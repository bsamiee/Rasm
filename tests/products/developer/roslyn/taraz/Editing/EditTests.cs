using Taraz.CSharp.Declarations;
using Xunit;

namespace Taraz.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EditTests : CSharpRuleTest<SingleReaderRule> {
    [Fact]
    public Task RepeatingTupleNamesCanSpendOnlyTheTwoNamesFreedByTheMethodAndParameter()
        => VerifyCodeFixAsync("""
        public static class Offsets {
            public static bool Spatial() => Three(default((int East, int North, int Up)[]));
            public static bool Planar() => Two(default((int East, int North, int)[]));

            private static bool Three((int, int, int)[]? points) => ReferenceEquals(points, points);
            private static bool {|TNET0101:Two|}((int, int, int)[]? points) => ReferenceEquals(points, points);
        }
        """,
        """
        public static class Offsets {
            public static bool Spatial() => Three(default((int East, int North, int Up)[]));
            public static bool Planar() => ReferenceEquals(default((int East, int North, int)[]), default((int East, int North, int)[]));

            private static bool Three((int, int, int)[]? points) => ReferenceEquals(points, points);
        }
        """);

    [Theory]
    [InlineData("(int)2L", "int")]
    [InlineData("(1 + 1)", "int")]
    [InlineData("Units.Pair", "int")]
    [InlineData("Units<int>.Pair", "System.Int32")]
    [InlineData("default(\n            int)", "int")]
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
        => VerifyEditsAsync([
            ("/Totals.cs", """
            public static partial class Totals {
                public static long Cost(int count) => Wide(count) * count;
            }
            """,
            """
            public static partial class Totals {
                public static long Cost(int count) => (long)count * count;
            }
            """),
            ("/Units.cs", """
            public static partial class Totals {
                public const int Minimum = 1;
                private static long {|TNET0101:Wide|}(int units) => (long)units;
            }
            """,
            """
            public static partial class Totals {
                public const int Minimum = 1;
            }
            """),
        ]);

    [Fact]
    public Task MovingAnImportedConstantCannotBindItToTheReadersImport()
        => VerifyFilesAsync([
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
        ]);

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
            public static System.Type Currency(int cents) => Unit(AsCents(cents));
            private static long AsCents(int value) => value;
            public static System.Type Unit<T>(T amount) => typeof(T);
        }
        """);

    [Theory]
    [InlineData("int", "long", "object")]
    [InlineData("int?", "long?", "object?")]
    public Task FoldingPreservesTheBoxedTypeAndIntermediateRounding(string input, string widened, string boxed)
        => VerifyAsync(new() {
            Rewrite = edit => $$"""
            public static class Telemetry {
                public static {{boxed}} Identifier({{input}} serial) => Widen(serial);
                public static double Reading(int ticks) => Quantize(ticks);
                public static {{boxed}} Timestamp({{input}} seconds) => {{edit("Epoch(seconds)", $"({widened})seconds")}};

                private static {{widened}} Widen({{input}} serial) => serial;
                private static float Quantize(int ticks) => ticks;
            {{edit($"    private static {widened} {{|TNET0101:Epoch|}}({input} seconds) => ({widened})seconds;\n", "")}}}
            """,
        });

    [Fact]
    public Task TypeSubstitutionMustPreserveCapturedArgumentText()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;
            using System.Runtime.CompilerServices;

            public static class Labels {
                public static string Count() => Inferred<int>();
                public static string Amount() => {{edit("Named<decimal>()", "Describe(typeof(decimal), \"Amount\")")}};
                public static string Describe(Type type, [CallerArgumentExpression(nameof(type))] string label = "") => label + type.Name;

                private static string Inferred<T>() => Describe(typeof(T));
            {{edit("    private static string {|TNET0101:Named|}<T>() => Describe(typeof(T), \"Amount\");\n", "")}}}
            """,
        });

    [Fact]
    public Task ABranchCanOpenTheThirdLevelButCannotOpenAFourth()
        => VerifyCodeFixAsync("""
        public static class Charges {
            public static int Local(int amount, bool valid, bool taxable)
                => valid ? taxable ? LocalFee(amount) : amount : 0;
            public static int Total(int amount, bool valid, bool taxable, bool local)
                => valid ? taxable ? local ? Fee(amount) : amount : 0 : -1;

            private static int {|TNET0101:LocalFee|}(int amount) => amount > 0 ? amount : 0;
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

    [Fact]
    public Task FixAllAppliesOnlyTheSelectedRuleWhenTwoFoldsShareAReader()
        => VerifyAsync(new() {
            NumberOfIncrementalIterations = 2,
            NumberOfFixAllIterations = 2,
            TestCode = """
                public static class Invoice {
                    public static decimal Fees(decimal price) => Tax(price) + Commission(price);

                    private static decimal {|TNET0101:Tax|}(decimal price) => price * 0.05m;

                    internal static decimal {|TNET0102:Commission|}(decimal price) => price * 0.02m;
                }
                """,
            FixedCode = """
                public static class Invoice {
                    public static decimal Fees(decimal price) => price * 0.05m + price * 0.02m;
                }
                """,
        });
}
