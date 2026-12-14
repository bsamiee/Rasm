using System.Reflection;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Document.Files;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlugInRegistry {

    // --- [READS]

    public static IO<Seq<PlugInInfo>> InstalledPlugIns
        => Products.Many(static () => PlugIn.GetInstalledPlugIns().Keys.Select(PlugIn.GetPlugInInfo), required: false);

    public static Fin<Guid> Identity(Assembly plugIn)
        => Optional(plugIn.GetCustomAttribute<GuidAttribute>()).ToFin(Fault.Of(RhinoReason.Missing, plugIn)).Bind(declared => parseGuid(declared.Value).ToFin(Fault.Of(RhinoReason.Invalid, plugIn)));

    public static Seq<Type> Types(Assembly plugIn)
        => toSeq(Try.lift<Type?[]>(plugIn.GetTypes).Run()
                .BindFail(static error => error.Exception.Bind(static held => Optional(held as ReflectionTypeLoadException)).Map(static held => held.Types).ToFin(error))
                .ThrowIfFail())
            .Choose(Optional);

    extension(PlugInInfo info) {
        private bool LoadsSilently {
            get {
                info.IsLoadProtected(out bool loadSilently);
                return loadSilently;
            }
        }
    }

    // --- [LOADS]

    public static IO<Guid> LoadPlugIn(InputPath path)
        => IO.lift(Fin<Guid> () => Optional(PlugIn.GetPlugInInfo(PlugIn.IdFromPath(path))).Filter(static info => info.IsLoaded).Match(
            Some: static Fin<Guid> (info) => info.Id,
            None: () => PlugIn.LoadPlugIn(path, out Guid loaded) switch {
                LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded => Conversions.Present(loaded == Guid.Empty ? PlugIn.IdFromPath(path) : loaded)
                    .ToFin(Fault.Of(RhinoReason.Missing, path)),
                var result => Fault.Of(RhinoReason.Unreadable, (path, result)),
            }));

    public static IO<Unit> LoadPlugIns(Seq<Guid> ids) => Products.Each(ids.Map(LoadInstalled)).Map(unit);

    private static IO<Unit> LoadInstalled(Guid id)
        => from info in Products.Of(() => PlugIn.GetPlugInInfo(id))
           from silent in IO.lift(Fault.Unless(info.LoadsSilently, RhinoReason.Unavailable, id))
           from loaded in when(!info.IsLoaded, Products.Accepted(() => PlugIn.LoadPlugIn(id))).As()
           select unit;

    // --- [PROTECTION]

    public static IO<Unit> SetLoadProtection(Guid id, bool loadSilently)
        => from info in Products.Of(() => PlugIn.GetPlugInInfo(id))
           let changed = info.LoadsSilently != loadSilently
           from loaded in IO.lift(Fault.Unless(!changed || !info.IsLoaded, RhinoReason.Unavailable, id))
           from written in when(changed, IO.lift(() => PlugIn.SetLoadProtection(id, loadSilently))).As()
           select unit;
}
