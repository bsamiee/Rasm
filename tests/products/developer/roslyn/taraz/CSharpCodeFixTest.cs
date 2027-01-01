using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Testing;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public abstract class RuleTest<TAnalyzer, TCodeFix> : CodeFixVerifier<TAnalyzer, TCodeFix, CSharpCodeFixTest<TAnalyzer, TCodeFix>, DefaultVerifier>
    where TAnalyzer : DiagnosticAnalyzer, new()
    where TCodeFix : CodeFixProvider, new() {
    private protected static Task VerifyAsync(CSharpCodeFixTest<TAnalyzer, TCodeFix> test, params DiagnosticResult[] expected) {
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }

    private protected static Task VerifyUnfixedAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new() { TestCode = source, FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll } }, expected);

    private protected static Task VerifyFilesAsync((string Path, string Source)[] files, params DiagnosticResult[] expected) {
        CSharpCodeFixTest<TAnalyzer, TCodeFix> test = new();
        System.Array.ForEach(files, test.TestState.Sources.Add);
        return VerifyAsync(test, expected);
    }

    private protected static Task VerifySourceAsync(string source, params DiagnosticResult[] expected)
        => VerifyAsync(new() { TestCode = source }, expected);
}

public abstract class RhinoRuleTest<TAnalyzer> : RuleTest<TAnalyzer, RhinoCodeFix> where TAnalyzer : DiagnosticAnalyzer, new();

public abstract class CSharpRuleTest<TAnalyzer> : RuleTest<TAnalyzer, CSharpCodeFix> where TAnalyzer : DiagnosticAnalyzer, new() {
    private protected static DiagnosticResult[] ErrorsAt(string id, params (int Primary, int Related)[] locations)
        => System.Array.ConvertAll(locations, pair => new DiagnosticResult(id, DiagnosticSeverity.Error).WithLocation(pair.Primary).WithLocation(pair.Related));

    private protected static Task VerifyEditsAsync((string Path, string Before, string? After)[] files, int? fixAllIterations = null, string? globalConfig = null) {
        CSharpCodeFixTest<TAnalyzer, CSharpCodeFix> test = new() { NumberOfFixAllIterations = fixAllIterations, GlobalConfig = globalConfig };
        foreach ((string path, string before, string? after) in files) {
            test.TestState.Sources.Add((path, before));
            test.FixedState.Sources.Add((path, after ?? before));
        }

        return VerifyAsync(test);
    }

    private protected static Task VerifyGeneratedAsync(ImmutableArray<Type> generators, string source)
        => VerifyAsync(new() { Generators = generators, TestCode = source });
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

    internal Func<Func<string, string, string>, string> Rewrite {
        init {
            TestCode = value(static (before, _) => before);
            FixedCode = value(static (_, after) => after);
        }
    }

    internal string MemberRoles {
        init => TestState.AdditionalFiles.Add(($"/{nameof(MemberRoles)}.Fixture.txt", value));
    }

    internal string Dependency {
        init {
            ProjectState project = TestState.AdditionalProjects[nameof(Dependency)];
            project.DocumentationMode = DocumentationMode.Parse;
            project.Sources.Add(value);
            TestState.AdditionalProjectReferences.Add(nameof(Dependency));
        }
    }

    internal ImmutableArray<MetadataReference> References { get; init; } = MetadataReferences.Default;
    internal ImmutableArray<DiagnosticAnalyzer> Analyzers { get; init; } = [];

    internal ImmutableArray<Type> Generators {
        get;
        init {
            field = value;
            TestBehaviors = value.IsEmpty
                ? TestBehaviors & ~TestBehaviors.SkipGeneratedSourcesCheck
                : TestBehaviors | TestBehaviors.SkipGeneratedSourcesCheck;
        }
    } = [];

    internal string? GlobalConfig { get; init; }

    protected override CompilationOptions CreateCompilationOptions()
        => new CSharpCompilationOptions(TestState.OutputKind ?? OutputKind.DynamicallyLinkedLibrary, allowUnsafe: true, nullableContextOptions: NullableContextOptions.Enable);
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
