using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using System.Runtime.Loader;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Emit;
using Xunit;

namespace Rasm.RhinoCommon.Shells.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed class Options(IReadOnlyDictionary<string, string> settings) : AnalyzerConfigOptions {
    public override bool TryGetValue(string key, [NotNullWhen(true)] out string? value) => settings.TryGetValue(key, out value);
}

file sealed class ProjectOptions(string shells, string registrations, string kind) : AnalyzerConfigOptionsProvider {
    private static readonly Options s_empty = new(FrozenDictionary<string, string>.Empty);

    public override AnalyzerConfigOptions GlobalOptions { get; } = new Options(new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase) {
        ["build_property.PlugInBody"] = shells.Length is 0 ? "" : "lib/Body.dll",
        ["build_property.PlugInShellTypes"] = shells,
        ["build_property.PlugInRegistrationTypes"] = registrations,
        ["build_property.RhinoOutputKind"] = kind,
    });

    public override AnalyzerConfigOptions GetOptions(SyntaxTree tree) => s_empty;

    public override AnalyzerConfigOptions GetOptions(AdditionalText textFile) => s_empty;
}

public sealed class ShellFixture {
    private readonly CSharpParseOptions _parse = new(LanguageVersion.Preview);
    private readonly CSharpCompilation _project = CSharpCompilation.Create(
        "Body",
        references: Assert.IsType<string>(AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES"))
            .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
            .Select(static path => MetadataReference.CreateFromFile(path)),
        options: new CSharpCompilationOptions(OutputKind.DynamicallyLinkedLibrary, nullableContextOptions: NullableContextOptions.Enable));

    public static void Invoke(Compilation body) {
        using MemoryStream image = new();
        EmitResult emitted = body.WithOptions(body.Options.WithOutputKind(OutputKind.ConsoleApplication))
            .Emit(image, cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(emitted.Success, string.Join(Environment.NewLine, emitted.Diagnostics));
        AssemblyLoadContext context = new(body.AssemblyName, isCollectible: true);
        try {
            image.Position = 0;
            Assert.IsType<MethodInfo>(context.LoadFromStream(image).EntryPoint, exactMatch: false).CreateDelegate<Action>()();
        } finally {
            context.Unload();
        }
    }

    public (Compilation Output, ImmutableArray<Diagnostic> Diagnostics) Generate(
        string source, string shells = "", string registrations = "", Compilation? body = null, string kind = "") {
        CancellationToken token = TestContext.Current.CancellationToken;
        CSharpCompilation input = body is null ? _project : _project.WithAssemblyName("Shell").AddReferences(body.ToMetadataReference());
        GeneratorDriver driver = CSharpGeneratorDriver.Create(
            generators: [new PlugInShells().AsSourceGenerator()],
            parseOptions: _parse,
            optionsProvider: new ProjectOptions(shells, registrations, kind));
        _ = driver.RunGeneratorsAndUpdateCompilation(
            input.AddSyntaxTrees(CSharpSyntaxTree.ParseText(source, _parse, "Definition.cs", cancellationToken: token)),
            out Compilation output, out ImmutableArray<Diagnostic> diagnostics, token);
        return (output, diagnostics);
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlugInShellsTests(ShellFixture fixture) : IClassFixture<ShellFixture> {
    [Fact]
    public void ASecondHostGetsItsOwnEntryAndOverridesOnlyTheMatchingRenderOverload() {
        const string Shells = "T:Hosts.Renderer|T:Hosts.Other+Canvas|T:Hosts.Exported=AttachCanvas";
        (Compilation body, ImmutableArray<Diagnostic> diagnostics) = fixture.Generate("""
            using System;
            namespace Hosts {
                public interface IRender;
                public class Engine {
                    public virtual int Render(int width, bool blowup, int quality) => quality;
                    public virtual int Render(int width, bool blowup) => -1;
                    public virtual bool Load(int mode, ref string message, out int status) => throw new NotSupportedException();
                    public virtual string? Label(string key) => key;
                    protected int Read(int key) => key;
                    protected string Read(string key) => key;
                }
                public sealed record Readers(Func<int, int> ReadById, Func<string, string> ReadByName);
                public sealed class Callbacks(Readers readers) {
                    public int Render(int width, bool blowup) => readers.ReadById(blowup ? width * 2 : width);
                    public (bool Accepted, string Message, int Status) Load(int mode) => (mode > 0, readers.ReadByName("load"), mode);
                    public string? Label(string key) => null;
                }
                public static class Renderer {
                    public static Callbacks Bind<T>(Engine host, Readers readers) where T : IRender => new(readers);
                }
                public abstract class Canvas {
                    public abstract int Width { get; }
                    public abstract int Height { get; }
                }
                public static class Other {
                    public static (int Width, int Height) Bind<T>(Canvas host) where T : IRender => (21, 13);
                }
                public static class Exported {
                    public static Action Bind<T>(Canvas host) where T : IRender => () => _ = host.Width;
                }
            }
            namespace Sample {
                public sealed partial class Draft : Hosts.IRender {
                    public static void Main() {
                        var callbacks = PlugInEntry.Draft(new Hosts.Engine(), id => id + 3, key => key.ToUpperInvariant());
                        Xunit.Assert.Equal(17, callbacks.Render(7, true));
                        Xunit.Assert.Equal((false, "LOAD", -5), callbacks.Load(-5));
                        Xunit.Assert.Null(callbacks.Label("title"));
                    }
                }
                public sealed partial class Draft : IDisposable { public void Dispose() { } }
            }
            """, Shells);
        Assert.Empty(diagnostics);
        ShellFixture.Invoke(body);
        (Compilation shell, ImmutableArray<Diagnostic> errors) = fixture.Generate("""
            using Hosts;
            public static class Consumer {
                public static Engine Engine() => new Draft();
                public static Canvas Attach() {
                    Canvas canvas = new DraftCanvas();
                    ((System.Func<Canvas, System.Action>)AttachCanvas.Attach)(canvas)();
                    return canvas;
                }
            }
            """, Shells, body: body);
        Assert.Empty(errors);
        using MemoryStream image = new();
        EmitResult emitted = shell.Emit(image, cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(emitted.Success, string.Join(Environment.NewLine, emitted.Diagnostics));
        INamedTypeSymbol engine = Assert.IsType<INamedTypeSymbol>(shell.GetTypeByMetadataName("Draft"), exactMatch: false);
        INamedTypeSymbol host = Assert.IsType<INamedTypeSymbol>(engine.BaseType, exactMatch: false);
        IMethodSymbol overload = Assert.Single(host.GetMembers("Render").OfType<IMethodSymbol>(), static method => method.Parameters.Length is 2);
        IMethodSymbol render = Assert.Single(engine.GetMembers(overload.Name).OfType<IMethodSymbol>());
        Assert.True(SymbolEqualityComparer.Default.Equals(overload, render.OverriddenMethod));
    }

    [Fact]
    public void EachConcreteEffectReachesTheBindingOnceThroughItsMostSpecificRegistration() {
        (Compilation body, ImmutableArray<Diagnostic> diagnostics) = fixture.Generate("""
            using System;
            using System.Collections.Generic;
            using System.Linq;
            namespace Effects {
                public interface IDefinition;
                public abstract class Host;
                public abstract class Effect;
                public abstract class Stack<T> : Effect where T : Stack<T>, new();
                public enum Kind { Ordinary, Layered }
                public static class Catalog { public sealed record Row(Type Type); }
                public static class Display { public sealed record Row(Kind Kind, Type Type); }
                public static class Rows {
                    public static Catalog.Row EffectType<T>() where T : Effect => new(typeof(T));
                    public static Display.Row Ordinary<T>() where T : Effect => new(Kind.Ordinary, typeof(T));
                    public static Display.Row Layered<T>() where T : Stack<T>, new() => new(Kind.Layered, typeof(T));
                }
                public static class Binding {
                    public static Func<Display.Row[]> Bind<T>(Host host, IEnumerable<Display.Row> entries, IEnumerable<Catalog.Row> catalog) where T : IDefinition
                        => () => (from entry in entries join effect in catalog on entry.Type equals effect.Type select entry).ToArray();
                }
                internal sealed class Owner : Host, IDefinition {
                    internal sealed class Contrast : Stack<Contrast>;
                    public static void Main() {
                        Display.Row[] rows = PlugInEntry.Owner(new Owner())();
                        Xunit.Assert.Equal(new Display.Row[] {
                            new(Kind.Ordinary, typeof(Grain)), new(Kind.Layered, typeof(Contrast))
                        }, rows.OrderBy(row => row.Kind));
                    }
                }
                internal sealed partial class Grain : Effect;
                internal sealed partial class Grain;
                internal abstract class Incomplete : Effect;
                internal sealed class Open<T> : Effect;
                internal sealed class Foreign<T> { public sealed class Nested : Effect; }
            }
            """, "T:Effects.Binding", "T:Effects.Rows");
        Assert.Empty(diagnostics);
        ShellFixture.Invoke(body);
    }

    [Theory]
    [InlineData("public static System.Func<int> Draft(Host Value, System.Func<int> absent) => absent;", "SHELL002")]
    [InlineData("public static System.Func<bool> Draft(Host Unsupported) => () => true;", "SHELL003")]
    public void AStaleBodyThatNoLongerFitsTheHostReportsAShellErrorWithoutASourceLocation(string entry, string code) {
        Compilation body = fixture.Generate($$"""
            public class Host { public virtual int Value() => 0; }
            public static class PlugInEntry { {{entry}} }
            """).Output;
        Diagnostic diagnostic = Assert.Single(fixture.Generate("", "T:Hosts.Binding", body: body).Diagnostics);
        Assert.Equal(code, diagnostic.Id);
        Assert.Equal(DiagnosticSeverity.Error, diagnostic.Severity);
        Assert.Equal(Location.None, diagnostic.Location);
    }

    [Theory]
    [InlineData("public sealed class Own : IFirst; public sealed class Other : ISecond;", "Own")]
    [InlineData("public sealed class Other : ISecond;", "Other")]
    [InlineData("", null)]
    public void AHostTakingOnePlugInBindsTheEarliestRowThatFindsADefinition(string definitions, string? shell) {
        (Compilation output, ImmutableArray<Diagnostic> diagnostics) = fixture.Generate($$"""
            namespace Rhino.PlugIns { public class PlugIn { public virtual int Load() => 0; } }
            namespace Hosts {
                using System;
                public interface IFirst;
                public interface ISecond;
                public static class First { public static Func<int> Load<T>(Rhino.PlugIns.PlugIn host) where T : IFirst => () => 1; }
                public static class Second { public static Func<int> Load<T>(Rhino.PlugIns.PlugIn host) where T : ISecond => () => 2; }
                {{definitions}}
            }
            """, "T:Hosts.First|T:Hosts.Second", kind: "PlugIn");
        Assert.Equal(shell is null ? ["SHELL010"] : [], diagnostics.Select(static diagnostic => diagnostic.Id), StringComparer.Ordinal);
        Assert.Equal(shell is null ? [] : [shell], output.GetTypeByMetadataName("PlugInEntry")?.GetMembers().OfType<IMethodSymbol>()
            .Where(static method => method.MethodKind is MethodKind.Ordinary).Select(static method => method.Name) ?? [], StringComparer.Ordinal);
    }

    public static TheoryData<string, string, string?, string> InvalidBindings
        => [
            ("T:Hosts.Absent", "", null, "SHELL001"),
            ("", "T:Hosts.Absent", null, "SHELL001"),
            ("T:Hosts.ByMember", "", "Definition", "SHELL002"),
            ("T:Hosts.ByOverride", "", "Definition", "SHELL003"),
            ("T:Hosts.First|T:Hosts.Second", "", "Definition", "SHELL004"),
            ("", "T:Hosts.Rows", "Hidden", "SHELL005"),
        ];

    [Theory]
    [MemberData(nameof(InvalidBindings))]
    public void InvalidBindingsIdentifyTheOffendingDeclarationOrTheProjectOption(string shells, string registrations, string? subject, string code) {
        const string Source = """
            using System;
            namespace Hosts;
            public interface IDefinition;
            public class Host {
                public virtual bool Enabled => true;
                public string Title => "fixed";
            }
            public static class ByMember {
                public static Action Bind<T>(Host host, Func<int> missing) where T : IDefinition => () => _ = missing();
            }
            public static class ByOverride {
                public static (bool Enabled, string Title) Bind<T>(Host host) where T : IDefinition => (false, "new");
            }
            public static class First {
                public static Action Bind<T>(Host host) where T : IDefinition => () => _ = host.Title;
            }
            public static class Second {
                public static Action Bind<T>(Host host) where T : IDefinition => () => _ = host.Title;
            }
            public sealed class Definition : IDefinition;
            public abstract class Effect;
            #line 40 "Effects.cs"
            file sealed class Hidden : Effect;
            #line default
            public static class Rows {
                public static Type EffectType<T>() where T : Effect => typeof(T);
            }
            """;
        (Compilation output, ImmutableArray<Diagnostic> diagnostics) = fixture.Generate(Source, shells, registrations);
        Diagnostic diagnostic = Assert.Single(diagnostics);
        Assert.Equal(code, diagnostic.Id);
        Assert.Equal(DiagnosticSeverity.Error, diagnostic.Severity);
        Location expected = subject is null ? Location.None : output.SyntaxTrees.First().GetRoot(TestContext.Current.CancellationToken)
            .DescendantTokens().Single(token => string.Equals(token.ValueText, subject, StringComparison.Ordinal)).GetLocation();
        Assert.Equal((expected.SourceSpan, expected.GetLineSpan(), expected.GetMappedLineSpan()),
            (diagnostic.Location.SourceSpan, diagnostic.Location.GetLineSpan(), diagnostic.Location.GetMappedLineSpan()));
    }
}
