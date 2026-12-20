using System.Reflection;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PlugInReference {
    public sealed record Located(FilePath Path) : PlugInReference;

    public sealed record Filed(string FileName) : PlugInReference;

    public sealed record Named(string Name) : PlugInReference;

    public sealed record Declared(Assembly Assembly) : PlugInReference;

    public sealed record Keyed(Guid Id) : PlugInReference;

    public static implicit operator PlugInReference(Guid id) => new Keyed(id);
}

public sealed record PlugInFilter {
    public PlugInType Kinds { get; init; } = PlugInType.Any;
    public bool Loaded { get; init; } = true;
    public bool Unloaded { get; init; } = true;
    public bool Localized { get; init; }
}

public sealed record LoadOptions {
    public bool Quiet { get; init; } = true;
    public bool Forced { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InstalledPlugIns {

    // --- [READS]

    public static IO<Seq<PlugInInfo>> Find(PlugInFilter filter)
        => Calls.Many(() => PlugIn.GetInstalledPlugIns(filter.Localized).Keys.Select(PlugIn.GetPlugInInfo), minimum: 0)
            .Map(rows => rows.Filter(info => (filter.Kinds & info.PlugInType) is not PlugInType.None && (info.IsLoaded ? filter.Loaded : filter.Unloaded)).Strict())
            .OnMainThread;

    public static Fin<Guid> Identity(PlugInReference plugIn)
        => (plugIn switch {
            PlugInReference.Located { Path: var path } => PlugIn.IdFromPath(path.To()),
            PlugInReference.Filed { FileName: var name } => PlugIn.IdFromFileName(name),
            PlugInReference.Named { Name: var name } => PlugIn.IdFromName(name),
            PlugInReference.Declared { Assembly: var assembly } => Conversions.Identified(assembly),
            PlugInReference.Keyed { Id: var id } => id,
        }).Bind(id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Missing, plugIn)));

    public static IO<Guid> Resolve(PlugInReference plugIn) => IO.lift(() => Identity(plugIn)).OnMainThread;

    public static IO<Option<(bool Loaded, bool LoadProtected)>> Exists(Guid plugIn)
        => IO.lift(() => Conversions.Present(plugIn)
                .Bind(static id => PlugIn.PlugInExists(id, out bool loaded, out bool loadProtected)
                    ? Some((Loaded: loaded, LoadProtected: loadProtected))
                    : None))
            .OnMainThread;

    public static IO<Seq<FolderPath>> InstalledFolders
        => IO.lift(static () => Conversions.Rows(PlugIn.GetInstalledPlugInFolders()).Choose(static path => FolderPath.From(path).ToOption()).Strict()).OnMainThread;

    public static IO<FolderPath> AutoInstallFolder(bool currentUser = true)
        => IO.lift(() => Conversions.Present(HostUtils.AutoInstallPlugInFolder(currentUser)).ToFin(Fault.Of(RhinoReason.Missing, currentUser)).Bind(FolderPath.From)).OnMainThread;

    public static IO<Option<FilePath>> PathOf(Guid plugIn)
        => IO.lift(() => Conversions.Present(plugIn).Bind(static id => Conversions.Present(PlugIn.PathFromId(id))).Bind(static path => FilePath.From(path).ToOption())).OnMainThread;

    public static IO<Seq<string>> EnglishCommands(Guid plugIn)
        => IO.lift(() => Conversions.Present(plugIn).Map(static id => Conversions.Rows(PlugIn.GetEnglishCommandNames(id))).IfNone([])).OnMainThread;

    public static IO<Option<T>> ObjectOf<T>(Guid plugIn) where T : class
        => IO.lift(() => Conversions.Present(plugIn)
                .Bind(static id => Optional(RhinoApp.GetPlugInObject(id)))
                .Traverse(found => Conversions.Cast<T>(found, plugIn))
                .As())
            .OnMainThread;

    // --- [LOADS]

    public static IO<Guid> Load(PlugInReference plugIn, LoadOptions options)
        => IO.lift(() => plugIn switch {
            PlugInReference.Located { Path: var path } => Load(path, options),
            PlugInReference.Filed or PlugInReference.Named or PlugInReference.Declared or PlugInReference.Keyed =>
                Identity(plugIn).Bind(id => Conversions.Required(PlugIn.GetPlugInInfo(id), subject: id)).Bind(info => Load(info, options)),
        }).OnMainThread;

    private static Fin<Guid> Load(PlugInInfo info, LoadOptions options)
        => info.IsLoaded || PlugIn.LoadPlugIn(info.Id, options.Quiet, options.Forced)
            ? info.Id
            : Fault.Of(RhinoReason.Declined, info.Id);

    private static Fin<Guid> Load(FilePath path, LoadOptions options) {
        string file = path.To();
        return Conversions.Present(PlugIn.IdFromPath(file)).Bind(static id => Optional(PlugIn.GetPlugInInfo(id))).Match(
            Some: known => Load(known, options),
            None: () => Conversions.Known(PlugIn.LoadPlugIn(file, out Guid loaded)).Bind(Fin<Guid> (result) => result switch {
                LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded => (Conversions.Present(loaded) || Conversions.Present(PlugIn.IdFromPath(file)))
                    .ToFin(Fault.Of(RhinoReason.Missing, path)),
                LoadPlugInResult.NotRhinoPlugIn => Fault.Of(RhinoReason.Mismatched, path),
                LoadPlugInResult.ErrorUnknown => Fault.Of(RhinoReason.Unreadable, (path, result)),
            }));
    }

    // --- [PROTECTION]

    public static Preference<bool> LoadsSilently(Guid plugIn)
        => Preference.Of(
            IO.lift(Fin<bool> () => Conversions.Present(plugIn).ToFin(Fault.Of(RhinoReason.Missing, plugIn))
                .Bind<bool>(static id => PlugIn.GetLoadProtection(id, out bool silently) ? silently : Fault.Of(RhinoReason.Missing, id))).OnMainThread,
            silently => (IO.lift(() => Conversions.Present(plugIn).ToFin(Fault.Of(RhinoReason.Missing, plugIn)).Bind(static id => PlugIn.GetPlugInInfo(id) switch {
                null => Fin.Fail<Unit>(Fault.Of(RhinoReason.Missing, id)),
                { IsLoaded: true } => Fault.Of(RhinoReason.Unavailable, id),
                _ => unit,
            })) >> IO.lift(() => PlugIn.SetLoadProtection(plugIn, silently))).OnMainThread);
}
