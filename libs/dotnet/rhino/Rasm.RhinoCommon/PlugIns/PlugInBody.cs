using System.Collections.Generic;
using System.Reflection;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HostMembers(
    Func<Command, bool> RegisterCommand,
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
    public IO<Unit> Writable(RhinoDoc doc)
        => Newer(doc).Bind(newer => newer.Traverse(raw => IO.fail<Unit>(Codec.Refusal(raw))).As().Map(unit));

    internal override IO<bool> Filled(RhinoDoc doc, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.IsSome ? IO.pure(value: true) : Held(doc, options).Map(held => !held.Equals(Default)));

    internal override IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.Match(
            Some: raw => AttachedData.Write(writer, TypeCode, raw),
            None: () => Held(doc, options).Bind(held => AttachedData.Write(writer, TypeCode, Codec, held))));

    internal override IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader)
        => AttachedData.Read(reader, TypeCode, Codec).Bind(stored => stored switch {
            StoredRecord<T>.Decoded { Value: var value } => Restore(doc, value) >> IO.lift(() => ignore(doc.RuntimeData.Remove(this))),
            StoredRecord<T>.Absent => IO.lift(() => ignore(doc.RuntimeData.Remove(this))),
            StoredRecord<T>.Newer { Raw: var raw } => IO.lift(() => ignore(doc.RuntimeData[this] = raw)),
        });

    private IO<Option<ArchivableDictionary>> Newer(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<ArchivableDictionary>(this)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PlugInBody {

    // --- [STATE]

    private readonly PlugIn _host;
    private readonly Assembly _assembly;
    private readonly HostMembers _members;
    private readonly ViewCatalog _catalog;
    private readonly Seq<Registration> _registered;

    internal PlugInBody(PlugIn host, Assembly assembly, PlugInDefinition definition, Seq<HostView> kindViews, HostMembers members, Seq<Registration> registered) {
        (_host, _assembly, _members, _catalog, _registered) = (host, assembly, members, new ViewCatalog(definition, definition.Views + kindViews), registered);
        _ = Session.Run(Telemetry.Bind(host, assembly, definition.Instrumentation) >> Licensing.Held(members, definition.License).Scoped(), $"{nameof(PlugIn)}.{nameof(Session.Bind)}")
            .ThrowIfFail();
    }

    // --- [IDENTITY]

    private PlugInDefinition Definition => _catalog.Definition;

    public string? LocalPlugInName => Definition.Presentation.Map(static presentation => presentation.Text).ValueUnsafe();

    public object? GetPlugInObject() => Definition.Published.ValueUnsafe();

    public bool AddToHelpMenu => Definition.Help.IsSome || Definition.HelpWindow.IsSome;

    public PlugInLoadTime LoadTime
        => Definition.LoadTime.IfNone(() => (Shared: Definition.Modes.IsSome || !Definition.Themes.IsEmpty, _catalog.Rows) switch {
            { Shared: true } => PlugInLoadTime.AtStartup,
            { Rows: var rows } when rows.Exists(static view => view is HostView.Panel) => PlugInLoadTime.WhenNeededOrTabbedDockBar,
            { Rows: var rows } when rows.Exists(static view => view is HostView.Page) => PlugInLoadTime.WhenNeededOrOptionsDialog,
            _ => PlugInLoadTime.WhenNeeded,
        });

    public bool DisplayHelp(nint windowHandle)
        => Session.Run(Definition.HelpWindow.Match(
            Some: show => show(windowHandle).Map(true),
            None: () => Definition.Help.Traverse(static topic => topic.Show).As().Map(static help => help.IsSome))).IfFail(alternative: false);

    // --- [PAGES]

    public static void ResetMessageBoxes() => ignore(Session.Run(ViewCatalog.ResetMessageBoxes));

    public static void OptionsDialogPages(ICollection<OptionsDialogPage> pages) => ignore(Session.Run(ViewCatalog.Pages(PageDialog.Options, None, pages)));

    public static void DocumentPropertiesDialogPages(RhinoDoc doc, ICollection<OptionsDialogPage> pages)
        => ignore(Session.Run(ViewCatalog.Pages(PageDialog.DocumentProperties, Some(doc), pages)));

    public static void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => ignore(Session.Run(ViewCatalog.ObjectPages(collection)));

    // --- [DOCUMENTS]

    public bool ShouldCallWriteDocument(FileWriteOptions options)
        => Session.Run(options switch {
            { WriteGeometryOnly: false, WriteUserData: true, WriteSelectedObjectsOnly: false, RhinoDoc: { } doc } =>
                Definition.Frames.FoldM(false, (filled, frame) => filled ? IO.pure(value: true) : frame.Filled(doc, options)),
            _ => IO.pure(value: false),
        }, $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Filled)}").IfFail(alternative: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => ignore(Session.Run(Definition.Frames.MapM(frame => frame.Write(doc, archive, options)), $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Write)}"));

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => ignore(Session.Run(
            when(options.OpenMode || options.NewMode, Definition.Frames.MapM(frame => frame.Read(doc, archive)).Map(unit)).As(),
            $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Read)}"));

    // --- [LIFECYCLE]

    public (LoadReturnCode Code, string Message) OnLoad()
        => Session.Run(Loading, $"{nameof(PlugIn)}.{nameof(OnLoad)}").Match(
            Succ: static _ => (LoadReturnCode.Success, string.Empty),
            Fail: static error => Session.Run(Session.Close).Match(
                Succ: _ => error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, string.Empty) : (LoadReturnCode.ErrorShowDialog, error.Messages()),
                Fail: cleanup => (LoadReturnCode.ErrorShowDialog, (error + cleanup).Messages())));

    private IO<Unit> Loading
        => from realized in Telemetry.Realized
           from licensed in Definition.License.Traverse(license => Licensing.Request(_members, license)).As()
           from dependencies in toSeq(Definition.Dependencies.Distinct()).MapM(static plugIn => InstalledPlugIns.Load(plugIn, new LoadOptions()))
           let body = FilePath.From(_assembly.Location).ToOption()
           from folders in IO.lift(Definition.AssemblyFolders.Traverse(folder => folder.Of(body)).As())
           from searched in IO.lift(() => toSeq(folders.Distinct()).Iter(static folder => AssemblyResolver.AddSearchFolder(folder.To())))
           from registered in Registrations.Register(_host, _assembly, _registered)
           from endpoints in ComputeEndpoint.Register(Definition.Endpoints)
           from views in ViewCatalog.Load(_catalog)
           from toolbars in Definition.Toolbars.Traverse(static file => file.Register).As()
           from effects in EffectList.Following
           from modes in Definition.Modes.Traverse(DisplayModes.Declared).As()
           from themes in when(!Definition.Themes.IsEmpty, RhinoTheme.Following(Definition.Themes)).As()
           let scheme = Scheme.Current
           from schemes in Definition.Schemes(scheme).Applied(scheme, Definition.Toolbars, _assembly)
           from loaded in Definition.Load.MapM(identity).Scoped()
           select unit;

    public static void OnShutdown() => ignore(Session.Run(Session.Close));

    public void CreateCommands()
        => ignore(Session.Run(Products.Each(Definition.Commands.Map((definition, index) =>
            from command in IO.lift(definition.Realized)
            from registered in IO.lift(() => Fault.Unless(_members.RegisterCommand(command), RhinoReason.Declined, definition.EnglishName, index))
            from configured in IO.lift(() => definition.Configured(command))
            select unit))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static PlugInBody PlugIn<TDefinition>(PlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, [], members, registered);
}
