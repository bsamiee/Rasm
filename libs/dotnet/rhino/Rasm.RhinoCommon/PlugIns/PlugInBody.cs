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
        => Newer(doc).Bind(newer => newer.Map(Codec.Refusal).Match(Some: static refusal => IO.fail<Unit>(refusal), None: static () => IO.pure(unit)));

    internal override IO<bool> Filled(RhinoDoc doc, FileWriteOptions options)
        => Newer(doc).Bind(newer => iff(newer.IsSome, IO.pure(value: true), Held(doc, options).Map(held => !held.Equals(Default))).As());

    internal override IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.Match(
            Some: raw => AttachedData.Write(writer, TypeCode, raw),
            None: () => Held(doc, options).Bind(held => AttachedData.Write(writer, TypeCode, Codec, held))));

    internal override IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader)
        => from cleared in IO.lift(() => ignore(doc.RuntimeData.Remove(this)))
           from stored in AttachedData.Read(reader, TypeCode, Codec)
           from restored in stored switch {
               StoredRecord<T>.Decoded { Value: var value } => Restore(doc, value),
               StoredRecord<T>.Absent => IO.pure(unit),
               StoredRecord<T>.Newer { Raw: var raw } => IO.lift(() => ignore(doc.RuntimeData[this] = raw)),
           }
           select restored;

    private IO<Option<ArchivableDictionary>> Newer(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<ArchivableDictionary>(this)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PlugInBody {

    // --- [STATE]

    private readonly PlugIn _host;
    private readonly Assembly _assembly;
    private readonly PlugInDefinition _definition;
    private readonly HostMembers _members;
    private readonly ViewCatalog _catalog;
    private readonly Seq<Registration> _registered;

    internal PlugInBody(PlugIn host, Assembly assembly, PlugInDefinition definition, Seq<HostView> kindViews, HostMembers members, Seq<Registration> registered) {
        (_host, _assembly, _definition, _members, _catalog, _registered) = (host, assembly, definition, members, new ViewCatalog(definition, definition.Views + kindViews), registered);
        _ = Session.Run(Telemetry.Bind(host, assembly, definition.Instrumentation) >> Licensing.Held(members, definition.License).Scoped(), $"{nameof(PlugIn)}.{nameof(Session.Bind)}")
            .ThrowIfFail();
    }

    // --- [IDENTITY]

    public string? LocalPlugInName => _definition.Presentation.Map(static presentation => presentation.Text).ValueUnsafe();

    public object? GetPlugInObject() => _definition.Published.ValueUnsafe();

    public bool AddToHelpMenu => _definition.Help.IsSome || _definition.HelpWindow.IsSome;

    public PlugInLoadTime LoadTime
        => _definition.LoadTime.IfNone(() => (Shared: _definition.Modes.IsSome || !_definition.Themes.IsEmpty, _catalog.Rows) switch {
            { Shared: true } => PlugInLoadTime.AtStartup,
            { Rows: var rows } when rows.Exists(static view => view is HostView.Panel) => PlugInLoadTime.WhenNeededOrTabbedDockBar,
            { Rows: var rows } when rows.Exists(static view => view is HostView.Page) => PlugInLoadTime.WhenNeededOrOptionsDialog,
            _ => PlugInLoadTime.WhenNeeded,
        });

    public bool DisplayHelp(nint windowHandle)
        => Session.Run((_definition.HelpWindow.Map(show => show(windowHandle)) || _definition.Help.Map(static topic => topic.Show)).Map(static shown => shown.Map(static _ => true)).IfNone(IO.pure(value: false)))
            .IfFail(alternative: false);

    // --- [PAGES]

    public static void ResetMessageBoxes() => ignore(Session.Run(ViewCatalog.ResetMessageBoxes));

    public static void OptionsDialogPages(ICollection<OptionsDialogPage> pages) => ignore(Session.Run(ViewCatalog.Pages(PageDialog.Options, None, pages)));

    public static void DocumentPropertiesDialogPages(RhinoDoc doc, ICollection<OptionsDialogPage> pages)
        => ignore(Session.Run(ViewCatalog.Pages(PageDialog.DocumentProperties, Some(doc), pages)));

    public static void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => ignore(Session.Run(ViewCatalog.ObjectPages(collection)));

    // --- [DOCUMENTS]

    public bool ShouldCallWriteDocument(FileWriteOptions options)
        => Session.Run(options switch {
            { WriteGeometryOnly: false, WriteUserData: true, WriteSelectedObjectsOnly: false, RhinoDoc: { } doc } => _definition.Frames.MapM(frame => frame.Filled(doc, options)).Map(static filled => filled.Exists(static held => held)),
            _ => IO.pure(value: false),
        }, $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Filled)}").IfFail(alternative: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => ignore(Session.Run(_definition.Frames.MapM(frame => frame.Write(doc, archive, options)), $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Write)}"));

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => ignore(Session.Run(
            when(options.OpenMode || options.NewMode, _definition.Frames.MapM(frame => frame.Read(doc, archive)).Map(static _ => unit)).As(),
            $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Read)}"));

    // --- [LIFECYCLE]

    public (LoadReturnCode Code, string Message) OnLoad()
        => Session.Run(
                Loading.Map(static _ => (Code: LoadReturnCode.Success, Message: ""))
                    .Catch(static error => IO.lift(() => Session.Failed(error, $"{nameof(PlugIn)}.{nameof(OnLoad)}"))
                        >> Session.Close
                        >> IO.pure(error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages())))
                    .As(),
                $"{nameof(PlugIn)}.{nameof(OnLoad)}")
            .IfFail(static error => (LoadReturnCode.ErrorShowDialog, error.Messages()));

    private IO<Unit> Loading
        => from realized in Telemetry.Realized
           from licensed in _definition.License.Traverse(Licensing.Request).As()
           from dependencies in _definition.Dependencies.MapM(static plugIn => InstalledPlugIns.Load(plugIn, new LoadOptions()))
           from body in IO.lift(() => Conversions.Required(Path.GetDirectoryName(_assembly.Location)))
           from folders in IO.lift(_definition.AssemblyFolders.Traverse(folder => FolderPath.From(Path.GetFullPath(folder, body))).As())
           from searched in IO.lift(() => folders.Iter(static folder => AssemblyResolver.AddSearchFolder(folder.To())))
           from registered in Registrations.Register(_host, _assembly, _registered)
           from endpoints in ComputeEndpoint.Registered(_definition.Endpoints)
           from views in ViewCatalog.Load(_catalog)
           from toolbars in _definition.Toolbars.Traverse(static file => file.Register).As()
           from effects in EffectList.Following
           from modes in _definition.Modes.Traverse(DisplayModes.Declared).As()
           from themes in when(!_definition.Themes.IsEmpty, RhinoTheme.Following(_definition.Themes)).As()
           let scheme = Scheme.Current
           from schemes in _definition.Schemes(scheme).Applied(scheme, _definition.Toolbars, _assembly)
           from loaded in _definition.Load.MapM(identity).Scoped()
           select unit;

    public static void OnShutdown() => ignore(Session.Run(Session.Close));

    public void CreateCommands()
        => ignore(Session.Run(Products.Each(_definition.Commands.Map((definition, index) =>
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
