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
using Rhino;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RunKind {
    public static readonly RunKind Batch = new(static () => RhinoApp.IsRunningBatchMode);
    public static readonly RunKind Headless = new(static () => RhinoApp.IsRunningHeadless);
    public static readonly RunKind Automated = new(static () => RhinoApp.IsRunningAutomated);
    public static readonly RunKind Interactive = new(static () => true);

    [UseDelegateFromConstructor]
    internal partial bool Holds();
}

[SmartEnum]
public sealed partial class HostPermission {
    public static readonly HostPermission Internet = new(static () => RhinoApp.IsInternetAccessAllowed);
    public static readonly HostPermission AiTools = new(static () => RhinoApp.IsRhinoAIToolsAllowed);
    public static readonly HostPermission Mcp = new(static () => RhinoApp.IsRhinoMCPAllowed);

    [UseDelegateFromConstructor]
    internal partial bool Allowed();
}

public sealed record HostState(RunKind Kind, bool SafeMode, bool Skinned, HashSet<HostPermission> Permitted) {
    public static IO<HostState> Current
        => IO.lift(static () => new HostState(
            RunKind.Items.First(static kind => kind.Holds()),
            RhinoApp.IsSafeModeEnabled,
            RhinoApp.IsSkinned,
            toHashSet(HostPermission.Items.Where(static permission => permission.Allowed()))));

    public bool Unattended => Kind == RunKind.Headless || Kind == RunKind.Batch;
}

public sealed record RhinoStart {
    public Option<FilePath> Model { get; init; }
    public Option<Macro> Script { get; init; }
    public HashMap<string, string> Environment { get; init; }
    public Option<Scheme> Scheme { get; init; }
    public bool Splash { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoProcess {

    // --- [PROCESSES]

    public static IO<int> Open(RhinoStart start)
        => from variables in IO.lift(() => new Dictionary<string, string?>(start.Environment.AsEnumerable().Select(static pair => KeyValuePair.Create(pair.Key, (string?)pair.Value)), StringComparer.Ordinal))
           from traced in IO.lift(() => ProcessEnvironment.Inject(variables, Session.Activities.Map(static source => source.Name).ToOption()))
           from opened in OperatingSystem.IsMacOS() ? Launched(start, variables) : Started(start, variables)
           select opened;

    public static IO<Unit> Quit => IO.lift(PlugIn.FlushSettingsSavedQueue) >> IO.lift(static () => RhinoApp.Exit(allowCancel: false));

    // --- [MACOS]

    [SupportedOSPlatform("macos")]
    private static IO<int> Launched(RhinoStart start, Dictionary<string, string?> variables)
        => start.Scheme.Match(
            Some: scheme => IO.fail<int>(Fault.Of(RhinoReason.Unsupported, scheme)),
            None: () => (from configuration in use(() => NSWorkspaceOpenConfiguration.Create())
                         from configured in IO.lift(() => ignore((configuration.CreatesNewApplicationInstance, configuration.Activates, configuration.Arguments, configuration.Environment) = (
                             true,
                             false,
                             [.. Arguments(start, "-")],
                             new NSDictionary<NSString, NSString>([.. variables.Keys.Select(static key => new NSString(key))], [.. variables.Values.Select(static value => new NSString(value ?? ""))]))))
                         from application in IO.liftAsync(() => start.Model.Match(
                             Some: model => NSWorkspace.SharedWorkspace.OpenUrlsAsync([NSUrl.FromFilename(model.To())], NSBundle.MainBundle.BundleUrl, configuration),
                             None: () => NSWorkspace.SharedWorkspace.OpenApplicationAsync(NSBundle.MainBundle.BundleUrl, configuration)))
                         select application.ProcessIdentifier).Bracket());

    // --- [WINDOWS]

    private static IO<int> Started(RhinoStart start, Dictionary<string, string?> variables)
        => (from executable in IO.lift(static () => Conversions.Required(Environment.ProcessPath))
            from information in IO.lift(() => new ProcessStartInfo(executable, [.. Arguments(start, "/"), .. start.Model.Map(static model => model.To()).ToSeq()]) { UseShellExecute = false })
            from environment in IO.lift(() => variables.AsEnumerable().Iter(variable => information.Environment[variable.Key] = variable.Value))
            from process in use(Products.Of(() => Process.Start(information)))
            select process.Id).Bracket();

    // --- [ARGUMENTS]

    private static Seq<string> Arguments(RhinoStart start, string mark)
        => [
            .. start.Splash ? [] : Seq($"{mark}nosplash"),
            .. start.Script.Map(script => $"{mark}runscript={script.Text}").ToSeq(),
            .. start.Scheme.Map(scheme => $"{mark}scheme={scheme}").ToSeq(),
        ];
}
