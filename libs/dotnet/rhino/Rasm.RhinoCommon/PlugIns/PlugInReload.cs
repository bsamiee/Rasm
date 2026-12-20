using System.Text;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ReloadTier {
    public sealed record Restart : ReloadTier;

    public sealed record SoftAssets : ReloadTier;
}

public sealed record SoftReloadStep(string Name, IO<Unit> Refresh);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlugInReload {

    // --- [STATE]

    private static readonly AtomHashMap<string, SoftReloadStep> s_steps = AtomHashMap<string, SoftReloadStep>();
    private static readonly Seq<string> s_complianceFiles = ["RhinoPluginExclude.txt", "RhinoPluginInclude.txt"];
    private static readonly FileExtension s_plugInExtension = FileExtension.Create(".rhp");

    // --- [SOFT]

    public static IO<Unit> RegisterSoft(SoftReloadStep step)
        => IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(step.Name), RhinoReason.Invalid, step))
            .Bind(_ => Scopes.Acquired(
                IO.lift(() => {
                    s_steps.AddOrUpdate(step.Name, step);
                    return new object();
                }),
                _ => IO.lift(() => {
                    s_steps.SwapKey(step.Name, current => current.Filter(held => !ReferenceEquals(held, step)));
                })))
            .Map(unit)
            .Scoped();

    public static IO<Seq<(string Name, Fin<Unit> Outcome)>> RefreshAssets
        => IO.lift(static () => Seq(new SoftReloadStep(nameof(Icons), Icons.ClearCache))
                + toSeq(Enumerable.OrderBy(s_steps.Values, static step => step.Name, StringComparer.Ordinal)))
            .Bind(static steps => steps.MapM(static step => step.Refresh.Try().runFin.As().Map(outcome => (step.Name, Outcome: outcome))))
            .OnMainThread;

    // --- [RESTART]

    public static IO<Unit> EvictGrasshopperComplianceCache(FilePath rhpPath)
        => IO.lift(() => {
            string settings = OperatingSystem.IsMacOS()
                ? Path.Join(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Library", "Application Support", "Grasshopper2", "Settings")
                : Path.Join(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Grasshopper2", "Settings");
            string target = rhpPath.To();
            string prefix = $"{target} (";
            UTF8Encoding encoding = new(encoderShouldEmitUTF8Identifier: false);
            s_complianceFiles.Iter(fileName => {
                string listPath = Path.Join(settings, fileName);
                if (!File.Exists(listPath))
                    return;

                string[] lines = File.ReadAllLines(listPath);
                string[] kept = [.. lines.Where(line => !line.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))];
                if (kept.Length != lines.Length)
                    File.WriteAllLines(listPath, kept, encoding);
            });
            if (File.Exists(target))
                File.SetLastWriteTimeUtc(target, File.GetLastWriteTimeUtc(target).AddSeconds(1));
        });

    public static IO<Unit> DevRestart(Seq<FolderPath> packageDirs, Option<IO<Unit>> beforeQuit = default, Option<RhinoStart> start = default)
        => from discovered in packageDirs.MapM(static folder => folder.Files([s_plugInExtension], SearchOption.AllDirectories))
           from evicted in toSeq(discovered.Flatten().Distinct()).IterM(EvictGrasshopperComplianceCache)
           from saved in beforeQuit.IfNone(unitIO)
           let initial = start.IfNone(static () => new RhinoStart())
           let configured = initial with { PackageDirectories = toSeq((initial.PackageDirectories + packageDirs).Distinct()).Strict() }
           from restarted in RhinoProcess.Restart(configured)
           select unit;
}
