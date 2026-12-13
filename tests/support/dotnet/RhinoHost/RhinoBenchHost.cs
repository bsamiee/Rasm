using System.Runtime.InteropServices;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Filters;
using Rasm.Benchmarking;
using Rasm.Rhino.Document.Files;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public static class RhinoBenchHost {

    // --- [TOOLCHAIN]

    internal static IConfig CreateConfig(CommandLineOptions? options, string launchDirectory) {
        string artifactsPath = BenchmarkEntry.ResolveArtifactsPath(typeof(RhinoBenchHost).Assembly, launchDirectory);
        ManualConfig config = options is { BaseJob: { Length: > 0 } name } && !name.Equals("default", StringComparison.OrdinalIgnoreCase)
            ? BenchmarkConfigs.RhinoMainThread(artifactsPath, BenchmarkEntry.ParseArguments(["--job", name]).Config?.GetJobs().Single()
                ?? throw new InvalidOperationException($"Could not resolve benchmark job '{name}'."))
            : BenchmarkConfigs.RhinoMainThread(artifactsPath);
        return config.AddFilter(new SimpleFilter(static benchmark =>
            (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
            (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))));
    }

    // --- [EFFECTS]

    public static Fin<T> RunSafe<T>(IO<T> effect) => Session.RunSafe(effect, CancellationToken.None);

    public static T Run<T>(IO<T> effect) => RunSafe(effect).ThrowIfFail();

    public static T OnUiThread<T>(Func<T> body) => Run(IO.lift(body).OnUiThread());

    public static Unit OnUiThread(Action body) => Run(IO.lift(body).OnUiThread());

    // --- [DOCUMENTS]

    public static RhinoDoc OpenDocument() => Run(RhinoProcess.Opened.OnUiThread());

    public static RhinoDoc OpenHeadlessDocument() =>
        Run(IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(file3dmTemplatePath: null))).OnUiThread());

    public static Unit CloseDocument(RhinoDoc doc) => Run(RhinoProcess.Closed(doc).OnUiThread());

    public static T WithDocument<T>(Func<RhinoDoc, T> body) =>
        Run(use(RhinoProcess.Opened, static doc => RhinoProcess.Closed(doc))
            .Bind(doc => IO.lift(() => body(doc)))
            .Bracket()
            .OnUiThread());

    public static T WithHeadlessDocument<T>(Func<RhinoDoc, T> body) =>
        Run(Documents.With(new DocumentSource.Headless(None), doc => IO.lift(() => body(doc)).OnUiThread()));

    // --- [CHECKS]

    public static Unit CheckFaults(string phase) => Run(RhinoFaults.Current.Checked(phase, Console.Error.WriteLine));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoProcess {

    internal const string HostKind = "benchmark";

    [STAThread]
    private static int Main(string[] args) => Run(args, Benchmarks(Environment.CurrentDirectory));

    private static Func<string[], Task<int>> Benchmarks(string launchDirectory) => args =>
        BenchmarkEntry.ParseArguments(args) switch {
            (true, _, var options) when options is not ({ PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled }) =>
                Boot.Bind(_ => Finished(
                        IO.liftAsync(environment => BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, RhinoBenchHost.CreateConfig(options, launchDirectory), environment.Token)),
                        "after benchmarks",
                        Console.Error.WriteLine))
                    .RunAsync(CancellationToken.None).AsTask(),
            (var parsed, _, var options) =>
                BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, RhinoBenchHost.CreateConfig(parsed ? options : null, launchDirectory), CancellationToken.None),
        };
}
