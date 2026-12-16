using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Rasm.Data.Files;
using Rasm.Telemetry;
using SuperLinq;

namespace Rasm.Rhino.Rui;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {

    // --- [ENTRY]

    public static int Main(string[] args)
        => args is [var project, var plugIn, var rui, var references]
            ? Reported(project, Try.lift(() => new PlugInContext(toSeq(File.ReadLines(references)).Strict()).Run(plugIn, rui)).Run()
                .IfFail(error => [(RuiReason.UnloadableCode, $"{Path.GetFileName(plugIn)} {RuiReason.UnloadableMessage}: {Described(error)}")]))
            : Reported(AppDomain.CurrentDomain.FriendlyName, [(RuiReason.ArgumentsCode, RuiReason.ArgumentsMessage)]);

    private static int Reported(string origin, (string Code, string Message)[] found)
        => found is [] ? 0 : IO.lift(() => Console.Error.Write(string.Concat(found.Select(diagnostic =>
            $"{origin} : error {diagnostic.Code} : {diagnostic.Message}{Environment.NewLine}")))).Map(static _ => 1).Run();

    // --- [DIAGNOSTICS]

    private static readonly Option<string> s_repository = Repository(typeof(Program).Assembly);

    private static string Described(Error error) => string.Join(": ", Seq(error.Messages().ReplaceLineEndings(": ")) + Origin(error).ToSeq());

    private static Option<string> Origin(Error error)
        => from thrown in toSeq(SuperEnumerable.TraverseDepthFirst(error, static held => held.Inner.ToSeq())).Choose(static held => held.Exception).Last
           let frame = toSeq(new StackTrace(thrown, fNeedFileInfo: true).GetFrames())
               .Choose(static frame => Optional(frame.GetMethod()).Map(method => (Frame: frame, Method: method)))
               .Find(static held => Repository(held.Method.Module.Assembly).Exists(url => s_repository.Exists(own => string.Equals(own, url, StringComparison.Ordinal))))
           select string.Join(" at ", Seq(thrown.GetType().FullName ?? thrown.GetType().Name) + frame.Map(static held => string.Join(" in ",
               Seq($"{held.Method.DeclaringType}.{held.Method.Name}")
               + Optional(held.Frame.GetFileName()).Map(file => string.Create(CultureInfo.InvariantCulture, $"{file}:line {held.Frame.GetFileLineNumber()}")).ToSeq())).ToSeq());

    private static Option<string> Repository(Assembly assembly)
        => toSeq(assembly.GetCustomAttributes<AssemblyMetadataAttribute>()).Find(static held => held.Key is "RepositoryUrl").Bind(static held => Optional(held.Value));

    // --- [LOADING]

    private sealed class PlugInContext(Seq<string> references) : AssemblyLoadContext(nameof(PlugInContext)) {
        private static readonly FrozenSet<string> s_shared =
            $"{AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES")}".Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
                .Select(Path.GetFileNameWithoutExtension).OfType<string>().ToFrozenSet(StringComparer.OrdinalIgnoreCase);

        private readonly FrozenDictionary<string, string> _located =
            references.Select(static path => (Name: Path.GetFileNameWithoutExtension(path), Path: path))
                .DistinctBy(static held => held.Name, StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static held => held.Name, static held => held.Path, StringComparer.OrdinalIgnoreCase);

        public (string Code, string Message)[] Run(string plugIn, string rui) {
            Func<string, string, (string Code, string Message)[]> write = Write;
            MethodInfo entry = write.Method;
            return use(IO.lift(() => Default.Resolving += Answered), _ => IO.lift(() => Default.Resolving -= Answered))
                .Map(_ => LoadFromAssemblyPath(entry.Module.Assembly.Location).ManifestModule.ResolveMethod(entry.MetadataToken) switch {
                    MethodInfo run => run.CreateDelegate<Func<string, string, (string Code, string Message)[]>>()(plugIn, rui),
                    _ => [(RuiReason.UnloadableCode, $"{entry.Name} {RuiReason.UnloadableMessage}")],
                })
                .Bracket()
                .Run();

            static (string Code, string Message)[] Write(string plugIn, string rui)
                => IO.lift(() => (FilePath.From(plugIn), FilePath.From(rui)).Apply(static (located, written) => (Located: located, Written: written)).As()
                        .MapFail(error => Fault.Of(RuiReason.Arguments, (PlugIn: plugIn, Rui: rui), inner: error)))
                    .Bind(static paths => RuiDocument.Write(paths.Located, paths.Written))
                    .RunSafe()
                    .Match<(string Code, string Message)[]>(
                        Succ: static _ => [],
                        Fail: static error => [.. error.AsIterable().Map(static leaf => (
                            leaf.Filter<Fault<RuiReason>>().Head is Fault<RuiReason> fault ? fault.Reason.IfNone(RuiReason.Failed).Key : RuiReason.Failed.Key,
                            Described(leaf)))]);
        }

        private Assembly? Answered(AssemblyLoadContext _, AssemblyName assemblyName)
            => assemblyName.Name is { } name && _located.ContainsKey(name) ? LoadFromAssemblyName(assemblyName) : null;

        protected override Assembly? Load(AssemblyName assemblyName)
            => assemblyName.Name is { } name && !s_shared.Contains(name) && _located.TryGetValue(name, out string? path)
                ? File.ReadAllBytes(path) switch {
                    var image when image.AsSpan().IndexOf("ReferenceAssemblyAttribute\0"u8) is >= 0 and var mark
                        => LoadFromStream(new MemoryStream([.. image[..mark], (byte)'_', .. image[(mark + 1)..]])),
                    _ => LoadFromAssemblyPath(path),
                }
                : null;

        protected override nint LoadUnmanagedDll(string unmanagedDllName)
            => references
                .Filter(path => Path.GetFileNameWithoutExtension(path) is var stem
                    && (string.Equals(stem, unmanagedDllName, StringComparison.OrdinalIgnoreCase)
                        || string.Equals(stem, $"lib{unmanagedDllName}", StringComparison.OrdinalIgnoreCase)))
                .Choose(static path => NativeLibrary.TryLoad(path, out nint handle) ? Some(handle) : None)
                .Head
                .IfNone(0);
    }
}
