using System.Reflection;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino.PlugIns;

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

    internal bool Admits(PlugInInfo info) => (Kinds & info.PlugInType) is not PlugInType.None && (info.IsLoaded ? Loaded : Unloaded);
}

public sealed record LoadOptions {
    public bool Quiet { get; init; } = true;
    public bool Forced { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InstalledPlugIns {

    // --- [READS]

    public static IO<Seq<PlugInInfo>> Find(PlugInFilter filter)
        => Products.Many(() => PlugIn.GetInstalledPlugIns(filter.Localized).Keys.Select(PlugIn.GetPlugInInfo), required: false).Map(rows => rows.Filter(filter.Admits));

    public static Fin<Guid> Identity(PlugInReference plugIn)
        => (plugIn switch {
            PlugInReference.Located { Path: var path } => PlugIn.IdFromPath(path.To()),
            PlugInReference.Filed { FileName: var name } => PlugIn.IdFromFileName(name),
            PlugInReference.Named { Name: var name } => PlugIn.IdFromName(name),
            PlugInReference.Declared { Assembly: var assembly } => Conversions.Identified(assembly),
            PlugInReference.Keyed { Id: var id } => id,
        }).Bind(id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Missing, plugIn)));

    // --- [LOADS]

    public static IO<Guid> Load(PlugInReference plugIn, LoadOptions options)
        => plugIn switch {
            PlugInReference.Located { Path: var path } => IO.lift(Fin<Guid> () => Optional(PlugIn.GetPlugInInfo(PlugIn.IdFromPath(path.To()))).Filter(static info => info.IsLoaded).Match(
                Some: static Fin<Guid> (info) => info.Id,
                None: () => Conversions.Known(PlugIn.LoadPlugIn(path.To(), out Guid loaded)).Bind(Fin<Guid> (result) => result switch {
                    LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded
                        => (Conversions.Present(loaded) || Conversions.Present(PlugIn.IdFromPath(path.To()))).ToFin(Fault.Of(RhinoReason.Missing, path)),
                    LoadPlugInResult.NotRhinoPlugIn => Fault.Of(RhinoReason.Mismatched, path),
                    LoadPlugInResult.ErrorUnknown => Fault.Of(RhinoReason.Unreadable, (path, LoadPlugInResult.ErrorUnknown)),
                }))),
            PlugInReference.Filed or PlugInReference.Named or PlugInReference.Declared or PlugInReference.Keyed =>
                from id in IO.lift(Identity(plugIn))
                from info in IO.lift(() => Conversions.Required(PlugIn.GetPlugInInfo(id), subject: id))
                from loaded in when(!info.IsLoaded, IO.lift(() => Fault.Unless(PlugIn.LoadPlugIn(id, options.Quiet, options.Forced), RhinoReason.Declined, id))).As()
                select id,
        };

    // --- [PROTECTION]

    public static Preference<bool> LoadsSilently(Guid plugIn)
        => Preference.Of(
            IO.lift(Fin<bool> () => PlugIn.GetLoadProtection(plugIn, out bool silently) ? silently : Fault.Of(RhinoReason.Missing, plugIn)),
            silently => from info in IO.lift(() => Conversions.Required(PlugIn.GetPlugInInfo(plugIn), subject: plugIn))
                        from unloaded in IO.lift(Fault.Unless(!info.IsLoaded, RhinoReason.Unavailable, plugIn))
                        from written in IO.lift(() => PlugIn.SetLoadProtection(plugIn, silently))
                        select unit);
}
