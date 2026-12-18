using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Testing;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;

namespace Taraz.Analyzers.Tests;

public sealed class CSharpCodeFixTest<TAnalyzer, TCodeFix> : CSharpCodeFixTest<TAnalyzer, TCodeFix, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new()
    where TCodeFix : CodeFixProvider, new() {
    private static readonly ImmutableArray<DiagnosticDescriptor> s_rules = new TAnalyzer().SupportedDiagnostics;

    public CSharpCodeFixTest() {
        ReferenceAssemblies = MetadataReferences.Framework;
        CompilerDiagnostics = CompilerDiagnostics.Warnings;
        DisabledDiagnostics.AddRange(["CS1701", "CS1702"]);
        TestState.DocumentationMode = DocumentationMode.Parse;
        SolutionTransforms.Add((solution, _) => solution.ProjectIds.Aggregate(solution, (current, id) => current.AddMetadataReferences(id, PackageReferences)));
        CodeActionValidationMode = CodeActionValidationMode.Full;
        CodeFixTestBehaviors = s_rules.Any(static rule => rule.CustomTags.Contains(WellKnownDiagnosticTags.CompilationEnd, StringComparer.Ordinal))
            ? CodeFixTestBehaviors.SkipLocalDiagnosticCheck
            : CodeFixTestBehaviors.None;
        DiagnosticVerifier = static (actual, _, verifier) => verifier.True(!s_rules.Contains(actual.Descriptor) || actual.Severity is DiagnosticSeverity.Error,
            $"{actual.Id} was reported as {actual.Severity} instead of an error");
    }

    public LanguageVersion LanguageVersion { get; init; } = LanguageVersion.Preview;

    public OutputKind OutputKind {
        get => TestState.OutputKind ?? OutputKind.DynamicallyLinkedLibrary;
        init => TestState.OutputKind = value;
    }

    public ImmutableArray<MetadataReference> PackageReferences { get; init; } = MetadataReferences.Packages;

    public ImmutableArray<DiagnosticAnalyzer> Analyzers { get; init; } = [];

    public ImmutableArray<Type> Generators {
        get;
        init {
            field = value;
            TestBehaviors = value.IsEmpty
                ? TestBehaviors & ~TestBehaviors.SkipGeneratedSourcesCheck
                : TestBehaviors | TestBehaviors.SkipGeneratedSourcesCheck;
        }
    } = [];

    public string GlobalConfig {
        get;
        init {
            field = value;
            TestState.AnalyzerConfigFiles.Add(("/.globalconfig", value));
        }
    } = "";

    protected override CompilationOptions CreateCompilationOptions()
        => new CSharpCompilationOptions(OutputKind, allowUnsafe: true, nullableContextOptions: NullableContextOptions.Enable);

    protected override ParseOptions CreateParseOptions()
        => new CSharpParseOptions(LanguageVersion, DocumentationMode.Parse);

    protected override IEnumerable<DiagnosticAnalyzer> GetDiagnosticAnalyzers() => [.. base.GetDiagnosticAnalyzers(), .. Analyzers];

    protected override IEnumerable<Type> GetSourceGenerators() => Generators;

    protected override Task RunImplAsync(CancellationToken cancellationToken) {
        foreach (List<DiagnosticResult> expected in (List<DiagnosticResult>[])[TestState.ExpectedDiagnostics, FixedState.ExpectedDiagnostics, BatchFixedState.ExpectedDiagnostics]) {
            DiagnosticResult[] located = [.. expected.Select(static result => result.WithOptions(result.Options | DiagnosticOptions.IgnoreAdditionalLocations))];
            expected.Clear();
            expected.AddRange(located);
        }

        return base.RunImplAsync(cancellationToken);
    }
}
