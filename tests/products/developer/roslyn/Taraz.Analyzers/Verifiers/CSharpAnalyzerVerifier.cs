using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Taraz.Analyzers.Tests.Verifiers;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CSharpAnalyzerTest<TRule> : AnalyzerTest<DefaultVerifier>
    where TRule : AnalyzerReference, new() {
    public CSharpAnalyzerTest() {
        AdditionalMetadataReferences.Configure(this);
        SolutionTransforms.Add((solution, _) => AdditionalMetadataReferences.AddPackages(solution, PackageReferences));
    }

    public LanguageVersion LanguageVersion { get; init; } = LanguageVersion.Preview;

    public OutputKind OutputKind {
        get => TestState.OutputKind ?? OutputKind.DynamicallyLinkedLibrary;
        init => TestState.OutputKind = value;
    }

    public ImmutableArray<Type> Generators {
        get;
        init {
            field = value;
            TestBehaviors = value.IsEmpty
                ? TestBehaviors & ~TestBehaviors.SkipGeneratedSourcesCheck
                : TestBehaviors | TestBehaviors.SkipGeneratedSourcesCheck;
        }
    } = [];

    public ImmutableArray<MetadataReference> PackageReferences { get; init; } = AdditionalMetadataReferences.Packages;

    public string GlobalConfig {
        get;
        init {
            field = value;
            TestState.AnalyzerConfigFiles.Add(("/.globalconfig", value));
        }
    } = "";

    protected override string DefaultFileExt => "cs";

    public override string Language => LanguageNames.CSharp;

    protected override CompilationOptions CreateCompilationOptions()
        => new CSharpCompilationOptions(OutputKind, allowUnsafe: true, nullableContextOptions: NullableContextOptions.Enable);

    protected override ParseOptions CreateParseOptions()
        => new CSharpParseOptions(LanguageVersion, DocumentationMode.Parse);

    protected override IEnumerable<DiagnosticAnalyzer> GetDiagnosticAnalyzers() => [.. new TRule().GetAnalyzersForAllLanguages()];

    protected override IEnumerable<Type> GetSourceGenerators() => Generators;
}

public abstract class CSharpAnalyzerVerifier<TRule> where TRule : AnalyzerReference, new() {
    protected static DiagnosticResult Diagnostic()
        => new DiagnosticResult(new TRule().GetAnalyzersForAllLanguages().Single().SupportedDiagnostics.Single()).WithOptions(DiagnosticOptions.IgnoreAdditionalLocations);

    protected static DiagnosticResult Diagnostic(string id)
        => new DiagnosticResult(new TRule().GetAnalyzersForAllLanguages().Single().SupportedDiagnostics.Single(rule => string.Equals(rule.Id, id, StringComparison.Ordinal))).WithOptions(DiagnosticOptions.IgnoreAdditionalLocations);

    protected static Task VerifyAnalyzerAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new() { TestCode = source }, expected);

    protected static Task VerifyThinktectureAnalyzerAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new() { TestCode = source, Generators = AdditionalMetadataReferences.Generators }, expected);

    protected static Task VerifyAsync(CSharpAnalyzerTest<TRule> test, params DiagnosticResult[] expected) {
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
