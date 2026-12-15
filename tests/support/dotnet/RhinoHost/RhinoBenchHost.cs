using System.Runtime.InteropServices;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.Filters;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public static class RhinoBenchHost {

    // --- [TOOLCHAIN]

    internal static IConfig CreateConfig(string launchDirectory)
        => BenchmarkEntry.Configured(BenchHost.Rhino, BenchmarkEntry.ResolveArtifactsPath(typeof(RhinoBenchHost).Assembly, launchDirectory))
            .AddFilter(new SimpleFilter(static benchmark =>
                (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))));

    // --- [EFFECTS]

    public static Fin<T> RunSafe<T>(IO<T> effect) => Session.Run(effect);

    public static T Run<T>(IO<T> effect) => RunSafe(effect).ThrowIfFail();

    public static T OnMainThread<T>(Func<T> body) => Run(IO.lift(body).OnMainThread);

    public static Unit OnMainThread(Action body) => Run(IO.lift(body).OnMainThread);

    public static IO<Unit> Native
        => (from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
            from loaded in Products.Accepted(() => PlugIn.LoadPlugIn(id))
            from plugIn in IO.lift(() => Conversions.Required(PlugIn.Find(id)))
            from session in use(Session.Bind(plugIn, typeof(RhinoBenchHost).Assembly, NullLogger.Instance), static _ => Session.Close)
            select unit).OnMainThread;

    // --- [DOCUMENTS]

    public static RhinoDoc OpenDocument() => Run(RhinoProcess.Opened.OnMainThread);

    public static RhinoDoc OpenHeadlessDocument()
        => Run(IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(file3dmTemplatePath: null))).OnMainThread);

    public static Unit CloseDocument(RhinoDoc doc) => Run(RhinoProcess.Closed(doc).OnMainThread);

    public static T WithDocument<T>(Func<RhinoDoc, T> body)
        => Run(use(RhinoProcess.Opened, static doc => RhinoProcess.Closed(doc))
            .Bind(doc => IO.lift(() => body(doc)))
            .Bracket()
            .OnMainThread);

    public static T WithHeadlessDocument<T>(Func<RhinoDoc, T> body)
        => Run(new DocumentSource.Headless().Use(doc => IO.lift(() => body(doc)).OnMainThread));

    // --- [CHECKS]

    public static Unit CheckFaults(string phase) => Run(RhinoFaults.Current.Checked(phase, Console.Error.WriteLine));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoProcess {

    internal const string HostKind = "benchmark";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => (BenchmarkEntry.ParseArguments(args), RhinoBenchHost.CreateConfig(launchDirectory)) switch {
            ((true, _, { } options), var config) when !options.Informational =>
                Boot.Bind(_ => Finished(
                        IO.liftAsync(environment => BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, config, environment.Token)),
                        "after benchmarks",
                        Console.Error.WriteLine))
                    .RunAsync(CancellationToken.None).AsTask(),
            (_, var config) => BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, config, CancellationToken.None),
        };
}
