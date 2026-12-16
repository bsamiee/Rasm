using System.Runtime.InteropServices;
using BenchmarkDotNet.Filters;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

public static class RhinoBenchHost {
    public static T Run<T>(IO<T> effect) => Session.Run(effect).ThrowIfFail();

    public static T OnMainThread<T>(Func<T> body) => Run(IO.lift(body).OnMainThread);

    public static Unit OnMainThread(Action body) => Run(IO.lift(body).OnMainThread);

    public static IO<Unit> Native => RhinoProcess.Native.OnMainThread;

    public static (T Value, EnvIO Scope) OpenSession<T>(IO<T> setup) {
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        try {
            return (Run(setup.OnMainThread.Scoped(Some(scope))), scope);
        } catch {
            _ = OnMainThread(scope.Dispose);
            throw;
        }
    }

    public static RhinoDoc OpenDocument() => Run(RhinoProcess.Opened(RhinoPlatform.Mode).OnMainThread);

    public static RhinoDoc OpenHeadlessDocument() => Run(RhinoProcess.Opened(RhinoMode.Headless).OnMainThread);

    public static Unit CloseDocument(RhinoDoc doc) => Run(RhinoProcess.Closed(doc).OnMainThread);
}

internal static partial class RhinoProcess {
    internal const string HostKind = "benchmark";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, BenchHost.Rhino, launchDirectory,
            new SimpleFilter(static benchmark =>
                (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))),
            static work => Boot.Bind(_ => Finished(work, "after benchmarks", Console.Error.WriteLine)));
}
