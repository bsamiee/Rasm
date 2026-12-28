using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.CSharp.Suppressors;
using Xunit;

namespace Taraz.Tests.CSharp.Suppressors;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SuppressorTests : CSharpRuleTest<NestedUnionCaseSuppressor> {
    private static readonly ImmutableArray<DiagnosticAnalyzer> s_design = [.. MetadataReferences.Analyzers.Where(static analyzer =>
        analyzer.SupportedDiagnostics.Any(static rule => rule.Id is "CA1000" or "CA1033" or "CA1034"))];

    [Fact]
    public Task SuppressesANestedCaseOfAUnionAndKeepsAnotherNestedType()
        => new CSharpCodeFixTest<NestedUnionCaseSuppressor, CSharpCodeFix> {
            TestCode = """
            public abstract record Shape {
                internal abstract double Area { get; }

                public sealed record {|#0:Circle|}(double Radius) : Shape {
                    internal override double Area => Radius * Radius;
                }

                public sealed class {|#1:Palette|};
            }
            """,
            Analyzers = s_design,
            ExpectedDiagnostics = {
                new DiagnosticResult("CA1034", DiagnosticSeverity.Warning).WithLocation(0).WithIsSuppressed(true),
                new DiagnosticResult("CA1034", DiagnosticSeverity.Warning).WithLocation(1),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task OnlyABaseWhoseConstructorsArePrivateLimitsItsCasesToTheOnesItNests()
        => new CSharpCodeFixTest<NestedUnionCaseSuppressor, CSharpCodeFix> {
            TestCode = """
            public abstract record Closed {
                private Closed(string text) => Text = text;

                public string Text { get; }

                public sealed record {|#0:Missing|}<T>(T Key) : Closed("missing");
            }

            public abstract record Open {
                public sealed record {|#1:Missing|}<T>(T Key) : Open;
            }
            """,
            Analyzers = s_design,
            ExpectedDiagnostics = {
                new DiagnosticResult("CA1034", DiagnosticSeverity.Warning).WithLocation(0).WithIsSuppressed(true),
                new DiagnosticResult("CA1034", DiagnosticSeverity.Warning).WithLocation(1),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task SuppressesTheStaticFactoryOfAValidationErrorAndKeepsAnotherStaticMember()
        => new CSharpCodeFixTest<GeneratedStaticSuppressor, CSharpCodeFix> {
            TestCode = """
            using Thinktecture;

            public sealed class Rejection<T> : IValidationError<Rejection<T>> {
                public static Rejection<T> {|#0:Create|}(string message) => new();

                public static Rejection<T> {|#1:Create|}(int code) => new();
            }
            """,
            Analyzers = s_design,
            ExpectedDiagnostics = {
                Design("CA1000").WithLocation(0).WithIsSuppressed(true),
                Design("CA1000").WithLocation(1),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task OnlyAnExplicitStaticAbstractContractExcusesAHiddenImplementation()
        => new CSharpCodeFixTest<StaticContractSuppressor, CSharpCodeFix> {
            TestCode = """
            public interface ICounter {
                static abstract int Initial();
                int Read();
            }

            public class Counter : ICounter {
                static int ICounter.{|#0:Initial|}() => 1;
                int ICounter.{|#1:Read|}() => 2;
            }
            """,
            Analyzers = s_design,
            ExpectedDiagnostics = {
                Design("CA1033").WithLocation(0).WithArguments("Counter", "ICounter.Initial").WithIsSuppressed(true),
                Design("CA1033").WithLocation(1).WithArguments("Counter", "ICounter.Read"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task OnlyAMemberThatAnswersNullExcusesANullTestOfItsResult() {
        ImmutableArray<DiagnosticAnalyzer> conditions = [.. MetadataReferences.Analyzers.Where(static analyzer => analyzer.SupportedDiagnostics.Any(static rule => rule.Id is "CA1508"))];
        return new CSharpCodeFixTest<NullResultSuppressor, CSharpCodeFix> {
            TestCode = """
            using SkiaSharp;

            internal sealed class Palette {
                internal static Palette Create() => new();
            }

            internal static class Surfaces {
                internal static SKSurface Open(SKImageInfo info, SKSurface fallback) => {|#0:SKSurface.Create(info)|} ?? fallback;

                internal static Palette Default(Palette fallback) => {|#1:Palette.Create()|} ?? fallback;
            }
            """,
            Analyzers = conditions,
            GlobalConfig = """
                is_global = true
                dotnet_diagnostic.CA1508.severity = warning
                """,
            ExpectedDiagnostics = {
                new DiagnosticResult("CA1508", DiagnosticSeverity.Warning).WithLocation(0).WithIsSuppressed(true),
                new DiagnosticResult("CA1508", DiagnosticSeverity.Warning).WithLocation(1),
            },
        }.RunAsync(TestContext.Current.CancellationToken);
    }

    private static DiagnosticResult Design(string id)
        => new(s_design.SelectMany(static analyzer => analyzer.SupportedDiagnostics).Single(rule => string.Equals(rule.Id, id, StringComparison.Ordinal)));
}
