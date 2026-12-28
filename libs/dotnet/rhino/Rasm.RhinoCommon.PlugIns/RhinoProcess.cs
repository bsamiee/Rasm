using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Reflection.Metadata;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

[assembly: MetadataUpdateHandler(typeof(RhinoProcess))]

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RhinoStart {
    public Seq<FilePath> Models { get; init; }
    public Option<Macro> Script { get; init; }
    public HashMap<string, string> Environment { get; init; }
    public Option<Scheme> Scheme { get; init; }
    public Option<FolderPath> AppBundle { get; init; }
    public Seq<FolderPath> PackageDirectories { get; init; }
    public Option<FolderPath> ProfileDirectory { get; init; }
    public bool Splash { get; init; }
    public bool Hidden { get; init; }
    public bool BatchMode { get; init; }
}

file sealed class ProcessEnd(Action<Unit> ended) : IDisposable {
    public void Dispose() => ended(unit);
}

public sealed record RhinoProcess(Version Version, int ExeVersion, int SdkVersion, bool IsHeadless, bool IsBatchMode, bool IsUnattended) {
    private const string PackageDirectoriesVariable = "RHINO_PACKAGE_DIRS";
    private static readonly Atom<bool> s_initialized = Atom(value: false);
    private static readonly AtomHashMap<string, IO<Unit>> s_reloads = AtomHashMap<string, IO<Unit>>();

    public static IO<Option<RhinoProcess>> Current
        => IO.lift(static () => HostUtils.RunningInRhino
            ? Some(new RhinoProcess(RhinoApp.Version, RhinoApp.ExeVersion, RhinoApp.SdkVersion, RhinoApp.IsRunningHeadless, RhinoApp.IsRunningBatchMode, RhinoApp.IsRunningUnattended))
            : None);

    // --- [LIFETIME]

    [Description("Raised when Rhino closes, and again when its process ends")]
    public static HostEvent<Unit> Ending { get; } = new(nameof(Ending), static deliver => ApplicationEvents.Closing.Subscribe(deliver)
        >> IO.lift(() => HostUtils.RegisterStaticIDisposable(new ProcessEnd(deliver))));

    [Description("Fails as canceled when nobody is there to answer")]
    public static IO<Unit> Interactive => IO.lift(static () => RhinoApp.IsRunningUnattended ? Fin.Fail<Unit>(Errors.Cancelled) : unit);

    public static IO<Unit> WhenInitialized(IO<Unit> work)
        => IO.lift(static () => RhinoApp.IsRunningUnattended || s_initialized.Value || RhinoDoc.OpenDocuments(includeHeadless: false).Length > 0)
            .Bind(ready => ready ? work : ApplicationEvents.Initialized.Within(_ => s_initialized.SwapIO(static _ => true).Map(unit) >> work, Delivery.Posted))
            .Scoped()
            .OnMainThread;

    // --- [HOT_RELOAD]

