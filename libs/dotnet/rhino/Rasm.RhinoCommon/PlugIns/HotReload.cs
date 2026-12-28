using System.Reflection.Metadata;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;

[assembly: MetadataUpdateHandler(typeof(HotReload))]

namespace Rasm.RhinoCommon.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HotReload {
    private static readonly AtomHashMap<string, IO<Unit>> s_updates = AtomHashMap<string, IO<Unit>>();
    private static readonly Seq<string> s_complianceFiles = ["RhinoPluginExclude.txt", "RhinoPluginInclude.txt"];
    private static readonly FileExtension s_plugInExtension = FileExtension.Create(".rhp");

    // --- [UPDATES]

    public static IO<Unit> OnUpdate(string name, IO<Unit> update)
        => (IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, nameof(OnUpdate)))
            >> Scopes.Released(() => s_updates.SwapKey(name, current => current.Filter(held => !ReferenceEquals(held, update))))
            >> IO.lift(() => s_updates.AddOrUpdate(name, update))).Scoped();

    public static IO<Seq<(string Name, Fin<Unit> Outcome)>> Update
        => IO.lift(static () => (Name: nameof(Icons), Update: Icons.ClearCache).Cons(toSeq(s_updates.ToHashMap().AsIterable()
                .Select(static row => (Name: row.Key, Update: row.Value)).OrderBy(static row => row.Name, StringComparer.Ordinal))))
            .Bind(static updates => updates.MapM(static row => row.Update.Try().runFin.As().Map(outcome => (row.Name, Outcome: outcome))))
            .OnMainThread;

    internal static void UpdateApplication(Type[]? types)
        => ignore(Session.Run(Update).Map(static rows => rows.Iter(static row => row.Outcome.IfFail(static error => Session.Failed(error)))));

    // --- [RESTART]

    private static IO<Unit> EvictGrasshopperComplianceCache(FilePath rhpPath)
        => IO.lift(() => {
            string profile = OperatingSystem.IsMacOS()
                ? Path.Join(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Library", "Application Support")
                : Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            string target = rhpPath.To();
            return s_complianceFiles.Map(name => Path.Join(profile, "Grasshopper2", "Settings", name)).Filter(File.Exists)
                .IterM(path => IO.lift(() => File.ReadAllLines(path)).Bind(lines => {
                    string[] kept = [.. lines.Where(line => !line.StartsWith($"{target} (", StringComparison.OrdinalIgnoreCase))];
                    return when(kept.Length != lines.Length, IO.lift(() => File.WriteAllLines(path, kept))).As();
                }))
                >> when(File.Exists(target), IO.lift(() => File.SetLastWriteTimeUtc(target, File.GetLastWriteTimeUtc(target).AddSeconds(1)))).As();
        }).Flatten();

    public static IO<Unit> Restart(Seq<FolderPath> packageDirs, Option<IO<Unit>> beforeQuit = default, Option<RhinoStart> start = default)
        => from discovered in packageDirs.MapM(static folder => folder.Files([s_plugInExtension], SearchOption.AllDirectories))
           from evicted in toSeq(discovered.Flatten().Distinct()).IterM(EvictGrasshopperComplianceCache)
           from saved in beforeQuit.IfNone(unitIO)
           let initial = start.IfNone(static () => new RhinoStart())
           let configured = initial with { PackageDirectories = toSeq((initial.PackageDirectories + packageDirs).Distinct()).Strict() }
           from restarted in RhinoProcess.Restart(configured)
           select unit;
}
