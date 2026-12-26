using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Rasm.Storage.Files;

namespace Rasm.Rhino.Rui;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class Program {
    private static class Writer {
        internal static (string Code, string Message)[] Write(string plugIn, string rui)
            => IO.lift(() => (FilePath.From(plugIn), FilePath.From(rui)).Apply(static (located, written) => (Located: located, Written: written)).As()
                    .MapFail(error => Fault.Of(RuiReason.Arguments, (PlugIn: plugIn, Rui: rui), inner: error)))
                .Bind(static paths => RuiDocument.Write(paths.Located, paths.Written))
                .RunSafe()
                .Match(Succ: static _ => [], Fail: RuiReason.Diagnostics);
    }

    private sealed class PlugInContext(string[] references, bool collectible) : AssemblyLoadContext(nameof(PlugInContext), isCollectible: collectible) {
        private static readonly FrozenSet<string> s_shared =
            $"{AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES")}".Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
                .Where(static path => !path.StartsWith(AppContext.BaseDirectory, StringComparison.OrdinalIgnoreCase))
                .Select(Path.GetFileNameWithoutExtension).OfType<string>().ToFrozenSet(StringComparer.OrdinalIgnoreCase);

        private readonly FrozenDictionary<string, string> _managed = references.Where(static path => path.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
            .DistinctBy(static path => Path.GetFileNameWithoutExtension(path), StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static path => Path.GetFileNameWithoutExtension(path), StringComparer.OrdinalIgnoreCase);

        protected override Assembly? Load(AssemblyName assemblyName)
            => assemblyName.Name is { } name && !s_shared.Contains(name) && _managed.TryGetValue(name, out string? path) ? LoadFromAssemblyPath(path) : null;

        protected override nint LoadUnmanagedDll(string unmanagedDllName)
            => references.Where(path => string.Equals(Path.GetFileName(path), unmanagedDllName, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(Path.GetFileNameWithoutExtension(path), unmanagedDllName, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(Path.GetFileNameWithoutExtension(path), $"lib{unmanagedDllName}", StringComparison.OrdinalIgnoreCase))
                .Select(static path => NativeLibrary.TryLoad(path, out nint handle) ? handle : 0)
                .FirstOrDefault(static handle => handle != 0);
    }

    public static int Main(string[] args) => Run(args, Console.Error, collectible: false);

    internal static int Run(string[] args, TextWriter diagnostics, bool collectible = true) {
        string origin = args is [var project, _, _, _] ? project : AppDomain.CurrentDomain.FriendlyName;
        (string Code, string Message)[] errors = args is [_, var plugIn, var rui, var references] && args.All(static path => Path.IsPathFullyQualified(path))
            ? Generate(plugIn, rui, references, collectible)
            : [(RuiReason.ArgumentsCode, RuiReason.ArgumentsMessage)];
        diagnostics.Write(string.Concat(errors.Select(error => $"{origin} : error {error.Code} : {error.Message}{diagnostics.NewLine}")));
        return errors.Length is 0 ? 0 : 1;
    }

    private static (string Code, string Message)[] Generate(string plugIn, string rui, string references, bool collectible) {
        try {
            PlugInContext context = new(File.ReadAllLines(references), collectible);
            try {
                using AssemblyLoadContext.ContextualReflectionScope scope = context.EnterContextualReflection();
                Func<string, string, (string Code, string Message)[]> write = Writer.Write;
                MethodInfo entry = write.Method;
                return context.LoadFromAssemblyPath(entry.Module.Assembly.Location).ManifestModule.ResolveMethod(entry.MetadataToken) switch {
                    MethodInfo run => run.CreateDelegate<Func<string, string, (string Code, string Message)[]>>()(plugIn, rui),
                    _ => [(RuiReason.UnloadableCode, $"{entry.Name} {RuiReason.UnloadableMessage}")],
                };
            } finally {
                if (collectible) context.Unload();
            }
        } catch (Exception error) when (error is IOException or UnauthorizedAccessException or BadImageFormatException
            or TypeLoadException or TypeInitializationException or MissingMemberException) {
            return [(RuiReason.UnloadableCode, $"{Path.GetFileName(plugIn)} {RuiReason.UnloadableMessage}: {error.GetBaseException().Message.ReplaceLineEndings(": ")}")];
        }
    }
}
