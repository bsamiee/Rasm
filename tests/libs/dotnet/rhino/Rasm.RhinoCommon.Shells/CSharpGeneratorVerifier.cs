using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.RhinoCommon.Shells.Tests;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GeneratorRun(
    GeneratorDriver Driver,
    GeneratorDriverRunResult Result,
    Compilation Output,
    ImmutableArray<Diagnostic> Diagnostics) {
    public ImmutableArray<GeneratedSourceResult> Sources => Result.Results.Single().GeneratedSources;

    public Option<string> SourceText(string hintName)
        => Optional(Sources.FirstOrDefault(source => string.Equals(source.HintName, hintName, StringComparison.Ordinal)).SourceText?.ToString());

    public ImmutableArray<IncrementalStepRunReason> OutputReasons
        => [.. Result.Results.Single().TrackedOutputSteps.Values.SelectMany(static steps => steps).SelectMany(static step => step.Outputs).Select(static output => output.Reason)];
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StaticAnalyzerConfigOptions(FrozenDictionary<string, string> values) : AnalyzerConfigOptions {
    public override bool TryGetValue(string key, [NotNullWhen(true)] out string? value) => values.TryGetValue(key, out value);
}

file sealed class StaticAnalyzerConfigOptionsProvider(FrozenDictionary<string, string> global) : AnalyzerConfigOptionsProvider {
    private static readonly StaticAnalyzerConfigOptions s_empty = new(FrozenDictionary<string, string>.Empty);

    public override AnalyzerConfigOptions GlobalOptions { get; } = new StaticAnalyzerConfigOptions(global);

    public override AnalyzerConfigOptions GetOptions(SyntaxTree tree) => s_empty;

    public override AnalyzerConfigOptions GetOptions(AdditionalText textFile) => s_empty;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CSharpGeneratorVerifier {
    public static GeneratorRun Run(
        IIncrementalGenerator generator,
        Seq<(string Path, string Source)> sources,
        Map<string, string> globalOptions,
        ImmutableArray<MetadataReference> extraReferences = default,
        string assemblyName = "GeneratorTest",
        CancellationToken cancellationToken = default) {
        CSharpParseOptions parseOptions = new(LanguageVersion.Preview, DocumentationMode.Parse);
        ImmutableArray<SyntaxTree> trees = [.. sources.Map(entry => CSharpSyntaxTree.ParseText(entry.Source, parseOptions, entry.Path, cancellationToken: cancellationToken))];
        string runtime = RuntimeEnvironment.GetRuntimeDirectory();
        string trusted = AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES") is string paths
            ? paths
            : throw new InvalidOperationException("The runtime supplied no trusted platform assemblies.");
        CSharpCompilation compilation = CSharpCompilation.Create(
            assemblyName,
            trees,
            [
                .. trusted.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
                    .Where(path => path.StartsWith(runtime, StringComparison.Ordinal))
                    .Select(static path => MetadataReference.CreateFromFile(path)),
                .. extraReferences.IsDefault ? [] : extraReferences,
            ],
            new CSharpCompilationOptions(OutputKind.DynamicallyLinkedLibrary, allowUnsafe: true, nullableContextOptions: NullableContextOptions.Enable));
        StaticAnalyzerConfigOptionsProvider optionsProvider = new(
            globalOptions.Pairs.ToFrozenDictionary(static pair => pair.Key, static pair => pair.Value, StringComparer.OrdinalIgnoreCase));
        GeneratorDriver driver = CSharpGeneratorDriver.Create(
            generators: [generator.AsSourceGenerator()],
            parseOptions: parseOptions,
            optionsProvider: optionsProvider,
            driverOptions: new GeneratorDriverOptions(IncrementalGeneratorOutputKind.None, trackIncrementalGeneratorSteps: true));
        return Execute(driver, compilation, cancellationToken);
    }

    public static GeneratorRun Rerun(GeneratorDriver driver, Compilation compilation, CancellationToken cancellationToken = default)
        => Execute(driver, compilation, cancellationToken);

    private static GeneratorRun Execute(GeneratorDriver driver, Compilation compilation, CancellationToken cancellationToken) {
        GeneratorDriver ran = driver.RunGeneratorsAndUpdateCompilation(compilation, out Compilation output, out ImmutableArray<Diagnostic> generatorDiagnostics, cancellationToken);
        ImmutableArray<Diagnostic> compilationDiagnostics = [.. output.GetDiagnostics(cancellationToken)
            .Where(static diagnostic => diagnostic.Severity >= DiagnosticSeverity.Warning && diagnostic.Id is not ("CS1701" or "CS1702" or "CS8019"))];
        return new(ran, ran.GetRunResult(), output, [.. generatorDiagnostics, .. compilationDiagnostics]);
    }
}
