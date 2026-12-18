extern alias rhino;

using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Testing;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Taraz.Analyzers.Tests.Verifiers;

public class CSharpAnalyzerTest<TRule> : CSharpCodeFixTest<EmptyDiagnosticAnalyzer, EmptyCodeFixProvider, DefaultVerifier>
    where TRule : AnalyzerReference, new() {
    public CSharpAnalyzerTest() {
        ReferenceAssemblies = AdditionalMetadataReferences.Framework;
        CompilerDiagnostics = CompilerDiagnostics.Warnings;
        DisabledDiagnostics.AddRange(["CS1701", "CS1702"]);
        TestState.DocumentationMode = DocumentationMode.Parse;
        SolutionTransforms.Add((solution, _) => solution.ProjectIds.Aggregate(solution, (current, id) => current.AddMetadataReferences(id, PackageReferences)));
    }

    public LanguageVersion LanguageVersion { get; init; } = LanguageVersion.Preview;

    public OutputKind OutputKind {
        get => TestState.OutputKind ?? OutputKind.DynamicallyLinkedLibrary;
        init => TestState.OutputKind = value;
    }

    public ImmutableArray<MetadataReference> PackageReferences { get; init; } = AdditionalMetadataReferences.Packages;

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

    protected override IEnumerable<DiagnosticAnalyzer> GetDiagnosticAnalyzers() => [.. new TRule().GetAnalyzersForAllLanguages()];

    protected override IEnumerable<Type> GetSourceGenerators() => Generators;
}

public abstract class RuleVerifier<TRule, TTest>
    where TRule : AnalyzerReference, new()
    where TTest : CSharpAnalyzerTest<TRule>, new() {
    private static readonly ImmutableArray<DiagnosticDescriptor> s_rules =
        [.. new TRule().GetAnalyzersForAllLanguages().SelectMany(static analyzer => analyzer.SupportedDiagnostics)];

    protected static DiagnosticResult Diagnostic() => Expected(s_rules.Single());

    protected static DiagnosticResult Diagnostic(string id) => Expected(s_rules.Single(rule => string.Equals(rule.Id, id, StringComparison.Ordinal)));

    protected static Task VerifyAnalyzerAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new TTest { TestCode = source }, expected);

    protected static Task VerifyThinktectureAnalyzerAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new TTest { TestCode = source, Generators = AdditionalMetadataReferences.Generators }, expected);

    protected static Task VerifyAsync(TTest test, params DiagnosticResult[] expected) {
        test.DiagnosticVerifier ??= typeof(TRule).IsAssignableTo(typeof(RuleSource)) || typeof(TRule).IsAssignableTo(typeof(rhino::Taraz.Analyzers.RuleSource))
            ? static (actual, _, verifier) => verifier.True(!s_rules.Contains(actual.Descriptor) || actual.Severity is DiagnosticSeverity.Error,
                $"{actual.Id} was reported as {actual.Severity} instead of an error")
            : null;
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }

    private static DiagnosticResult Expected(DiagnosticDescriptor rule) => new DiagnosticResult(rule).WithOptions(DiagnosticOptions.IgnoreAdditionalLocations);
}

public abstract class CSharpAnalyzerVerifier<TRule> : RuleVerifier<TRule, CSharpAnalyzerTest<TRule>>
    where TRule : AnalyzerReference, new();
