using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SoftReloadStep(string Name, IO<Unit> Refresh);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlugInReload {

    // --- [STATE]

    private static readonly AtomHashMap<string, SoftReloadStep> s_steps = AtomHashMap<string, SoftReloadStep>();
    private static readonly Seq<string> s_complianceFiles = ["RhinoPluginExclude.txt", "RhinoPluginInclude.txt"];
    private static readonly FileExtension s_plugInExtension = FileExtension.Create(".rhp");

    // --- [SOFT]

    public static IO<Unit> RegisterSoft(SoftReloadStep step)
        => (IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(step.Name), RhinoReason.Invalid, step))
            >> Scopes.Released(() => s_steps.SwapKey(step.Name, current => current.Filter(held => !ReferenceEquals(held, step))))
            >> IO.lift(() => s_steps.AddOrUpdate(step.Name, step))).Scoped();

    public static IO<Seq<(string Name, Fin<Unit> Outcome)>> RefreshAssets
        => IO.lift(static () => Seq(new SoftReloadStep(nameof(Icons), Icons.ClearCache))
                + toSeq(Enumerable.OrderBy(s_steps.Values, static step => step.Name, StringComparer.Ordinal)))
            .Bind(static steps => steps.MapM(static step => step.Refresh.Try().runFin.As().Map(outcome => (step.Name, Outcome: outcome))))
            .OnMainThread;

    // --- [RESTART]

    public static IO<Unit> EvictGrasshopperComplianceCache(FilePath rhpPath)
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

    public static IO<Unit> DevRestart(Seq<FolderPath> packageDirs, Option<IO<Unit>> beforeQuit = default, Option<RhinoStart> start = default)
        => from discovered in packageDirs.MapM(static folder => folder.Files([s_plugInExtension], SearchOption.AllDirectories))
           from evicted in toSeq(discovered.Flatten().Distinct()).IterM(EvictGrasshopperComplianceCache)
           from saved in beforeQuit.IfNone(unitIO)
           let initial = start.IfNone(static () => new RhinoStart())
           let configured = initial with { PackageDirectories = toSeq((initial.PackageDirectories + packageDirs).Distinct()).Strict() }
           from restarted in RhinoProcess.Restart(configured)
           select unit;
}
