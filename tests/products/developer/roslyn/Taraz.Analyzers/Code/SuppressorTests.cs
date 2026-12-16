using Microsoft.CodeAnalysis.Diagnostics;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

public sealed class SuppressorTests : CSharpAnalyzerVerifier<DesignSuppressions> {
    [Fact]
    public Task SuppressesANestedCaseOfAUnionAndKeepsAnotherNestedType()
        => VerifyAnalyzerAsync(
            """
            public abstract record Shape {
                internal abstract double Area { get; }

                public sealed record {|#0:Circle|}(double Radius) : Shape {
                    internal override double Area => Radius * Radius;
                }

                public sealed class {|#1:Palette|};
            }
            """,
            Diagnostic("CA1034").WithLocation(0).WithArguments("Circle").WithIsSuppressed(true),
            Diagnostic("CA1034").WithLocation(1).WithArguments("Palette"));

    [Fact]
    public Task SuppressesTheStaticFactoryOfAValidationErrorAndKeepsAnotherStaticMember()
        => VerifyAnalyzerAsync(
            """
            using Thinktecture;

            public sealed class Rejection<T> : IValidationError<Rejection<T>> {
                public static Rejection<T> {|#0:Create|}(string message) => new();

                public static Rejection<T> {|#1:Create|}(int code) => new();
            }
            """,
            Diagnostic("CA1000").WithLocation(0).WithIsSuppressed(true),
            Diagnostic("CA1000").WithLocation(1));

    [Fact]
    public Task OnlyAnExplicitStaticAbstractContractExcusesAHiddenImplementation()
        => VerifyAnalyzerAsync(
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
            Diagnostic("CA1033").WithLocation(0).WithIsSuppressed(true),
            Diagnostic("CA1033").WithLocation(1));
}

public sealed class DesignSuppressions : AnalyzerReference {
    public override string FullPath => nameof(DesignSuppressions);

    public override object Id => nameof(DesignSuppressions);

    public override ImmutableArray<DiagnosticAnalyzer> GetAnalyzers(string language) => GetAnalyzersForAllLanguages();

    public override ImmutableArray<DiagnosticAnalyzer> GetAnalyzersForAllLanguages() => [
        .. AdditionalMetadataReferences.Analyzers.Where(static analyzer =>
            analyzer.SupportedDiagnostics.Any(static rule => rule.Id is "CA1000" or "CA1033" or "CA1034")),
        new NestedUnionCaseSuppressor(),
    ];
}
