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
public sealed partial class HostFeature {
    public static readonly HostFeature Internet = new(static () => RhinoApp.IsInternetAccessAllowed);
    public static readonly HostFeature AiTools = new(static () => RhinoApp.IsRhinoAIToolsAllowed);
    public static readonly HostFeature Mcp = new(static () => RhinoApp.IsRhinoMCPAllowed);

    [UseDelegateFromConstructor]
    internal partial bool Allowed();
}

public sealed record HostState(RunKind Kind, bool SafeMode, bool Skinned, LanguageExt.HashSet<HostFeature> Permitted) {
    public static IO<HostState> Current
        => IO.lift(static () => new HostState(
            RunKind.Items.First(static kind => kind.Holds()),
            RhinoApp.IsSafeModeEnabled,
            RhinoApp.IsSkinned,
            toHashSet(HostFeature.Items.Where(static feature => feature.Allowed()))));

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
        => from variables in IO.lift(() => new Dictionary<string, string?>(start.Environment.AsIterable().Select(static pair => KeyValuePair.Create(pair.Key, (string?)pair.Value)), StringComparer.Ordinal))
           from traced in IO.lift(() => ProcessEnvironment.Inject(variables, Session.Activities.Map(static source => source.Name).ToOption()))
           from opened in OperatingSystem.IsMacOS() ? Launched(start, variables) : Started(start, variables)
           select opened;

    public static IO<Unit> Quit => IO.lift(PlugIn.FlushSettingsSavedQueue) >> IO.lift(static () => RhinoApp.Exit(allowCancel: false));

    // --- [MACOS]

    [SupportedOSPlatform("macos")]
    private static IO<int> Launched(RhinoStart start, Dictionary<string, string?> variables)
        => start.Scheme.Match(
            Some: scheme => IO.fail<int>(Fault.Of(RhinoReason.Unsupported, scheme)),
            None: () => (from arguments in IO.lift(Arguments(start, "-"))
                         from configuration in use(() => NSWorkspaceOpenConfiguration.Create())
                         let set = toSeq(variables).Choose(static pair => Optional(pair.Value).Map(value => (Key: new NSString(pair.Key), Value: new NSString(value)))).Strict()
                         from configured in IO.lift(() => ignore((configuration.CreatesNewApplicationInstance, configuration.Activates, configuration.Arguments, configuration.Environment) = (
                             true,
                             false,
                             [.. arguments],
                             new NSDictionary<NSString, NSString>([.. set.Map(static row => row.Key)], [.. set.Map(static row => row.Value)]))))
                         from application in IO.liftAsync(() => start.Model.Match(
                             Some: model => NSWorkspace.SharedWorkspace.OpenUrlsAsync([NSUrl.FromFilename(model.To())], NSBundle.MainBundle.BundleUrl, configuration),
                             None: () => NSWorkspace.SharedWorkspace.OpenApplicationAsync(NSBundle.MainBundle.BundleUrl, configuration)))
                         select application.ProcessIdentifier).Bracket());

    // --- [WINDOWS]

    private static IO<int> Started(RhinoStart start, Dictionary<string, string?> variables)
        => (from executable in IO.lift(static () => Conversions.Required(Environment.ProcessPath))
            from arguments in IO.lift(Arguments(start, "/"))
            from information in IO.lift(() => new ProcessStartInfo(executable, [.. arguments, .. start.Model.Map(static model => model.To()).ToSeq()]) { UseShellExecute = false })
            from environment in IO.lift(() => toSeq(variables).Iter(variable => information.Environment[variable.Key] = variable.Value))
            from process in use(Products.Of(() => Process.Start(information)))
            select process.Id).Bracket();

    // --- [ARGUMENTS]

    private static Fin<Seq<string>> Arguments(RhinoStart start, string mark)
        => start.Script.Traverse(static script => script.Text).As().Map(Seq<string> (script) => [
            .. start.Splash ? [] : Seq($"{mark}nosplash"),
            .. script.Map(text => $"{mark}runscript={text}").ToSeq(),
            .. start.Scheme.Map(scheme => $"{mark}scheme={scheme}").ToSeq(),
        ]);
}
