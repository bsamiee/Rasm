using System.Collections.Generic;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Rasm.Data.Files;
using Rasm.Telemetry;

namespace Rasm.Rhino.Rui;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {

    // --- [ENTRY]

    public static int Main(string[] args)
        => args is [var project, var plugIn, var rui, var references]
            ? Reported(project, Try.lift(() => new PlugInContext(File.ReadLines(references)).Run(plugIn, rui)).Run()
                .IfFail(error => [(RuiReason.UnloadableCode, $"{Path.GetFileName(plugIn)} {RuiReason.UnloadableMessage}: {error.Message.ReplaceLineEndings(": ")}")]))
            : Reported(AppDomain.CurrentDomain.FriendlyName, [(RuiReason.ArgumentsCode, RuiReason.ArgumentsMessage)]);

    private static int Reported(string origin, (string Code, string Message)[] found)
        => found is [] ? 0 : IO.lift(() => Console.Error.Write(string.Concat(found.Select(diagnostic =>
            $"{origin} : error {diagnostic.Code} : {diagnostic.Message}{Environment.NewLine}")))).Map(static _ => 1).Run();

    // --- [OUTPUT]

    private static (string Code, string Message)[] Run(string plugIn, string rui)
        => IO.lift(() => (FilePath.From(plugIn), FilePath.From(rui)).Apply(static (located, written) => (Located: located, Written: written)).As()
                .MapFail(error => Fault.Of(RuiReason.Arguments, (PlugIn: plugIn, Rui: rui), inner: error)))
            .Bind(static paths => RuiDocument.Write(paths.Located, paths.Written))
            .RunSafe()
            .Match<(string Code, string Message)[]>(
                Succ: static _ => [],
                Fail: static error => [.. error.AsIterable().Map(static leaf => (
                    leaf.Filter<Fault<RuiReason>>().Head is Fault<RuiReason> fault ? fault.Reason.IfNone(RuiReason.Failed).Key : RuiReason.Failed.Key,
                    leaf.Messages().ReplaceLineEndings(": ")))]);

    // --- [LOADING]

    private sealed class PlugInContext(IEnumerable<string> references) : AssemblyLoadContext(nameof(PlugInContext)) {
        private static readonly FrozenSet<string> s_shared =
            Directory.EnumerateFiles(RuntimeEnvironment.GetRuntimeDirectory(), "*.dll").Select(Path.GetFileNameWithoutExtension).OfType<string>().ToFrozenSet(StringComparer.OrdinalIgnoreCase);

        private static readonly Func<string, string, (string Code, string Message)[]> s_run = Program.Run;

        private readonly FrozenDictionary<string, string> _located =
            references.Select(static path => (Name: Path.GetFileNameWithoutExtension(path), Path: path))
                .DistinctBy(static held => held.Name, StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static held => held.Name, static held => held.Path, StringComparer.OrdinalIgnoreCase);

        public (string Code, string Message)[] Run(string plugIn, string rui)
            => LoadFromAssemblyPath(s_run.Method.Module.Assembly.Location).ManifestModule.ResolveMethod(s_run.Method.MetadataToken) switch {
                MethodInfo run => run.CreateDelegate<Func<string, string, (string Code, string Message)[]>>()(plugIn, rui),
                _ => [(RuiReason.UnloadableCode, $"{s_run.Method.Name} {RuiReason.UnloadableMessage}")],
            };

        protected override Assembly? Load(AssemblyName assemblyName)
            => assemblyName.Name is { } name && !s_shared.Contains(name) && _located.TryGetValue(name, out string? path)
                ? File.ReadAllBytes(path) switch {
                    var image when image.AsSpan().IndexOf("ReferenceAssemblyAttribute\0"u8) is >= 0 and var mark => LoadFromStream(new MemoryStream([.. image[..mark], (byte)'_', .. image[(mark + 1)..]])),
                    _ => LoadFromAssemblyPath(path),
                }
                : null;
    }
}