    [Description("Runs each time .NET replaces code in the running Rhino, as `dotnet watch` and editors do, until the session ends. A later update of the same name takes its place")]
    public static IO<Unit> OnHotReload(string name, IO<Unit> update)
        => (IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, nameof(OnHotReload)))
            >> Scopes.Released(() => s_reloads.SwapKey(name, current => current.Filter(held => !ReferenceEquals(held, update))))
            >> IO.lift(() => s_reloads.AddOrUpdate(name, update))).Scoped();

    public static IO<Seq<(string Name, Fin<Unit> Outcome)>> HotReload
        => IO.lift(static () => (Name: nameof(Icons), Update: Icons.ClearCache).Cons(toSeq(
                Enumerable.OrderBy(s_reloads.ToHashMap().AsIterable(), static row => row.Key, StringComparer.Ordinal)
                    .Select(static row => (Name: row.Key, Update: row.Value)))))
            .Bind(static updates => updates.MapM(static row => row.Update.Try().runFin.As().Map(outcome => (row.Name, Outcome: outcome))))
            .OnMainThread;

    internal static void UpdateApplication(Type[]? types)
        => ignore(Session.Run(HotReload).Map(static rows => rows.Iter(static row => ignore(row.Outcome.IfFail(static error => Session.Failed(error))))
            .Return(Session.Current.Iter(static owner => SessionLogger.Told(owner, "Code replaced while Rhino runs")))));

    // --- [PROCESSES]

    public static IO<int> Open(RhinoStart start)
        => OperatingSystem.IsMacOS() ? Launched(start)
            : OperatingSystem.IsWindows() ? Started(start)
            : IO.fail<int>(Fault.Of(RhinoReason.Unsupported, Environment.OSVersion.Platform));

    public static IO<Unit> Quit
        => (IO.lift(PlugIn.FlushSettingsSavedQueue) >> IO.lift(static () => RhinoApp.Exit(allowCancel: false))).OnMainThread;

    [Description("Quits Rhino, which asks about unsaved changes, and opens it again with the changed packages once this process has let go of its files. The files open now open again unless others are stated")]
    public static IO<Unit> Restart(RhinoStart start)
        => (from open in IO.lift(() => start.Models.IsEmpty
                ? Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: false)).Choose(static doc => doc.SavedFile).Strict()
                : start.Models)
            from launch in Relaunch(start with { Models = open })
            from armed in IO.lift(() => HostUtils.RegisterStaticIDisposable(new ProcessEnd(_ => ignore(Try.lift(() => Process.Start(launch)).Run()))))
            from told in IO.lift(() => Session.Current.Iter(owner => SessionLogger.Told(owner, $"Restarting Rhino with {string.Join(", ", open)}")))
            from quit in Quit
            select unit).OnMainThread;

    private static IO<ProcessStartInfo> Relaunch(RhinoStart start)
        => OperatingSystem.IsWindows()
            ? Executable(start)
            : from supported in IO.lift(Fault.Unless(OperatingSystem.IsMacOS(), RhinoReason.Unsupported, Environment.OSVersion.Platform))
              from prepared in Prepared(start)
              select new ProcessStartInfo("/usr/bin/open", [
                  "-n", .. Conversions.Present(start.Hidden, "-gj").ToSeq(), "-a", prepared.Bundle,
                  .. prepared.Variables.SelectMany(static IEnumerable<string> (pair) => ["--env", $"{pair.Key}={pair.Value}"]),
                  .. start.Models.Map(static model => model.To()), "--args", .. prepared.Arguments,
              ]) { UseShellExecute = false };

    private static Fin<Seq<string>> Arguments(RhinoStart start, char prefix)
        => start.Script.Traverse(static script => script.Text).As().Map(script =>
            Conversions.Present(start.BatchMode, $"{prefix}batchmode").ToSeq()
            + Conversions.Present(!start.BatchMode && !start.Splash, $"{prefix}nosplash").ToSeq()
            + script.Map(text => $"{prefix}runscript={text}").ToSeq()
            + start.Scheme.Map(scheme => $"{prefix}scheme={scheme}").ToSeq());

    private static IO<Unit> ConfigureEnvironment(RhinoStart start, IDictionary<string, string?> target)
        => IO.lift(() => {
            Seq<(string Name, string Value)> profile = start.ProfileDirectory.Match(
                Some: static folder => {
                    string location = Directory.CreateDirectory(folder.To()).FullName;
                    return OperatingSystem.IsMacOS()
                        ? Seq((Name: "HOME", Value: location), (Name: "CFFIXED_USER_HOME", Value: location))
                        : Seq(
                            (Name: "USERPROFILE", Value: location),
                            (Name: "APPDATA", Value: Directory.CreateDirectory(Path.Join(location, "AppData", "Roaming")).FullName),
                            (Name: "LOCALAPPDATA", Value: Directory.CreateDirectory(Path.Join(location, "AppData", "Local")).FullName));
                },
                None: static () => Seq<(string Name, string Value)>());
            Option<string> inheritedPackages = start.Environment.Find(PackageDirectoriesVariable)
                || (target.TryGetValue(PackageDirectoriesVariable, out string? existing) ? Conversions.Present(existing) : None)
                || Conversions.Present(Environment.GetEnvironmentVariable(PackageDirectoriesVariable));
            Option<(string Name, string Value)> packages = Conversions.Present(!start.PackageDirectories.IsEmpty, start.PackageDirectories).Map(directories => (
                Name: PackageDirectoriesVariable,
                Value: string.Join(';', inheritedPackages
                    .Map(static value => value.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                    .IfNone([])
                    .Union(directories.Map(static folder => folder.To()),
                        OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal))));
            foreach ((string name, string value) in profile + toSeq(start.Environment.AsIterable()).Map(static pair => (Name: pair.Key, pair.Value)) + packages.ToSeq())
                target[name] = value;

            return TraceEnvironment.Inject(target, Session.Activities.Map(static source => source.Name).ToOption());
        });

    // --- [PLATFORMS]

    private static IO<(string Bundle, Seq<string> Arguments, KeyValuePair<string, string?>[] Variables)> Prepared(RhinoStart start)
        => from supported in IO.lift(Fault.Unless(start.Scheme.IsNone, RhinoReason.Unsupported, start.Scheme))
           from arguments in IO.lift(Arguments(start, '-'))
           from variables in IO.lift(static () => new Dictionary<string, string?>(StringComparer.Ordinal))
           from traced in ConfigureEnvironment(start, variables)
           from bundle in IO.lift(() => start.AppBundle.Map(static folder => folder.To()).IfNone(static () => RhinoApp.GetInstallDirectory().FullName))
           from available in IO.lift(() => Fault.Unless(Directory.Exists(bundle), RhinoReason.Missing, bundle))
           select (bundle, arguments, variables.Where(static pair => pair.Value is not null).ToArray());

    [SupportedOSPlatform("macos")]
    private static IO<int> Launched(RhinoStart start)
        => (from prepared in Prepared(start)
            from environment in use(() => NSDictionary<NSString, NSString>.FromObjectsAndKeys(
                [.. prepared.Variables.Select(static pair => pair.Value)], [.. prepared.Variables.Select(static pair => pair.Key)]))
            from configuration in use(static () => NSWorkspaceOpenConfiguration.Create())
            from configured in IO.lift(() => ignore((configuration.CreatesNewApplicationInstance, configuration.Activates, configuration.Hides, configuration.Arguments, configuration.Environment)
                = (true, false, start.Hidden, [.. prepared.Arguments], environment)))
            from bundle in use(Calls.Of(() => NSUrl.FromFilename(prepared.Bundle)))
            from models in start.Models.MapM(static path => use(() => NSUrl.FromFilename(path.To())))
            from application in use(IO.liftAsync(() => models.IsEmpty
                ? NSWorkspace.SharedWorkspace.OpenApplicationAsync(bundle, configuration)
                : NSWorkspace.SharedWorkspace.OpenUrlsAsync([.. models], bundle, configuration)))
            select application.ProcessIdentifier).Bracket();

    [SupportedOSPlatform("windows")]
    private static IO<int> Started(RhinoStart start)
        => Executable(start).Bind(static information => use(Calls.Of(() => Process.Start(information))).Map(static process => process.Id).Bracket());

    [SupportedOSPlatform("windows")]
    private static IO<ProcessStartInfo> Executable(RhinoStart start)
        => from arguments in IO.lift(Arguments(start, '/'))
           from executable in IO.lift(() => Path.Join(start.AppBundle.Map(static folder => folder.To()).IfNone(static () => RhinoApp.GetExecutableDirectory().FullName), "Rhino.exe"))
           from available in IO.lift(() => Fault.Unless(File.Exists(executable), RhinoReason.Missing, executable))
           from information in IO.lift(() => new ProcessStartInfo(executable, [.. arguments, .. start.Models.Map(static model => model.To())]) {
               UseShellExecute = false,
               WindowStyle = start.Hidden ? ProcessWindowStyle.Minimized : ProcessWindowStyle.Normal,
           })
           from traced in ConfigureEnvironment(start, information.Environment)
           select information;
}
