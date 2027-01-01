using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.CSharp.Suppressors;
using Xunit;

namespace Taraz.Tests.CSharp.Suppressors;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SuppressorTests {
    private static readonly ImmutableArray<DiagnosticAnalyzer> s_design = [.. MetadataReferences.Analyzers.Where(static analyzer =>
        analyzer.SupportedDiagnostics.Any(static rule => rule.Id is "CA1000" or "CA1033" or "CA1034"))];

    [Fact]
    public Task SuppressesANestedCaseOfAUnionAndKeepsAnotherNestedType()
        => VerifySuppressionAsync<NestedUnionCaseSuppressor>(
            """
            public abstract record Shape {
                internal abstract double Area { get; }

                public sealed record {|#0:Circle|}(double Radius) : Shape {
                    internal override double Area => Radius * Radius;
                }

                public sealed class {|#1:Palette|};
            }
            """,
            s_design,
            new DiagnosticResult("CA1034", DiagnosticSeverity.Warning));

    [Fact]
    public Task OnlyABaseWhoseConstructorsArePrivateLimitsItsCasesToTheOnesItNests()
        => VerifySuppressionAsync<NestedUnionCaseSuppressor>(
            """
            public abstract record Closed {
                private Closed(string text) => Text = text;

                public string Text { get; }

                public sealed record {|#0:Missing|}<T>(T Key) : Closed("missing");
            }

            public abstract record Open {
                public sealed record {|#1:Missing|}<T>(T Key) : Open;
            }
            """,
            s_design,
            new DiagnosticResult("CA1034", DiagnosticSeverity.Warning));

    [Fact]
    public Task SuppressesTheStaticFactoryOfAValidationErrorAndKeepsAnotherStaticMember()
        => VerifySuppressionAsync<GeneratedStaticSuppressor>(
            """
            using Thinktecture;

            public sealed class Rejection<T> : IValidationError<Rejection<T>> {
                public static Rejection<T> {|#0:Create|}(string message) => new();

                public static Rejection<T> {|#1:Create|}(int code) => new();
            }
            """,
            s_design,
            Design("CA1000"));

    [Fact]
    public Task OnlyAnExplicitStaticAbstractContractExcusesAHiddenImplementation()
        => VerifySuppressionAsync<StaticContractSuppressor>(
            """
            public interface ICounter {
                static abstract int Initial();
                int Read();
            }

            public class Counter : ICounter {
                static int ICounter.{|#0:Initial|}() => 1;
                int ICounter.{|#1:Read|}() => 2;
            }
            """,
            s_design,
            Design("CA1033").WithArguments("Counter", "ICounter.Initial"),
            Design("CA1033").WithArguments("Counter", "ICounter.Read"));

    [Fact]
    public Task OnlyAMemberThatAnswersNullExcusesANullTestOfItsResult()
        => VerifySuppressionAsync<NullResultSuppressor>(
            """
            using SkiaSharp;

            internal sealed class Palette {
                internal static Palette Create() => new();
            }

            internal static class Surfaces {
                internal static SKSurface Open(SKImageInfo info, SKSurface fallback) => {|#0:SKSurface.Create(info)|} ?? fallback;

                internal static Palette Default(Palette fallback) => {|#1:Palette.Create()|} ?? fallback;
            }
            """,
            [.. MetadataReferences.Analyzers.Where(static analyzer => analyzer.SupportedDiagnostics.Any(static rule => rule.Id is "CA1508"))],
            new DiagnosticResult("CA1508", DiagnosticSeverity.Warning),
            globalConfig: """
                is_global = true
                dotnet_diagnostic.CA1508.severity = warning
                """);

    private static Task VerifySuppressionAsync<TSuppressor>(
        string source,
        ImmutableArray<DiagnosticAnalyzer> analyzers,
        DiagnosticResult suppressed,
        DiagnosticResult? reported = null,
        string? globalConfig = null)
        where TSuppressor : DiagnosticSuppressor, new()
        => new CSharpCodeFixTest<TSuppressor, CSharpCodeFix> {
            TestCode = source,
            Analyzers = analyzers,
            GlobalConfig = globalConfig,
            ExpectedDiagnostics = {
                suppressed.WithLocation(0).WithIsSuppressed(true),
                (reported ?? suppressed).WithLocation(1),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    private static DiagnosticResult Design(string id)
        => new(s_design.SelectMany(static analyzer => analyzer.SupportedDiagnostics).Single(rule => string.Equals(rule.Id, id, StringComparison.Ordinal)));
}
