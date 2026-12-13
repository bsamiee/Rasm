using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.Rhino.Rui;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {

    // --- [ENTRY]

    public static int Main(string[] args)
        => args is [var project, var plugIn, var rui, var references]
            ? Reported(project, Try.lift(() => new PlugInContext(toSeq(File.ReadAllLines(references))).Run(plugIn, rui)).Run()
                .IfFail(error => Seq(Diagnostic(Fault.Of(RuiReason.Unloadable, Path.GetFileName(plugIn), inner: error)))))
            : Reported(AppDomain.CurrentDomain.FriendlyName, Seq(Diagnostic(Fault.Of(RuiReason.Malformed, string.Join(' ', args)))));

    private static int Reported(string origin, Seq<(string Code, string Message)> found)
        => found.Traverse(diagnostic => IO.lift(() => Console.Error.WriteLine($"{origin} : error {diagnostic.Code} : {diagnostic.Message}"))).As()
            .Map(_ => found.IsEmpty ? 0 : 1)
            .Run();

    // --- [OUTPUT]

    private static (string Code, string Message)[] Run(string plugIn, string rui)
        => [.. RuiFiles.Write(plugIn, rui).RunSafe().Match(Succ: static _ => Seq<(string Code, string Message)>(), Fail: static error => toSeq(error.AsIterable()).Map(Diagnostic))];

    private static (string Code, string Message) Diagnostic(Error leaf)
        => leaf.Filter<Fault<RuiReason>>().Head is Fault<RuiReason> fault
            ? (fault.Reason.IfNone(RuiReason.Failed).Key, string.Join(": ", Seq(fault.Message) + fault.Inner.Map(static inner => inner.Message).ToSeq()))
            : (RuiReason.Failed.Key, leaf.Message);

    // --- [LOADING]

    private sealed class PlugInContext(Seq<string> references) : AssemblyLoadContext(nameof(PlugInContext)) {
        private static readonly FrozenSet<string> s_shared =
            Directory.EnumerateFiles(RuntimeEnvironment.GetRuntimeDirectory(), "*.dll").Select(Path.GetFileNameWithoutExtension).OfType<string>().ToFrozenSet(StringComparer.OrdinalIgnoreCase);

        private static readonly Func<string, string, (string Code, string Message)[]> s_run = Program.Run;

        private readonly FrozenDictionary<string, string> _located =
            (references + toSeq(Directory.EnumerateFiles(AppContext.BaseDirectory, "*.dll")))
                .DistinctBy(static path => Path.GetFileNameWithoutExtension(path), StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static path => Path.GetFileNameWithoutExtension(path), static path => path, StringComparer.OrdinalIgnoreCase);

        public Seq<(string Code, string Message)> Run(string plugIn, string rui)
            => LoadFromAssemblyPath(s_run.Method.Module.Assembly.Location).ManifestModule.ResolveMethod(s_run.Method.MetadataToken) switch {
                MethodInfo run => toSeq(run.CreateDelegate<Func<string, string, (string Code, string Message)[]>>()(plugIn, rui)),
                _ => Seq(Diagnostic(Fault.Of(RuiReason.Unloadable, s_run.Method.Name))),
            };

        protected override Assembly? Load(AssemblyName assemblyName)
            => assemblyName.Name is { } name && !s_shared.Contains(name) && _located.TryGetValue(name, out string? path) ? LoadFromAssemblyPath(path) : null;
    }
}
