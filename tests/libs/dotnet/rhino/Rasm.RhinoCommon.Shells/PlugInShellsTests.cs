using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using System.Runtime.InteropServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Emit;
using Xunit;

namespace Rasm.RhinoCommon.Shells.Tests;

file sealed class Options(FrozenDictionary<string, string> settings) : AnalyzerConfigOptions {
    public override bool TryGetValue(string key, [NotNullWhen(true)] out string? value) => settings.TryGetValue(key, out value);
}

file sealed class ProjectOptions(string shells, string registrations) : AnalyzerConfigOptionsProvider {
    private static readonly Options s_empty = new(FrozenDictionary<string, string>.Empty);

    public override AnalyzerConfigOptions GlobalOptions { get; } = new Options(new Dictionary<string, string> {
        ["build_property.PlugInBody"] = "lib/Body.dll",
        ["build_property.PlugInShellTypes"] = shells,
        ["build_property.PlugInRegistrationTypes"] = registrations,
    }.ToFrozenDictionary(StringComparer.OrdinalIgnoreCase));

    public override AnalyzerConfigOptions GetOptions(SyntaxTree tree) => s_empty;

    public override AnalyzerConfigOptions GetOptions(AdditionalText textFile) => s_empty;
}

public sealed class ShellFixture {
    private readonly CSharpParseOptions _parse = new(LanguageVersion.Preview);
    private readonly CSharpCompilation _project = CSharpCompilation.Create(
        "Body",
        references: Assert.IsType<string>(AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES")).Split(Path.PathSeparator)
            .Where(path => path.StartsWith(RuntimeEnvironment.GetRuntimeDirectory(), StringComparison.Ordinal))
            .Select(static path => MetadataReference.CreateFromFile(path)),
        options: new CSharpCompilationOptions(OutputKind.DynamicallyLinkedLibrary, nullableContextOptions: NullableContextOptions.Enable));

    public (Compilation Output, ImmutableArray<Diagnostic> Diagnostics) Generate(
        string source, string shells = "", string registrations = "", Compilation? body = null) {
        CancellationToken token = TestContext.Current.CancellationToken;
        CSharpCompilation input = body is null ? _project : _project.WithAssemblyName("Shell").AddReferences(body.ToMetadataReference());
        GeneratorDriver driver = CSharpGeneratorDriver.Create(
            generators: [new PlugInShells().AsSourceGenerator()],
            parseOptions: _parse,
            optionsProvider: new ProjectOptions(shells, registrations));
        _ = driver.RunGeneratorsAndUpdateCompilation(
            input.AddSyntaxTrees(CSharpSyntaxTree.ParseText(source, _parse, "Definition.cs", cancellationToken: token)),
            out Compilation output, out ImmutableArray<Diagnostic> diagnostics, token);
        return (output, diagnostics);
    }
}

public sealed class PlugInShellsTests(ShellFixture fixture) : IClassFixture<ShellFixture> {
    [Fact]
    public void ASecondHostGetsItsOwnEntryAndOverridesOnlyTheMatchingRenderOverload() {
        const string Shells = "T:Hosts.Renderer|T:Hosts.Other+Canvas|T:Hosts.Exported=AttachCanvas";
        (Compilation body, ImmutableArray<Diagnostic> diagnostics) = fixture.Generate("""
            using System;
            namespace Hosts {
                public interface IRender;
                public abstract class Engine {
                    public virtual int Render(int width) => width;
                    public abstract int Render(int width, bool blowup);
                    public abstract bool Load(int mode, ref string message, out int status);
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
                public sealed partial class Draft : Hosts.IRender;
                public sealed partial class Draft : IDisposable { public void Dispose() { } }
            }
            """, Shells);
        Assert.Empty(diagnostics);
        Assert.Empty(body.GetDiagnostics(TestContext.Current.CancellationToken).Where(static diagnostic => diagnostic.Severity == DiagnosticSeverity.Error));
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
        INamedTypeSymbol engine = Assert.IsAssignableFrom<INamedTypeSymbol>(shell.GetTypeByMetadataName("Draft"));
        IMethodSymbol render = Assert.Single(engine.GetMembers("Render").OfType<IMethodSymbol>());
        Assert.Equal([SpecialType.System_Int32, SpecialType.System_Boolean], render.OverriddenMethod!.Parameters.Select(static parameter => parameter.Type.SpecialType));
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
                public sealed record Row(string Kind, Type Type);
                public static class Rows {
                    public static Row Ordinary<T>() where T : Effect => new("ordinary", typeof(T));
                    public static Row Layered<T>() where T : Stack<T>, new() => new("layered", typeof(T));
                }
                public static class Binding {
                    public static Action<string[]> Bind<T>(Host host, IEnumerable<Row> entries) where T : IDefinition =>
                        output => entries.Select(row => $"{row.Kind} {row.Type.Name}").ToArray().CopyTo(output, 0);
                }
                internal sealed class Owner : Host, IDefinition {
                    internal sealed class Contrast : Stack<Contrast>;
                    public static void Main(string[] output) => PlugInEntry.Owner(new Owner())(output);
                }
                internal sealed partial class Grain : Effect;
                internal sealed partial class Grain;
                internal abstract class Incomplete : Effect;
                internal sealed class Open<T> : Effect;
            }
            """, "T:Effects.Binding", "T:Effects.Rows");
        Assert.Empty(diagnostics);
        using MemoryStream image = new();
        EmitResult emitted = body.WithOptions(body.Options.WithOutputKind(OutputKind.ConsoleApplication)).Emit(image, cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(emitted.Success, string.Join(Environment.NewLine, emitted.Diagnostics));
        string[] rows = new string[2];
        Assert.IsType<MethodInfo>(Assembly.Load(image.ToArray()).EntryPoint, exactMatch: false).CreateDelegate<Action<string[]>>()(rows);
        Assert.Equal(["layered Contrast", "ordinary Grain"], rows.Order(StringComparer.Ordinal));
    }

    public static TheoryData<string, string, string, string> InvalidBindings => [
        ("T:Hosts.Absent", "", "", "SHELL001"),
        ("T:Hosts.ByMember", "", "Definition", "SHELL002"),
        ("T:Hosts.ByOverride", "", "Definition", "SHELL003"),
        ("T:Hosts.First|T:Hosts.Second", "", "Definition", "SHELL004"),
        ("", "T:Hosts.Rows", "Hidden", "SHELL005"),
    ];

    [Theory]
    [MemberData(nameof(InvalidBindings))]
    public void InvalidBindingsIdentifyTheOffendingDeclarationOrTheProjectOption(string shells, string registrations, string subject, string code) {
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
            file sealed class Hidden : Effect;
            public static class Rows {
                public static Type EffectType<T>() where T : Effect => typeof(T);
            }
            """;
        Diagnostic diagnostic = Assert.Single(fixture.Generate(Source, shells, registrations).Diagnostics);
        Assert.Equal(code, diagnostic.Id);
        Assert.Equal(DiagnosticSeverity.Error, diagnostic.Severity);
        Assert.Equal(subject, Source.Substring(diagnostic.Location.SourceSpan.Start, diagnostic.Location.SourceSpan.Length));
        Assert.Equal(subject.Length == 0, diagnostic.Location == Location.None);
    }
}
