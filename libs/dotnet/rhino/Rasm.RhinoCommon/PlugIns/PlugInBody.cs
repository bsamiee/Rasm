using System.Collections.Generic;
using System.Reflection;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.PlugIns;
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

public abstract record DocumentFrame {
    internal abstract IO<bool> Filled(RhinoDoc doc, FileWriteOptions options);

    internal abstract IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options);

    internal abstract IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader);
}

public record ArchiveFrame<T>(
    uint TypeCode,
    DictionaryCodec<T> Codec,
    T Default,
    Func<RhinoDoc, FileWriteOptions, IO<T>> Held,
    Func<RhinoDoc, T, IO<Unit>> Restore) : DocumentFrame where T : IEquatable<T> {
    public IO<Unit> Writable(RhinoDoc doc) => Newer(doc).Bind(newer => newer.Traverse(raw => IO.fail<Unit>(Codec.Refusal(raw))).As().Map(unit));

    internal override IO<bool> Filled(RhinoDoc doc, FileWriteOptions options) => Newer(doc).Bind(newer => newer.IsSome ? IO.pure(value: true) : Held(doc, options).Map(held => !held.Equals(Default)));

    internal override IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.Match(
            Some: raw => AttachedData.Write(writer, TypeCode, raw),
            None: () => Held(doc, options).Bind(held => AttachedData.Write(writer, TypeCode, Codec, held))));

    internal override IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader)
        => AttachedData.Read(reader, TypeCode, Codec).Bind(stored => stored switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => Restore(doc, value) >> IO.lift(() => ignore(doc.RuntimeData.Remove(this))),
            Envelope<T, ArchivableDictionary>.Absent => IO.lift(() => ignore(doc.RuntimeData.Remove(this))),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => IO.lift(() => ignore(doc.RuntimeData[this] = raw)),
        });

    private IO<Option<ArchivableDictionary>> Newer(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<ArchivableDictionary>(this)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PlugInBody {

    // --- [STATE]

    private readonly HostMembers _members;
    private readonly PlugInDefinition _definition;
    private readonly Seq<Registration> _registered;

    internal PlugInBody(PlugIn host, Assembly assembly, PlugInDefinition definition, HostMembers members, Seq<Registration> registered) {
        (_members, _definition, _registered) = (members, definition, registered);
        _ = Session.Run(Telemetry.Bind(host, assembly, definition.Instrumentation) >> Licensing.Held(members, definition.License).Scoped(),
            $"{nameof(PlugIn)}.{nameof(Session.Bind)}").ThrowIfFail();
    }

    // --- [IDENTITY]

    public string? LocalPlugInName => _definition.Presentation.Map(static presentation => presentation.Text).ValueUnsafe();

    public object? GetPlugInObject() => _definition.Published.ValueUnsafe();

    public bool AddToHelpMenu => _definition.Help.IsSome || _definition.HelpWindow.IsSome;

    public PlugInLoadTime LoadTime
        => _definition.LoadTime.IfNone(() => (Shared: _definition.Modes.IsSome || !_definition.Themes.IsEmpty, _definition.Views) switch {
            { Shared: true } => PlugInLoadTime.AtStartup,
            { Views: var views } when views.Exists(static view => view is HostView.Panel) => PlugInLoadTime.WhenNeededOrTabbedDockBar,
            { Views: var views } when views.Exists(static view => view is HostView.Page) => PlugInLoadTime.WhenNeededOrOptionsDialog,
            _ => PlugInLoadTime.WhenNeeded,
        });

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
        => Session.Run(options switch {
            { WriteGeometryOnly: false, WriteUserData: true, WriteSelectedObjectsOnly: false, RhinoDoc: { } doc } =>
                _definition.Frames.FoldM(initial: false, (filled, frame) => filled ? IO.pure(value: true) : frame.Filled(doc, options)),
            _ => IO.pure(value: false),
        }, $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Filled)}").IfFail(alternative: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => ignore(Session.Run(_definition.Frames.MapM(frame => frame.Write(doc, archive, options)), $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Write)}"));

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => ignore(Session.Run(
            when(options.OpenMode || options.NewMode, _definition.Frames.MapM(frame => frame.Read(doc, archive)).Map(unit)).As(),
            $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Read)}"));

    // --- [LIFECYCLE]

    public (LoadReturnCode Code, string Message) OnLoad()
        => Session.Run(Telemetry.Realized, nameof(Telemetry.Realized)).Bind(_ =>
            ProcessEnvironment.WithInherited(Session.Activities.Map(static source => source.Name).ToOption(), parent => Session.Run(
                from licensed in _definition.License.Traverse(license => Licensing.Request(_members, license)).As()
                from applied in _definition.Apply(_registered)
                select unit,
                $"{nameof(PlugIn)}.{nameof(OnLoad)}", parent.TraceId != default ? Some(new TraceLink(parent)) : None))).Match(
            Succ: static _ => (LoadReturnCode.Success, ""),
            Fail: static error => Session.Run(Session.Close).Match(
                Succ: _ => error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages()),
                Fail: cleanup => (LoadReturnCode.ErrorShowDialog, (error + cleanup).Messages())));

    public static void OnShutdown() => ignore(Session.Run(Session.Close));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static PlugInBody PlugIn<TDefinition>(PlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, members, registered);
}
