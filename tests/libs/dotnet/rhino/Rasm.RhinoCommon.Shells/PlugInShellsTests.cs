using Microsoft.CodeAnalysis;
using Xunit;

namespace Rasm.RhinoCommon.Shells.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlugInShellsTests {

    // --- [FIXTURES]

    private const string SharedContracts = """
        #nullable enable
        using System;
        using System.Collections.Generic;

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
                public virtual void Capture(List<string> values) => values.Clear();
            }

            public abstract class ExposedHost {
                public string HostName => "Exposed";
            }

            public sealed class PlugInCallbacks(Func<string> name, Func<int, bool> register) {
                public string? Label(string key) => key;
                public (bool Ok, string Text, int Count) Compute(int input) => (register(input), name(), input);
                public void Capture(ICollection<string> values) => values.Add(name());
            }

            public static class PlugInShell {
                public static (PlugInCallbacks Inner, Func<int?> OptionalNumber, Func<string, string> Transform, bool Flag)
                Bind<TDefinition>(PlugInBase host, Func<string> name, Func<int, bool> register)
                    where TDefinition : IDefined<Spec> =>
                    (new PlugInCallbacks(name, register), () => 42, inherited => inherited, true);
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
    public void EmitsNothingWhenPlugInBodyPropertyIsMissingOrEmpty() {
        GeneratorRun missing = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            Map(("build_property.PlugInShellTypes", "T:PlugInHost.PlugInShell")),
            cancellationToken: TestContext.Current.CancellationToken);
        GeneratorRun empty = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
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
    public void GeneratesEntryAndCompilableShellWithExposedNestedTupleNullableFallbackRefOutAndInheritedOverrides() {
        GeneratorRun body = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            s_shellOptions,
            assemblyName: "Sample.Body",
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(body.Diagnostics);
        Assert.Equal(["AlphaPlugIn.g.cs"], [.. body.Sources.Select(static source => source.HintName)]);

        string entrySource = body.SourceText("AlphaPlugIn.g.cs").IfNone(static () => throw new InvalidOperationException("Missing AlphaPlugIn.g.cs"));
        Assert.Contains("var members = PlugInShell.Bind<AlphaPlugIn>(host, name, register);", entrySource, StringComparison.Ordinal);
        Assert.Contains("return ((members.Inner.Label, members.Inner.Compute, members.Inner.Capture), members.OptionalNumber, members.Transform, members.Flag);", entrySource, StringComparison.Ordinal);
        Assert.DoesNotContain("PlugInCallbacks", entrySource, StringComparison.Ordinal);
        Assert.Contains("=> ExposedShell.Bind<AlphaPlugIn>(host);", entrySource, StringComparison.Ordinal);

        INamedTypeSymbol? generatedEntry = body.Output.GetTypeByMetadataName("PlugInEntry");
        Assert.NotNull(generatedEntry);
        Assert.Equal(["AlphaPlugIn", "CustomExposed"], [.. generatedEntry.GetMembers().OfType<IMethodSymbol>().Where(static method => method.MethodKind is MethodKind.Ordinary).Select(static method => method.Name).Order(StringComparer.Ordinal)]);

        GeneratorRun shell = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/ShellAnchor.cs", "internal static class Anchor { }")],
            s_shellOptions,
            extraReferences: [body.Output.ToMetadataReference()],
            assemblyName: "Sample.Shell",
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(shell.Diagnostics);
        Assert.Equal(["PlugInEntry.g.cs"], [.. shell.Sources.Select(static source => source.HintName)]);

        string shellSource = shell.SourceText("PlugInEntry.g.cs").IfNone(static () => throw new InvalidOperationException("Missing PlugInEntry.g.cs"));
        Assert.Contains("(this, () => Name, Register);", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override string? Label(string key) => members.Inner.Label(key) ?? base.Label(key);", shellSource, StringComparison.Ordinal);
        Assert.Contains("protected override int? OptionalNumber() => members.OptionalNumber() ?? base.OptionalNumber();", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override bool Compute(int input, ref string text, out int count) { (var returned, text, count) = members.Inner.Compute(input); return returned; }", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override void Capture(List<string> values) => members.Inner.Capture(values);", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override string Transform(int input) => members.Transform(base.Transform(input));", shellSource, StringComparison.Ordinal);
        Assert.Contains("public override bool Flag => members.Flag;", shellSource, StringComparison.Ordinal);
        Assert.Contains("\"lib/Sample.dll\"", shellSource, StringComparison.Ordinal);

        INamedTypeSymbol? generatedPlugIn = shell.Output.GetTypeByMetadataName("AlphaPlugIn");
        INamedTypeSymbol? generatedExposed = shell.Output.GetTypeByMetadataName("CustomExposed");
        Assert.NotNull(generatedPlugIn);
        Assert.NotNull(generatedExposed);
        Assert.True(generatedPlugIn.IsSealed);
        Assert.Equal("PlugInBase", generatedPlugIn.BaseType?.Name);
        Assert.Equal(["Capture", "Compute", "Flag", "Label", "OptionalNumber", "Transform"], [.. generatedPlugIn.GetMembers()
            .Where(static member => member.IsOverride && member is IMethodSymbol { MethodKind: MethodKind.Ordinary } or IPropertySymbol)
            .Select(static member => member.Name).Order(StringComparer.Ordinal)]);
        Assert.Contains(generatedExposed.GetMembers().OfType<IPropertySymbol>(), static property => property.Name is "Attach" && property.IsStatic);
    }

    // --- [REGISTRATIONS]

    private const string RegistrationContracts = """
        #nullable enable
        using System;
        using System.Collections.Generic;

