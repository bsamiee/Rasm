using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Testing;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CodeFixes;
using Taraz.Analyzers.Rhino.CodeFixes;
using Xunit;

namespace Taraz.Analyzers.Tests.Verifiers;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CSharpCodeFixTest<TRule> : CSharpCodeFixTest<EmptyDiagnosticAnalyzer, TarazCodeFix, DefaultVerifier>
    where TRule : AnalyzerReference, new() {
    private static readonly bool s_compilationEnd = new TRule().GetAnalyzersForAllLanguages().SelectMany(static analyzer => analyzer.SupportedDiagnostics)
        .Any(static rule => rule.CustomTags.Contains(WellKnownDiagnosticTags.CompilationEnd, StringComparer.Ordinal));

    public CSharpCodeFixTest() {
        AdditionalMetadataReferences.Configure(this);
        CodeActionValidationMode = CodeActionValidationMode.Full;
        CodeFixTestBehaviors = s_compilationEnd ? CodeFixTestBehaviors.SkipLocalDiagnosticCheck : CodeFixTestBehaviors.None;
        SolutionTransforms.Add((solution, _) => AdditionalMetadataReferences.AddPackages(solution, PackageReferences));
    }

    public LanguageVersion LanguageVersion { get; init; } = LanguageVersion.Preview;

    public OutputKind OutputKind {
        get => TestState.OutputKind ?? OutputKind.DynamicallyLinkedLibrary;
        init => TestState.OutputKind = value;
    }

    public bool Thinktecture {
        get;
        init {
            field = value;
            TestBehaviors = value
                ? TestBehaviors | TestBehaviors.SkipGeneratedSourcesCheck
                : TestBehaviors & ~TestBehaviors.SkipGeneratedSourcesCheck;
        }
    }

    public ImmutableArray<MetadataReference> PackageReferences { get; init; } = AdditionalMetadataReferences.Packages;

    protected override CompilationOptions CreateCompilationOptions()
        => ((CSharpCompilationOptions)base.CreateCompilationOptions())
            .WithOutputKind(OutputKind)
            .WithNullableContextOptions(NullableContextOptions.Enable);

    protected override ParseOptions CreateParseOptions()
        => new CSharpParseOptions(LanguageVersion, DocumentationMode.Parse);

    protected override IEnumerable<DiagnosticAnalyzer> GetDiagnosticAnalyzers() => [.. new TRule().GetAnalyzersForAllLanguages()];

    protected override IEnumerable<CodeFixProvider> GetCodeFixProviders() => [new TarazCodeFix(), new RhinoCodeFix()];

    protected override IEnumerable<Type> GetSourceGenerators() => Thinktecture ? AdditionalMetadataReferences.Generators : [];
}

public abstract class CSharpCodeFixVerifier<TRule>
    where TRule : AnalyzerReference, new() {
    protected static DiagnosticResult Diagnostic()
        => new DiagnosticResult(new TRule().GetAnalyzersForAllLanguages().Single().SupportedDiagnostics.Single()).WithOptions(DiagnosticOptions.IgnoreAdditionalLocations);

    protected static DiagnosticResult Diagnostic(string id)
        => new DiagnosticResult(new TRule().GetAnalyzersForAllLanguages().Single().SupportedDiagnostics.Single(rule => string.Equals(rule.Id, id, StringComparison.Ordinal))).WithOptions(DiagnosticOptions.IgnoreAdditionalLocations);

    protected static Task VerifyAnalyzerAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new() { TestCode = source }, expected);

    protected static Task VerifyThinktectureAnalyzerAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new() { TestCode = source, Thinktecture = true }, expected);

    protected static Task VerifyCodeFixAsync(string source, string fixedSource)
        => VerifyCodeFixAsync(source, [], fixedSource);

    protected static Task VerifyCodeFixAsync(string source, DiagnosticResult[] expected, string fixedSource)
        => VerifyAsync(new() { TestCode = source, FixedCode = fixedSource }, expected);

    protected static Task VerifyAsync(CSharpCodeFixTest<TRule> test, params DiagnosticResult[] expected) {
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
