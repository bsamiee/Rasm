using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Files;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RhinoStart {
    public Option<FilePath> Model { get; init; }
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
            .Bind(ready => ready ? work : ApplicationEvents.Initialized.Within(_ => s_initialized.SwapIO(static _ => true) >> work, Delivery.Posted))
            .Scoped()
            .OnMainThread;

    // --- [PROCESSES]

    public static IO<int> Open(RhinoStart start)
        => OperatingSystem.IsMacOS() ? Launched(start)
            : OperatingSystem.IsWindows() ? Started(start)
            : IO.fail<int>(Fault.Of(RhinoReason.Unsupported, Environment.OSVersion.Platform));

    public static IO<Unit> Quit
        => (IO.lift(PlugIn.FlushSettingsSavedQueue) >> IO.lift(static () => RhinoApp.Exit(allowCancel: false))).OnMainThread;

    public static IO<int> Restart(RhinoStart start)
        => Open(start).Bind(static pid => Quit.Map(_ => pid));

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

    [SupportedOSPlatform("macos")]
    private static IO<int> Launched(RhinoStart start)
        => (from supported in IO.lift(Fault.Unless(start.Scheme.IsNone, RhinoReason.Unsupported, start.Scheme))
            from arguments in IO.lift(Arguments(start, '-'))
            from variables in IO.lift(static () => new Dictionary<string, string?>(StringComparer.Ordinal))
            from traced in ConfigureEnvironment(start, variables)
            let present = variables.Where(static pair => pair.Value is not null).ToArray()
            from environment in use(() => NSDictionary<NSString, NSString>.FromObjectsAndKeys(
                [.. present.Select(static pair => pair.Value)], [.. present.Select(static pair => pair.Key)]))
            from configuration in use(static () => NSWorkspaceOpenConfiguration.Create())
            from configured in IO.lift(() => ignore((configuration.CreatesNewApplicationInstance, configuration.Activates, configuration.Hides, configuration.Arguments, configuration.Environment)
                = (true, false, start.Hidden, [.. arguments], environment)))
            from bundlePath in IO.lift(() => start.AppBundle.Map(static folder => folder.To()).IfNone(static () => RhinoApp.GetInstallDirectory().FullName))
            from available in IO.lift(() => Fault.Unless(Directory.Exists(bundlePath), RhinoReason.Missing, bundlePath))
            from bundle in use(Calls.Of(() => NSUrl.FromFilename(bundlePath)))
            from model in start.Model.Traverse(static path => use(() => NSUrl.FromFilename(path.To()))).As()
            from application in use(IO.liftAsync(() => model.Match(
                Some: url => NSWorkspace.SharedWorkspace.OpenUrlsAsync([url], bundle, configuration),
                None: () => NSWorkspace.SharedWorkspace.OpenApplicationAsync(bundle, configuration))))
            select application.ProcessIdentifier).Bracket();

    [SupportedOSPlatform("windows")]
    private static IO<int> Started(RhinoStart start)
        => (from arguments in IO.lift(Arguments(start, '/'))
            from executable in IO.lift(() => Path.Join(start.AppBundle.Map(static folder => folder.To()).IfNone(static () => RhinoApp.GetExecutableDirectory().FullName), "Rhino.exe"))
            from available in IO.lift(() => Fault.Unless(File.Exists(executable), RhinoReason.Missing, executable))
            from information in IO.lift(() => new ProcessStartInfo(executable,
                [.. arguments, .. start.Model.Map(static model => model.To()).ToSeq()]) {
                UseShellExecute = false,
                WindowStyle = start.Hidden ? ProcessWindowStyle.Minimized : ProcessWindowStyle.Normal,
            })
            from traced in ConfigureEnvironment(start, information.Environment)
            from process in use(Calls.Of(() => Process.Start(information)))
            select process.Id).Bracket();
}
