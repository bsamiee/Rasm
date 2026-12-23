using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Testing;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public abstract class CSharpRuleTest<TAnalyzer> : CodeFixVerifier<TAnalyzer, CSharpCodeFix, CSharpCodeFixTest<TAnalyzer, CSharpCodeFix>, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new() {
    protected static Task VerifyUnfixedAsync(string source, params DiagnosticResult[] expected) {
        CSharpCodeFixTest<TAnalyzer, CSharpCodeFix> test = new() {
            TestCode = source,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        };
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }

    protected static Task VerifyGeneratedAsync(ImmutableArray<Type> generators, string source, string? fixedSource = null, int? fixAllIterations = null) {
        CSharpCodeFixTest<TAnalyzer, CSharpCodeFix> test = new() { Generators = generators, TestCode = source, NumberOfFixAllIterations = fixAllIterations };
        if (fixedSource is not null) test.FixedCode = fixedSource;
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}

public sealed class CSharpCodeFixTest<TAnalyzer, TCodeFix> : CSharpCodeFixTest<TAnalyzer, TCodeFix, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new()
    where TCodeFix : CodeFixProvider, new() {
    private static readonly ImmutableArray<DiagnosticDescriptor> s_rules = new TAnalyzer().SupportedDiagnostics;

    public CSharpCodeFixTest() {
        ReferenceAssemblies = new(MetadataReferences.TargetFramework);
        CompilerDiagnostics = CompilerDiagnostics.Warnings;
        DisabledDiagnostics.AddRange(["CS1701", "CS1702"]);
        TestState.DocumentationMode = DocumentationMode.Parse;
        CodeActionValidationMode = CodeActionValidationMode.Full;
        CodeFixTestBehaviors = s_rules.Any(static rule => rule.CustomTags.Contains(WellKnownDiagnosticTags.CompilationEnd, StringComparer.Ordinal))
            ? CodeFixTestBehaviors.SkipLocalDiagnosticCheck
            : CodeFixTestBehaviors.None;
        DiagnosticVerifier = static (actual, _, verifier) => verifier.True(!s_rules.Contains(actual.Descriptor) || actual.Severity is DiagnosticSeverity.Error,
            $"{actual.Id} was reported as {actual.Severity} instead of an error");
    }

    public OutputKind OutputKind {
        get => TestState.OutputKind ?? OutputKind.DynamicallyLinkedLibrary;
        init => TestState.OutputKind = value;
    }

    public ImmutableArray<MetadataReference> References { get; init; } = MetadataReferences.Default;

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

    public string? GlobalConfig { get; init; }

    protected override CompilationOptions CreateCompilationOptions() => new CSharpCompilationOptions(OutputKind, allowUnsafe: true, nullableContextOptions: NullableContextOptions.Enable);

    protected override ParseOptions CreateParseOptions() => new CSharpParseOptions(LanguageVersion.Preview);

    protected override IEnumerable<DiagnosticAnalyzer> GetDiagnosticAnalyzers() => [.. base.GetDiagnosticAnalyzers(), .. Analyzers];

    protected override IEnumerable<Type> GetSourceGenerators() => Generators;

    protected override Task RunImplAsync(CancellationToken cancellationToken) {
        if (GlobalConfig is { } config) TestState.AnalyzerConfigFiles.Add(("/.globalconfig", config));

        SolutionState[] states = [TestState, FixedState, BatchFixedState];
        foreach (ProjectState project in states.SelectMany(static state => state.AdditionalProjects.Values).Prepend(TestState).Distinct())
            project.AdditionalReferences.AddRange(References.Except(project.AdditionalReferences));

        foreach (SolutionState state in states)
            foreach (ref DiagnosticResult result in CollectionsMarshal.AsSpan(state.ExpectedDiagnostics))
                result = result.Spans.Length > 1 ? result : result.WithOptions(result.Options | DiagnosticOptions.IgnoreAdditionalLocations);

        return base.RunImplAsync(cancellationToken);
    }
}