        namespace PlugInHost {
            public abstract class EffectBase { }

            public abstract class StackBase<TSelf> : EffectBase where TSelf : StackBase<TSelf>, new() { }

            public sealed record Row(Type Type);

            public static class Rows {
                public static Row Effect<T>() where T : EffectBase => new(typeof(T));

                public static Row Stack<T>() where T : StackBase<T>, new() => new(typeof(T));
            }

            public static class RowShell {
                public static Action Bind<TDefinition>(PlugInBase host, IEnumerable<Row> registered) where TDefinition : IDefined<Spec> => () => _ = host.Name;
            }
        }
        """;

    private const string RegisteredBody = """
        #nullable enable
        using PlugInHost;

        namespace Sample {
            public sealed class Marker : IDefined<Spec> {
                public static Spec Definition => new("Marker");
            }

            internal sealed class Plain : EffectBase { }

            internal sealed class Stacked : StackBase<Stacked> { }

            public abstract class Unfinished : EffectBase { }

            public sealed class Generic<T> : EffectBase { }
        }
        """;

    private static readonly Map<string, string> s_rowOptions = Map(
        ("build_property.PlugInBody", "lib/Sample.dll"),
        ("build_property.PlugInShellTypes", "T:PlugInHost.RowShell"),
        ("build_property.PlugInRegistrationTypes", "T:PlugInHost.Rows"));

    [Fact]
    public void WritesOneRowPerConcreteClassAtItsMostSpecificOperationAndHandsTheRowsToEachBind() {
        GeneratorRun body = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/Contracts.cs", SharedContracts), ("/Rows.cs", RegistrationContracts), ("/Body.cs", RegisteredBody)],
            s_rowOptions,
            assemblyName: "Sample.Body",
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(body.Diagnostics);
        Assert.Equal(["Marker.g.cs", "Registered.g.cs"], [.. body.Sources.Select(static source => source.HintName).Order(StringComparer.Ordinal)]);
        Assert.Contains(
            "    public static global::System.Collections.Immutable.ImmutableArray<global::PlugInHost.Row> Row => [global::PlugInHost.Rows.Effect<global::Sample.Plain>(), global::PlugInHost.Rows.Stack<global::Sample.Stacked>()];",
            body.SourceText("Registered.g.cs").IfNone(static () => throw new InvalidOperationException("Missing Registered.g.cs")),
            StringComparison.Ordinal);
        Assert.Contains(
            "    public static Action Marker(PlugInBase host) => RowShell.Bind<Marker>(host, [.. global::Registered.Row]);",
            body.SourceText("Marker.g.cs").IfNone(static () => throw new InvalidOperationException("Missing Marker.g.cs")),
            StringComparison.Ordinal);

        GeneratorRun shell = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/ShellAnchor.cs", "internal static class Anchor { }")],
            s_rowOptions,
            extraReferences: [body.Output.ToMetadataReference()],
            assemblyName: "Sample.Shell",
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(shell.Diagnostics);
        Assert.Equal(["PlugInEntry.g.cs"], [.. shell.Sources.Select(static source => source.HintName)]);
    }

    [Fact]
    public void RefusesAClassThatMeetsARowButThatGeneratedCodeCannotName() {
        GeneratorRun body = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/Contracts.cs", SharedContracts), ("/Rows.cs", RegistrationContracts), ("/Hidden.cs", """
                using PlugInHost;

                namespace Sample {
                    file sealed class Hidden : EffectBase { }
                }
                """)],
            Map(("build_property.PlugInRegistrationTypes", "T:PlugInHost.Rows")),
            cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(["SHELL005"], [.. body.Diagnostics.Select(static diagnostic => diagnostic.Id)]);
        Assert.Contains("ImmutableArray<global::PlugInHost.Row> Row => [];", body.SourceText("Registered.g.cs").IfNone(""), StringComparison.Ordinal);
    }

    // --- [INCREMENTAL]

    [Fact]
    public void CachesBothBodyAndShellOutputsOnUnchangedRerun() {
        GeneratorRun firstBody = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/Contracts.cs", SharedContracts), ("/Body.cs", BodyDefinitions)],
            s_shellOptions,
            assemblyName: "Sample.Body",
            cancellationToken: TestContext.Current.CancellationToken);
        Compilation bodyInput = firstBody.Output.RemoveSyntaxTrees(firstBody.Result.GeneratedTrees);
        GeneratorRun secondBody = CSharpGeneratorVerifier.Rerun(firstBody.Driver, bodyInput, TestContext.Current.CancellationToken);

        Assert.NotEmpty(secondBody.OutputReasons);
        Assert.All(secondBody.OutputReasons, static reason => Assert.Equal(IncrementalStepRunReason.Cached, reason));

        GeneratorRun firstShell = CSharpGeneratorVerifier.Run(
            new PlugInShells(),
            [("/ShellAnchor.cs", "internal static class Anchor { }")],
            s_shellOptions,
            extraReferences: [firstBody.Output.ToMetadataReference()],
            assemblyName: "Sample.Shell",
            cancellationToken: TestContext.Current.CancellationToken);
        Compilation shellInput = firstShell.Output.RemoveSyntaxTrees(firstShell.Result.GeneratedTrees);
        GeneratorRun secondShell = CSharpGeneratorVerifier.Rerun(firstShell.Driver, shellInput, TestContext.Current.CancellationToken);

        Assert.NotEmpty(secondShell.OutputReasons);
        Assert.All(secondShell.OutputReasons, static reason => Assert.Equal(IncrementalStepRunReason.Cached, reason));
    }
}
