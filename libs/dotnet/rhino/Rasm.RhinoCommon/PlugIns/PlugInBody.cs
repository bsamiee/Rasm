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

    private readonly Ref<Option<Func<Fin<Unit>>>> _stop = Ref(Option<Func<Fin<Unit>>>.None);
    private readonly HostMembers _members;
    private readonly PlugInDefinition _definition;
    private readonly Seq<Registration> _registered;

    internal HostSession Owner { get; }

    internal PlugInBody(PlugIn host, Assembly assembly, PlugInDefinition definition, HostMembers members, Seq<Registration> registered) {
        (_members, _definition, _registered) = (members, definition, registered);
        Owner = Telemetry.Open(host, assembly, definition.Instrumentation, owner =>
            Licensing.Held(owner, members, definition.License)
            >> _stop.Exchange(_ => Some<Func<Fin<Unit>>>(() => owner.Shutdown(Calls.Each(definition.Stopping).Map(unit), $"{nameof(PlugIn)}.{nameof(OnShutdown)}"))).Map(unit)
            >> HostLifecycle.Closing.Subscribe(_ => ignore(Stop()))
            >> HostLifecycle.RegisterShutdownGuard(new ShutdownTrigger(Stop))).ThrowIfFail();
    }

    // --- [IDENTITY]

    public string? LocalPlugInName => _definition.Presentation.Map(static presentation => presentation.Text).ValueUnsafe();

    public object? GetPlugInObject() => _definition.Published.ValueUnsafe();

    public bool AddToHelpMenu => _definition.Help.IsSome || _definition.HelpWindow.IsSome;

    public PlugInLoadTime LoadTime
        => _definition.LoadTime.IfNone(() => _definition switch {
            var host when host.Modes.IsSome || !host.Themes.IsEmpty || !host.Started.IsEmpty || !host.Documents.IsEmpty || !host.Endpoints.IsEmpty => PlugInLoadTime.AtStartup,
            { Views: var views } when views.Exists(static view => view is HostView.Panel) => PlugInLoadTime.WhenNeededOrTabbedDockBar,
            { Views: var views } when views.Exists(static view => view is HostView.Page) => PlugInLoadTime.WhenNeededOrOptionsDialog,
            _ => PlugInLoadTime.WhenNeeded,
        });

    public static void CreateCommands() { }

    public bool IsTextureSupported(RenderTexture texture) => _definition.IsTextureSupported.ForAll(supported => supported(texture));

    public bool DisplayHelp(nint windowHandle)
        => Owner.Run(_definition.HelpWindow.Match(
            Some: show => show(windowHandle).Map(static _ => true),
            None: () => _definition.Help.Traverse(static topic => topic.Show).As().Map(static help => help.IsSome))).IfFail(alternative: false);

    // --- [PAGES]

    public void ResetMessageBoxes() => ignore(Owner.Run(ViewCatalog.ResetMessageBoxes));

    public void OptionsDialogPages(ICollection<OptionsDialogPage> pages) => ignore(Owner.Run(ViewCatalog.Pages(PageDialog.Options, None, pages)));

    public void DocumentPropertiesDialogPages(RhinoDoc doc, ICollection<OptionsDialogPage> pages) => ignore(Owner.Run(ViewCatalog.Pages(PageDialog.DocumentProperties, Some(doc), pages)));

    public void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => ignore(Owner.Run(ViewCatalog.ObjectPages(collection)));

    // --- [DOCUMENTS]

    public bool ShouldCallWriteDocument(FileWriteOptions options)
        => Owner.Run(options.RhinoDoc is { } doc
                ? _definition.Chunks.IsEmpty
                    ? AttachedData.ShouldWrite(doc, options, _definition.Frames)
                    : IO.lift(Owner.Product).Bind(plugInId => DocumentArchive.ShouldWrite(plugInId, doc, options, _definition.Chunks))
                : IO.pure(value: false),
            nameof(ShouldCallWriteDocument)).IfFail(alternative: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => ignore(Owner.Run(
            _definition.Chunks.IsEmpty
                ? AttachedData.Write(doc, archive, options, _definition.Frames)
                : IO.lift(Owner.Product).Bind(plugInId => DocumentArchive.Write(plugInId, doc, archive, options, _definition.Chunks)),
            nameof(WriteDocument)));

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => ignore(Owner.Run(
            _definition.Chunks.IsEmpty
                ? AttachedData.Read(doc, archive, options, _definition.Frames)
                : IO.lift(Owner.Product)
                    .Bind(plugInId => DocumentArchive.Read(plugInId, doc, archive, options, _definition.Chunks))
                    .Bind(static diagnostics => diagnostics.IsEmpty ? unitIO : IO.fail<Unit>(Error.Many(diagnostics.Map(static diagnostic => diagnostic.Cause)))),
            nameof(ReadDocument)));

    // --- [LIFECYCLE]

    public (LoadReturnCode Code, string Message) OnLoad()
        => Owner.Run(Telemetry.Realized, nameof(Telemetry.Realized)).Bind(_ =>
            ProcessEnvironment.WithInherited(Some(Owner.Activities.Name), parent => Owner.Run(
                from licensed in _definition.License.Traverse(license => Licensing.Request(_members, license)).As()
                from applied in _definition.Apply(_registered)
                select unit,
                $"{nameof(PlugIn)}.{nameof(OnLoad)}", parent.TraceId != default ? Some(new TraceLink(parent)) : None))).Match(
            Succ: static _ => (LoadReturnCode.Success, ""),
            Fail: error => Stop().Match(
                Succ: _ => error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages()),
                Fail: cleanup => (LoadReturnCode.ErrorShowDialog, (error + cleanup).Messages())));

    public void OnShutdown() => ignore(Stop());

    private Fin<Unit> Stop()
        => atomic(() => (Held: _stop.Value, Next: _stop.Swap(static _ => None)).Held)
            .Match(Some: static stop => stop(), None: static () => unit);
}

file sealed class ShutdownTrigger(Func<Fin<Unit>> stop) : IDisposable {
    public void Dispose() => ignore(stop());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static PlugInBody PlugIn<TDefinition>(PlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, members, registered);
}
