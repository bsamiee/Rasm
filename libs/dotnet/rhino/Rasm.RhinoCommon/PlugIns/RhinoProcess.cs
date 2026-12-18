using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RhinoStart {
    public Option<FilePath> Model { get; init; }
    public Option<Macro> Script { get; init; }
    public HashMap<string, string> Environment { get; init; }
    public Option<Scheme> Scheme { get; init; }
    public bool Splash { get; init; }
    public bool Hidden { get; init; }
    public bool BatchMode { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoProcess {

    // --- [PROCESSES]

    public static IO<int> Open(RhinoStart start)
        => OperatingSystem.IsMacOS() ? Launched(start)
            : OperatingSystem.IsWindows() ? Started(start)
            : IO.fail<int>(Fault.Of(RhinoReason.Unsupported, Environment.OSVersion.Platform));

    public static IO<Unit> Quit => IO.lift(PlugIn.FlushSettingsSavedQueue) >> IO.lift(static () => RhinoApp.Exit(allowCancel: false));

    private static Fin<Seq<string>> Arguments(RhinoStart start, char prefix)
        => start.Script.Traverse(static script => script.Text).As().Map(script =>
            Conversions.Present(start.BatchMode, $"{prefix}batchmode").ToSeq()
            + Conversions.Present(!start.BatchMode && !start.Splash, $"{prefix}nosplash").ToSeq()
            + script.Map(text => $"{prefix}runscript={text}").ToSeq()
            + start.Scheme.Map(scheme => $"{prefix}scheme={scheme}").ToSeq());

    private static IO<Unit> ConfigureEnvironment(RhinoStart start, IDictionary<string, string?> target)
        => toSeq(start.Environment.AsIterable()).MapM(pair => IO.lift(() => { target[pair.Key] = pair.Value; })).Map(unit)
            >> IO.lift(() => ProcessEnvironment.Inject(target, Session.Activities.Map(static source => source.Name).ToOption()));

    // --- [MACOS]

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
            from bundle in use(Calls.Of(static () => NSUrl.FromFilename(RhinoApp.GetInstallDirectory().FullName)))
            from model in start.Model.Traverse(static path => use(() => NSUrl.FromFilename(path.To()))).As()
            from application in use(IO.liftAsync(() => model.Match(
                Some: url => NSWorkspace.SharedWorkspace.OpenUrlsAsync([url], bundle, configuration),
                None: () => NSWorkspace.SharedWorkspace.OpenApplicationAsync(bundle, configuration))))
            select application.ProcessIdentifier).Bracket();

    // --- [WINDOWS]

    private static IO<int> Started(RhinoStart start)
        => (from arguments in IO.lift(Arguments(start, '/'))
            from information in IO.lift(() => new ProcessStartInfo(Path.Join(RhinoApp.GetExecutableDirectory().FullName, "Rhino.exe"),
                [.. arguments, .. start.Model.Map(static model => model.To()).ToSeq()]) { UseShellExecute = false })
            from minimized in when(start.Hidden, IO.lift(() => ignore(information.WindowStyle = ProcessWindowStyle.Minimized))).As()
            from traced in ConfigureEnvironment(start, information.Environment)
            from process in use(Calls.Of(() => Process.Start(information)))
            select process.Id).Bracket();
}
