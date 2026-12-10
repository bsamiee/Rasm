using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Rasm.Analyzers.Tests.Verifiers;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CSharpAnalyzerTest<TAnalyzer> : AnalyzerTest<DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new() {
    public CSharpAnalyzerTest() {
        ReferenceAssemblies = AdditionalMetadataReferences.Framework;
        DisabledDiagnostics.AddRange(["CS1701", "CS1702"]);
        TestState.DocumentationMode = DocumentationMode.Parse;
        CompilerDiagnostics = CompilerDiagnostics.Warnings;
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

    public string GlobalConfig {
        get;
        init {
            field = value;
            TestState.AnalyzerConfigFiles.Add(("/.globalconfig", value));
        }
    } = "";

    protected override string DefaultFileExt => "cs";

    public override string Language => LanguageNames.CSharp;

    protected override CompilationOptions CreateCompilationOptions() =>
        new CSharpCompilationOptions(OutputKind, allowUnsafe: true, nullableContextOptions: NullableContextOptions.Enable);

    protected override ParseOptions CreateParseOptions() =>
        new CSharpParseOptions(LanguageVersion, DocumentationMode.Parse);

    protected override IEnumerable<DiagnosticAnalyzer> GetDiagnosticAnalyzers() => [new TAnalyzer()];

    protected override IEnumerable<Type> GetSourceGenerators() => Thinktecture ? AdditionalMetadataReferences.Generators : [];
}

public abstract class CSharpAnalyzerVerifier<TAnalyzer> : AnalyzerVerifier<TAnalyzer, CSharpAnalyzerTest<TAnalyzer>, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new() {
    private static readonly ImmutableArray<DiagnosticDescriptor> s_supported = new TAnalyzer().SupportedDiagnostics;

    protected new DiagnosticResult Diagnostic() =>
        s_supported switch {
            [var single] => new(single),
            [var first, ..] when s_supported.All(descriptor => string.Equals(descriptor.Id, first.Id, StringComparison.Ordinal)) => new(first.Id, first.DefaultSeverity),
            _ => throw new InvalidOperationException($"{typeof(TAnalyzer).Name} declares {s_supported.Length} diagnostics; pass an explicit diagnostic id."),
        };

    protected new DiagnosticResult Diagnostic(string diagnosticId) =>
        s_supported.Where(descriptor => string.Equals(descriptor.Id, diagnosticId, StringComparison.Ordinal)).ToImmutableArray() switch {
            [var single] => new(single),
            [var first, ..] => new(first.Id, first.DefaultSeverity),
            _ => throw new InvalidOperationException($"{typeof(TAnalyzer).Name} does not declare diagnostic `{diagnosticId}`."),
        };

    protected new Task VerifyAnalyzerAsync(string source, params DiagnosticResult[] expected) =>
        VerifyAsync(new() { TestCode = source }, expected);

    protected Task VerifyThinktectureAnalyzerAsync(string source, params DiagnosticResult[] expected) =>
        VerifyAsync(new() { TestCode = source, Thinktecture = true }, expected);

    protected static Task VerifyAsync(CSharpAnalyzerTest<TAnalyzer> test, params DiagnosticResult[] expected) {
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
