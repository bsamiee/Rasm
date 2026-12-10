using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Testing;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Rasm.Analyzers.Tests.Verifiers;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CSharpCodeFixTest<TAnalyzer, TCodeFix> : CSharpCodeFixTest<TAnalyzer, TCodeFix, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new()
    where TCodeFix : CodeFixProvider, new() {
    private static readonly bool s_compilationEnd = new TAnalyzer().SupportedDiagnostics
        .Any(static rule => rule.CustomTags.Contains(WellKnownDiagnosticTags.CompilationEnd, StringComparer.Ordinal));

    public CSharpCodeFixTest() {
        ReferenceAssemblies = AdditionalMetadataReferences.Framework;
        DisabledDiagnostics.AddRange(["CS1701", "CS1702"]);
        TestState.DocumentationMode = DocumentationMode.Parse;
        CompilerDiagnostics = CompilerDiagnostics.Warnings;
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

    public string GlobalConfig {
        get;
        init {
            field = value;
            TestState.AnalyzerConfigFiles.Add(("/.globalconfig", value));
        }
    } = "";

    protected override CompilationOptions CreateCompilationOptions() =>
        ((CSharpCompilationOptions)base.CreateCompilationOptions())
            .WithOutputKind(OutputKind)
            .WithNullableContextOptions(NullableContextOptions.Enable);

    protected override ParseOptions CreateParseOptions() =>
        new CSharpParseOptions(LanguageVersion, DocumentationMode.Parse);

    protected override IEnumerable<Type> GetSourceGenerators() => Thinktecture ? AdditionalMetadataReferences.Generators : [];
}

public abstract class CSharpCodeFixVerifier<TAnalyzer, TCodeFix> : CodeFixVerifier<TAnalyzer, TCodeFix, CSharpCodeFixTest<TAnalyzer, TCodeFix>, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new()
    where TCodeFix : CodeFixProvider, new() {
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

    protected new Task VerifyCodeFixAsync(string source, string fixedSource) =>
        VerifyCodeFixAsync(source, [], fixedSource);

    protected new Task VerifyCodeFixAsync(string source, DiagnosticResult expected, string fixedSource) =>
        VerifyCodeFixAsync(source, [expected], fixedSource);

    protected new Task VerifyCodeFixAsync(string source, DiagnosticResult[] expected, string fixedSource) =>
        VerifyAsync(new() { TestCode = source, FixedCode = fixedSource }, expected);

    protected static Task VerifyAsync(CSharpCodeFixTest<TAnalyzer, TCodeFix> test, params DiagnosticResult[] expected) {
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
