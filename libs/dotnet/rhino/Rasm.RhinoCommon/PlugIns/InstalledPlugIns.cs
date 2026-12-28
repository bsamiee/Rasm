using System.Reflection;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union PlugInReference(Guid, Assembly, FilePath, NamePart, string);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InstalledPlugIns {

    // --- [READS]

    public static IO<Seq<PlugInInfo>> Find(PlugInType kinds = PlugInType.Any, Option<bool> loaded = default, bool localized = false)
        => Calls.Many(() => PlugIn.GetInstalledPlugIns(localized).Keys.Select(PlugIn.GetPlugInInfo), minimum: 0)
            .Map(rows => rows.Filter(info => (kinds & info.PlugInType) is not PlugInType.None && loaded.ForAll(wanted => wanted == info.IsLoaded)).Strict())
            .OnMainThread;

    public static Fin<Guid> Identity(PlugInReference plugIn)
        => (plugIn switch {
            Guid id => id,
            Assembly assembly => Conversions.Identified(assembly),
            FilePath path => PlugIn.IdFromPath(path.To()),
            NamePart file => PlugIn.IdFromFileName(file.To()),
            string name => PlugIn.IdFromName(name),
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

    public static HostEvent<PlugIn.UnknownUserDataEventArgs> UnknownUserData { get; } =
        HostEvent.Of<PlugIn.UnknownUserDataEventArgs>(static h => PlugIn.UnknownUserData += h, static h => PlugIn.UnknownUserData -= h);

    // --- [LOADS]

    internal static IO<Unit> Load(Seq<PlugInReference> dependencies)
        => toSeq(dependencies.Distinct()).IterM(static reference => Load(reference).Map(unit));

    public static IO<Guid> Load(PlugInReference plugIn, bool quiet = true, bool forced = false)
        => IO.lift(() => plugIn switch {
            FilePath path => Installed(path, quiet, forced),
            Guid or Assembly or NamePart or string => Identity(plugIn).Bind(Info).Bind(info => Loaded(info, quiet, forced)),
        }).OnMainThread;

    private static Fin<PlugInInfo> Info(Guid id) => Conversions.Present(id).Bind(static valid => Optional(PlugIn.GetPlugInInfo(valid))).ToFin(Fault.Of(RhinoReason.Missing, id));

    private static Fin<Guid> Loaded(PlugInInfo info, bool quiet, bool forced)
        => info.IsLoaded || PlugIn.LoadPlugIn(info.Id, quiet, forced)
            ? info.Id
            : Fault.Of(RhinoReason.Declined, info.Id);

    private static Fin<Guid> Installed(FilePath path, bool quiet, bool forced) {
        string file = path.To();
        return Info(PlugIn.IdFromPath(file)).ToOption().Match(
            Some: known => Loaded(known, quiet, forced),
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
            IO.lift(Fin<bool> () => plugIn != Guid.Empty && PlugIn.GetLoadProtection(plugIn, out bool silently) ? silently : Fault.Of(RhinoReason.Missing, plugIn)).OnMainThread,
            silently => (IO.lift(() => Info(plugIn).Bind(info => Fault.Unless(!info.IsLoaded, RhinoReason.Unavailable, plugIn)))
                >> IO.lift(() => PlugIn.SetLoadProtection(plugIn, silently))).OnMainThread);
}
