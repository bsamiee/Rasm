using System.Collections.Generic;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Telemetry;
using Rhino;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HostMembers(
    Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> GetLicense,
    Func<LicenseBuildType, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> GetLicenseByBuildType,
    Func<bool> ReturnLicense,
    HostMembers.OwnerReader GetLicenseOwner,
    Func<LicenseBuildType, bool, string?, object?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> AskUserForLicense,
    Action<string?, LicenseCapabilities, Guid> SetLicenseCapabilities) {
    public delegate bool OwnerReader(out string owner, out string organization);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PlugInBody {

    // --- [STATE]

    private readonly Atom<(bool Stopped, bool Claimed)> _stopping = Atom((Stopped: false, Claimed: false));
    private readonly HostMembers _members;
    private readonly PlugInDefinition _definition;
    private readonly Seq<Registration> _registered;

    internal PlugInBody(PlugIn host, Assembly assembly, PlugInDefinition definition, HostMembers members, Seq<Registration> registered) {
        (_members, _definition, _registered) = (members, definition, registered);
        _ = Session.Run(
            Telemetry.Bind(host, assembly, definition.Instrumentation)
            >> (Licensing.Held(members, definition.License)
                >> HostLifecycle.Closing.Within(_ => IO.lift(Stop))
                >> HostLifecycle.RdkUnloading.Within(_ => IO.lift(Stop))
                >> IO.lift(() => new ShutdownGuard(Stop)).Bind(HostLifecycle.RegisterShutdownGuard)).Scoped(),
            $"{nameof(PlugIn)}.{nameof(Session.Bind)}").ThrowIfFail();
    }

    // --- [IDENTITY]

    public string? LocalPlugInName => _definition.Presentation.Map(static presentation => presentation.Text).ValueUnsafe();

    public object? GetPlugInObject() => _definition.Published.ValueUnsafe();

    public bool AddToHelpMenu => _definition.Help.IsSome || _definition.HelpWindow.IsSome;

    public PlugInLoadTime LoadTime
        => _definition.LoadTime.IfNone(() => (
                Startup: _definition.Modes.IsSome || !_definition.Themes.IsEmpty || !_definition.Started.IsEmpty || !_definition.Documents.IsEmpty || !_definition.Endpoints.IsEmpty,
                _definition.Views) switch {
                { Startup: true } => PlugInLoadTime.AtStartup,
                { Views: var views } when views.Exists(static view => view is HostView.Panel) => PlugInLoadTime.WhenNeededOrTabbedDockBar,
                { Views: var views } when views.Exists(static view => view is HostView.Page) => PlugInLoadTime.WhenNeededOrOptionsDialog,
                    _ => PlugInLoadTime.WhenNeeded,
                });

    public static void CreateCommands() { }

    public bool IsTextureSupported(RenderTexture texture) => _definition.IsTextureSupported.ForAll(supported => supported(texture));

    public bool DisplayHelp(nint windowHandle)
        => Session.Run(_definition.HelpWindow.Match(
            Some: show => show(windowHandle).Map(static _ => true),
            None: () => _definition.Help.Traverse(static topic => topic.Show).As().Map(static help => help.IsSome))).IfFail(alternative: false);

    // --- [PAGES]

    public static void ResetMessageBoxes() => ignore(Session.Run(ViewCatalog.ResetMessageBoxes));

    public static void OptionsDialogPages(ICollection<OptionsDialogPage> pages) => ignore(Session.Run(ViewCatalog.Pages(PageDialog.Options, None, pages)));

    public static void DocumentPropertiesDialogPages(RhinoDoc doc, ICollection<OptionsDialogPage> pages) => ignore(Session.Run(ViewCatalog.Pages(PageDialog.DocumentProperties, Some(doc), pages)));

    public static void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => ignore(Session.Run(ViewCatalog.ObjectPages(collection)));

    // --- [DOCUMENTS]

    public bool ShouldCallWriteDocument(FileWriteOptions options)
        => Session.Run(options.RhinoDoc is { } doc
                ? _definition.Chunks.IsEmpty
                    ? AttachedData.ShouldWrite(doc, options, _definition.Frames)
                    : IO.lift(static () => Session.Product).Bind(plugInId => DocumentArchive.ShouldWrite(plugInId, doc, options, _definition.Chunks))
                : IO.pure(value: false),
            nameof(ShouldCallWriteDocument)).IfFail(alternative: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => ignore(Session.Run(
            _definition.Chunks.IsEmpty
                ? AttachedData.Write(doc, archive, options, _definition.Frames)
                : IO.lift(static () => Session.Product).Bind(plugInId => DocumentArchive.Write(plugInId, doc, archive, options, _definition.Chunks)),
            nameof(WriteDocument)));

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => ignore(Session.Run(
            _definition.Chunks.IsEmpty
                ? AttachedData.Read(doc, archive, options, _definition.Frames)
                : IO.lift(static () => Session.Product)
                    .Bind(plugInId => DocumentArchive.Read(plugInId, doc, archive, options, _definition.Chunks))
                    .Bind(static diagnostics => diagnostics.IsEmpty ? unitIO : IO.fail<Unit>(Error.Many(diagnostics.Map(static diagnostic => diagnostic.Cause)))),
            nameof(ReadDocument)));

    // --- [LIFECYCLE]

    public (LoadReturnCode Code, string Message) OnLoad()
        => Session.Run(Telemetry.Realized, nameof(Telemetry.Realized)).Bind(_ =>
            ProcessEnvironment.WithInherited(Session.Activities.Map(static source => source.Name).ToOption(), parent => Session.Run(
                from licensed in _definition.License.Traverse(license => Licensing.Request(_members, license)).As()
                from applied in _definition.Apply(_registered)
                select unit,
                $"{nameof(PlugIn)}.{nameof(OnLoad)}", parent.TraceId != default ? Some(new TraceLink(parent)) : None))).Match(
            Succ: static _ => (LoadReturnCode.Success, ""),
            Fail: error => Stop().Match(
                Succ: _ => error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages()),
                Fail: cleanup => (LoadReturnCode.ErrorShowDialog, (error + cleanup).Messages())));

    public void OnShutdown() => ignore(Stop());

    internal Fin<Unit> Stop() {
        if (!_stopping.Swap(static state => state.Stopped ? (true, false) : (true, true)).Claimed)
            return unit;

        Fin<Unit> stopped = _definition.Stopping.IsEmpty
            ? unit
            : Session.Run(Calls.Each(_definition.Stopping).Map(unit), $"{nameof(PlugIn)}.{nameof(OnShutdown)}");
        Fin<Unit> closed = Session.Run(Session.Close);
        return stopped.Match(
            Succ: _ => closed,
            Fail: error => closed.Match(Succ: _ => stopped, Fail: cleanup => error + cleanup));
    }
}

file sealed class ShutdownGuard(Func<Fin<Unit>> stop) : IDisposable {
    public void Dispose() => ignore(stop());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static PlugInBody PlugIn<TDefinition>(PlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, members, registered);
}
