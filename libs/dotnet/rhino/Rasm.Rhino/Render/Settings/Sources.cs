using Rasm.Rhino.Document;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Render.Views;
using Rhino;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.Rhino.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderSettingsScope(RenderSettings Settings, LengthUnit Units);

[RegularUnion]
public abstract partial record RenderSettingsSource {
    public Option<RhinoDoc> Document => Switch(live: static live => Some(live.Doc), section: static section => Some(section.Doc), archive: static _ => None, detached: static _ => None);

    public sealed record Live(RhinoDoc Doc) : RenderSettingsSource;

    public sealed record Section(RhinoDoc Doc, ICollapsibleSection Host) : RenderSettingsSource;

    public sealed record Archive(File3dm File) : RenderSettingsSource;

    public sealed record Detached(RenderSettingsScope Scope) : RenderSettingsSource;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderSettingsSources {

    // --- [SCOPES]

    public static IO<T> Read<T>(RenderSettingsSource source, Func<RenderSettingsScope, IO<T>> read) =>
        source.Switch(
            read,
            live: static (body, held) => Opened(held.Doc, body),
            section: static (body, held) => Opened(held.Doc, body),
            archive: static (body, held) => IO.lift(() => new RenderSettingsScope(held.File.Settings.RenderSettings, held.File.Settings.ModelUnits)).Bind(body),
            detached: static (body, held) => body(held.Scope));

    public static IO<T> Edit<T>(RenderSettingsSource source, Func<RenderSettingsScope, IO<T>> edit) =>
        source.Switch(
            edit,
            live: static (body, held) => Opened(held.Doc, live =>
                (from staged in use(live.Settings.Duplicate)
                 from edited in body(live with { Settings = staged })
                 from committed in Committed(held.Doc, staged)
                 select edited).Bracket()),
            section: static (body, held) => SectionModels.Write(held.Host, Provider.RhinoSettings, data =>
                (from lent in use(Products.Of(data.GetRenderSettings))
                 from edited in body(new RenderSettingsScope(lent, held.Doc.ModelUnits))
                 from committed in IO.lift(() => data.SetRenderSettings(lent))
                 select edited).Bracket()),
            archive: static (body, held) => Read(held, body),
            detached: static (body, held) => Read(held, body));

    private static IO<Unit> Replace(RhinoDoc doc, RenderSettings replacement) =>
        Commits.Commit(doc, nameof(RhinoDoc.RenderSettings), new RedrawPolicy.Silent(), Committed(doc, replacement)).Map(static _ => unit);

    public static IO<RenderSettings> Snapshot(RhinoDoc doc) => Opened(doc, static scope => IO.lift(scope.Settings.Duplicate));

    public static IO<T> Within<T>(RhinoDoc doc, RenderSettings replacement, IO<T> body) =>
        (from prior in use(
             Snapshot(doc),
             snapshot => Replace(doc, snapshot).Finally(IO.lift(snapshot.Dispose)))
         from replaced in Replace(doc, replacement)
         from value in body
         select value).Bracket();

    private static IO<T> Opened<T>(RhinoDoc doc, Func<RenderSettingsScope, IO<T>> body) =>
        use(() => doc.RenderSettings).Bind(settings => body(new RenderSettingsScope(settings, doc.ModelUnits))).Bracket();

    private static IO<Unit> Committed(RhinoDoc doc, RenderSettings next) =>
        IO.lift(() => doc.UndoRecordingIsActive).Bind(open => open
            ? Commits.Undoable(doc, nameof(RhinoDoc.RenderSettings), IO.lift(() => doc.RenderSettings.Duplicate()), settings => IO.lift(() => doc.RenderSettings = settings).Map(static _ => unit), next.Duplicate())
            : IO.lift(() => doc.RenderSettings = next).Map(static _ => unit));

    // --- [DICTIONARY]

    public static DictionaryOwner Dictionary(RenderSettingsSource source) =>
        new(Read(source, static scope => IO.lift(() => scope.Settings.UserDictionary.Clone())),
            edit => Edit(source, scope => IO.lift(() => edit(scope.Settings.UserDictionary)))) {
            Document = source.Document,
        };
}
