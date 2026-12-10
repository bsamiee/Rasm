using Microsoft.CodeAnalysis;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlugInShellsGeneratorTests {

    // --- [FIXTURES]

    private const string SharedContracts = """
        #nullable enable
        using System;

        namespace PlugInHost {
            public interface IDefined<T> {
                static abstract T Definition { get; }
            }

            public sealed record Spec(string Title);

            public abstract class PlugInBase {
                public string Name => "Host";
                protected bool Register(int id) => id > 0;
                public virtual bool Flag => false;
                public virtual string? Label(string key) => $"base:{key}";
                protected virtual int? OptionalNumber() => 7;
                public virtual bool Compute(int input, ref string text, out int count) {
                    count = input;
                    return true;
                }
                public virtual string Transform(int input) => input.ToString();
            }

            public abstract class ExposedHost {
                public string HostName => "Exposed";
            }

            public static class PlugInShell {
                public static (
                    (Func<string, string?> Label, Func<int, (bool Ok, string Text, int Count)> Compute) Inner,
                    Func<int?> OptionalNumber,
                    Func<string, string> Transform,
                    bool Flag)
                Bind<TDefinition>(PlugInBase host, Func<string> name, Func<int, bool> register)
                    where TDefinition : IDefined<Spec> =>
                    ((key => key, input => (register(input), name(), input)), () => 42, inherited => inherited, true);
            }

            public static class ExposedShell {
                public static Action Bind<TDefinition>(ExposedHost host)
                    where TDefinition : IDefined<Spec> =>
                    () => _ = host.HostName;
            }
        }
        """;

    private const string BodyDefinitions = """
        #nullable enable
        using PlugInHost;

        namespace Sample {
            public sealed partial class AlphaPlugIn : IDefined<Spec> {
                public static Spec Definition => new("Alpha");
            }

            public sealed partial class AlphaPlugIn {
                public int Extra => 1;
            }

            public sealed class GenericIgnored<T> : IDefined<Spec> {
                public static Spec Definition => new("Generic");
            }

            public sealed class Unrelated {
                public int Value => 0;
            }

            public static class Outer {
                public sealed class NestedIgnored : IDefined<Spec> {
                    public static Spec Definition => new("Nested");
                }
            }
        }
        """;

    private static readonly Map<string, string> s_shellOptions = Map(
        ("build_property.PlugInBody", "lib/Sample.dll"),
        ("build_property.PlugInShellTypes", "T:PlugInHost.PlugInShell|T:PlugInHost.ExposedShell=CustomExposed"));

    // --- [NO_OP]

    [Fact]
    public async Task EmitsNothingWhenPlugInBodyPropertyIsMissingOrEmpty() {
        GeneratorRun missing = await CSharpGeneratorVerifier<PlugInShells>.RunAsync(
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            Map(("build_property.PlugInShellTypes", "T:PlugInHost.PlugInShell")),
            cancellationToken: TestContext.Current.CancellationToken);
        GeneratorRun empty = await CSharpGeneratorVerifier<PlugInShells>.RunAsync(
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            Map(("build_property.PlugInBody", ""), ("build_property.PlugInShellTypes", "T:PlugInHost.PlugInShell")),
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(missing.Sources);
        Assert.Empty(missing.Diagnostics);
        Assert.Empty(empty.Sources);
        Assert.Empty(empty.Diagnostics);
    }

    // --- [PIPELINE]

    [Fact]
    public async Task GeneratesEntryAndCompilableShellWithExposedNestedTupleNullableFallbackRefOutAndInheritedOverrides() {
        GeneratorRun body = await CSharpGeneratorVerifier<PlugInShells>.RunAsync(
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            s_shellOptions,
            assemblyName: "Sample.Body",
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(body.Diagnostics);
        Assert.Equal(["AlphaPlugIn.g.cs"], [.. body.Sources.Select(static source => source.HintName)]);

        string entrySource = body.SourceText("AlphaPlugIn.g.cs").IfNone("");
        Assert.Contains("public static partial class PlugInEntry", entrySource, StringComparison.Ordinal);
        Assert.Contains("=> PlugInShell.Bind<AlphaPlugIn>(host, name, register);", entrySource, StringComparison.Ordinal);
        Assert.Contains("=> ExposedShell.Bind<AlphaPlugIn>(host);", entrySource, StringComparison.Ordinal);
        Assert.DoesNotContain("GenericIgnored", entrySource, StringComparison.Ordinal);
        Assert.DoesNotContain("NestedIgnored", entrySource, StringComparison.Ordinal);
        Assert.DoesNotContain("Unrelated", entrySource, StringComparison.Ordinal);

        INamedTypeSymbol? generatedEntry = body.Output.GetTypeByMetadataName("PlugInEntry");
        Assert.NotNull(generatedEntry);
        Assert.Equal(["AlphaPlugIn", "CustomExposed"], [.. generatedEntry.GetMembers().OfType<IMethodSymbol>().Where(static method => method.MethodKind is MethodKind.Ordinary).Select(static method => method.Name).Order(StringComparer.Ordinal)]);

        GeneratorRun shell = await CSharpGeneratorVerifier<PlugInShells>.RunAsync(
            [("/ShellAnchor.cs", "internal static class Anchor { }")],
            s_shellOptions,
            extraReferences: [body.Output.ToMetadataReference()],
            assemblyName: "Sample.Shell",
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(shell.Diagnostics);
        Assert.Equal(["PlugInEntry.g.cs"], [.. shell.Sources.Select(static source => source.HintName)]);

        string shellSource = shell.SourceText("PlugInEntry.g.cs").IfNone("");
        Assert.Contains("public sealed class AlphaPlugIn : PlugInBase", shellSource, StringComparison.Ordinal);
        Assert.Contains("Shell.Private<Func<PlugInBase, Func<string>, Func<int, bool>,", shellSource, StringComparison.Ordinal);
        Assert.Contains("(this, () => Name, Register);", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override string? Label(string key) => members.Inner.Label(key) ?? base.Label(key);", shellSource, StringComparison.Ordinal);
        Assert.Contains("protected override int? OptionalNumber() => members.OptionalNumber() ?? base.OptionalNumber();", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override bool Compute(int input, ref string text, out int count) { (var returned, text, count) = members.Inner.Compute(input); return returned; }", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override string Transform(int input) => members.Transform(base.Transform(input));", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override bool Flag => members.Flag;", shellSource, StringComparison.Ordinal);
        Assert.Contains("public static class CustomExposed", shellSource, StringComparison.Ordinal);
        Assert.Contains("public static Delegate Attach => Shell.Private<Func<ExposedHost, Action>>(nameof(PlugInEntry.CustomExposed));", shellSource, StringComparison.Ordinal);
        Assert.Contains("file static class Shell", shellSource, StringComparison.Ordinal);
        Assert.Contains("\"lib/Sample.dll\"", shellSource, StringComparison.Ordinal);
        Assert.Contains("file sealed class Context(string path) : AssemblyLoadContext", shellSource, StringComparison.Ordinal);

        INamedTypeSymbol? generatedPlugIn = shell.Output.GetTypeByMetadataName("AlphaPlugIn");
        INamedTypeSymbol? generatedExposed = shell.Output.GetTypeByMetadataName("CustomExposed");
        Assert.NotNull(generatedPlugIn);
        Assert.NotNull(generatedExposed);
        Assert.True(generatedPlugIn.IsSealed);
        Assert.Equal("PlugInBase", generatedPlugIn.BaseType?.Name);
        Assert.Equal(5, generatedPlugIn.GetMembers().OfType<ISymbol>().Count(static member => member.IsOverride && member is IMethodSymbol { MethodKind: MethodKind.Ordinary } or IPropertySymbol));
        Assert.Contains(generatedExposed.GetMembers().OfType<IPropertySymbol>(), static property => property.Name is "Attach" && property.IsStatic);
    }

    // --- [INCREMENTAL]

    [Fact]
    public async Task CachesBothBodyAndShellOutputsOnUnchangedRerun() {
        GeneratorRun firstBody = await CSharpGeneratorVerifier<PlugInShells>.RunAsync(
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            s_shellOptions,
            assemblyName: "Sample.Body",
            cancellationToken: TestContext.Current.CancellationToken);
        Compilation bodyInput = firstBody.Output.RemoveSyntaxTrees(firstBody.Result.GeneratedTrees);
        GeneratorRun secondBody = CSharpGeneratorVerifier<PlugInShells>.Rerun(firstBody.Driver, bodyInput, TestContext.Current.CancellationToken);

        Assert.NotEmpty(secondBody.OutputReasons);
        Assert.All(secondBody.OutputReasons, static reason => Assert.Equal(IncrementalStepRunReason.Cached, reason));

        GeneratorRun firstShell = await CSharpGeneratorVerifier<PlugInShells>.RunAsync(
            [("/ShellAnchor.cs", "internal static class Anchor { }")],
            s_shellOptions,
            extraReferences: [firstBody.Output.ToMetadataReference()],
            assemblyName: "Sample.Shell",
            cancellationToken: TestContext.Current.CancellationToken);
        Compilation shellInput = firstShell.Output.RemoveSyntaxTrees(firstShell.Result.GeneratedTrees);
        GeneratorRun secondShell = CSharpGeneratorVerifier<PlugInShells>.Rerun(firstShell.Driver, shellInput, TestContext.Current.CancellationToken);

        Assert.NotEmpty(secondShell.OutputReasons);
        Assert.All(secondShell.OutputReasons, static reason => Assert.Equal(IncrementalStepRunReason.Cached, reason));
    }
}
