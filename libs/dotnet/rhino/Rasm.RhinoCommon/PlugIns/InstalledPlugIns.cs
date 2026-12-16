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
}

public sealed record LoadOptions {
    public bool Quiet { get; init; } = true;
    public bool Forced { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InstalledPlugIns {

    // --- [READS]

    public static IO<Seq<PlugInInfo>> Find(PlugInFilter filter)
        => Products.Many(() => PlugIn.GetInstalledPlugIns(filter.Localized).Keys.Select(PlugIn.GetPlugInInfo), minimum: 0)
            .Map(rows => rows.Filter(info => (filter.Kinds & info.PlugInType) is not PlugInType.None && (info.IsLoaded ? filter.Loaded : filter.Unloaded)).Strict());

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
        => IO.lift(() => plugIn switch {
            PlugInReference.Located { Path: var path } => Load(path, options),
            PlugInReference.Filed or PlugInReference.Named or PlugInReference.Declared or PlugInReference.Keyed =>
                Identity(plugIn).Bind(id => Conversions.Required(PlugIn.GetPlugInInfo(id), subject: id)).Bind(info => Load(info, options)),
        });

    private static Fin<Guid> Load(PlugInInfo info, LoadOptions options)
        => info.IsLoaded || PlugIn.LoadPlugIn(info.Id, options.Quiet, options.Forced)
            ? info.Id
            : Fault.Of(RhinoReason.Declined, info.Id);

    private static Fin<Guid> Load(FilePath path, LoadOptions options) {
        string file = path.To();
        return PlugIn.GetPlugInInfo(PlugIn.IdFromPath(file)) is { } known
            ? Load(known, options)
            : Conversions.Known(PlugIn.LoadPlugIn(file, out Guid loaded)).Bind(Fin<Guid> (result) => result switch {
                LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded => loaded != Guid.Empty
                    ? loaded
                    : Conversions.Present(PlugIn.IdFromPath(file)).ToFin(Fault.Of(RhinoReason.Missing, path)),
                LoadPlugInResult.NotRhinoPlugIn => Fault.Of(RhinoReason.Mismatched, path),
                LoadPlugInResult.ErrorUnknown => Fault.Of(RhinoReason.Unreadable, (path, result)),
            });
    }

    // --- [PROTECTION]

    public static Preference<bool> LoadsSilently(Guid plugIn)
        => Preference.Of(
            IO.lift(Fin<bool> () => PlugIn.GetLoadProtection(plugIn, out bool silently) ? silently : Fault.Of(RhinoReason.Missing, plugIn)),
            silently => IO.lift(() => PlugIn.GetPlugInInfo(plugIn) switch {
                null => Fin.Fail<Unit>(Fault.Of(RhinoReason.Missing, plugIn)),
                { IsLoaded: true } => Fault.Of(RhinoReason.Unavailable, plugIn),
                _ => Fin.Succ(unit),
            }) >> IO.lift(() => PlugIn.SetLoadProtection(plugIn, silently)));
}
