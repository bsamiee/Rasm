using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderSettingsScope(RenderSettings Settings, LengthUnit ModelUnits);

public closed record RenderSettingsSource {
    public sealed record Live(RhinoDoc Document) : RenderSettingsSource;

    public sealed record Section(RhinoDoc Document, ICollapsibleSection Host) : RenderSettingsSource;

    public sealed record Archive(File3dm File) : RenderSettingsSource;

    public sealed record Detached(RenderSettingsScope Scope) : RenderSettingsSource;

    public static implicit operator RenderSettingsSource(RhinoDoc document) => new Live(document);

    // --- [READS]

    public static IO<T> Read<T>(RenderSettingsSource source, Func<RenderSettingsScope, IO<T>> read)
        => source switch {
            Live { Document: var document } => Opened(document, read),
            Section { Document: var document } => Opened(document, read),
            Archive { File: var file } => IO.lift(() => new RenderSettingsScope(file.Settings.RenderSettings, file.Settings.ModelUnits)).Bind(read),
            Detached { Scope: var scope } => read(scope),
        };

    public static IO<RenderSettings> Snapshot(RhinoDoc doc) => Opened(doc, static scope => Copied(scope.Settings));

    private static IO<RenderSettings> Copied(RenderSettings settings) => Scopes.Transfer(settings.Duplicate, copy => EffectList.OrderedLike(copy, settings).Map(copy));

    private static IO<T> Opened<T>(RhinoDoc doc, Func<RenderSettingsScope, IO<T>> body)
        => use(() => doc.RenderSettings).Bind(settings => body(new RenderSettingsScope(settings, doc.ModelUnits))).Bracket();

    // --- [EDITS]

    public static IO<Unit> Edit(RenderSettingsSource source, params Seq<Step<RenderSettings>> steps)
        => source switch {
            Live { Document: var document } => (
                from staged in use(Snapshot(document))
                from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps)
                let recording = document.UndoRecordingIsActive
                from written in iff(
                    recording,
                    Copied(edited).Bind(next => UndoRecords.Write(document, nameof(RhinoDoc.RenderSettings), Snapshot(document), settings => Assigned(document, settings), next)),
                    Assigned(document, edited)).As()
                select unit).Bracket(),
            Section { Host: var host } => SectionModels.Write(host, Provider.RhinoSettings, data => (
                from lent in use(Calls.Of(data.GetRenderSettings))
                from edited in EditStage.InPlace<RenderSettings>().Apply(lent, steps)
                from written in IO.lift(() => data.SetRenderSettings(edited))
                from preset in IO.lift(() => data.CustomImageSizeIsPreset = !edited.UseViewportSize && data.GetCustomRenderSizes().Contains(edited.ImageSize))
                select unit).Bracket()),
            Archive { File: var file } => EditStage.InPlace<RenderSettings>().Apply(file.Settings.RenderSettings, steps).Map(static _ => unit),
            Detached { Scope: var scope } => EditStage.InPlace<RenderSettings>().Apply(scope.Settings, steps).Map(static _ => unit),
        };

    public static IO<T> Within<T>(RhinoDoc doc, Seq<Step<RenderSettings>> steps, IO<T> body)
        => (from prior in use(Snapshot(doc), snapshot => Assigned(doc, snapshot).Ensuring(IO.lift(snapshot.Dispose)))
            from staged in use(Snapshot(doc))
            from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps)
            from applied in Assigned(doc, edited)
            from value in body
            select value).Bracket();

    public static Step<RenderSettings> Part<T>(Func<RenderSettings, T> part, params Seq<Step<T>> steps) where T : class, IDisposable
        => Step.Then<RenderSettings>(settings => use(() => part(settings)).Bind(held => EditStage.InPlace<T>().Apply(held, steps)).Map(_ => settings).Bracket());

    private static IO<Unit> Assigned(RhinoDoc doc, RenderSettings settings)
        => IO.lift(() => ignore(doc.RenderSettings = settings))
            >> Opened(doc, scope => EffectList.OrderedLike(scope.Settings, settings));

    // --- [DICTIONARY]

    public static DictionaryOwner Dictionary(RenderSettingsSource source)
        => new(Read(source, static scope => IO.lift(() => scope.Settings.UserDictionary.Clone())),
            edit => Edit(source, Step.Write<RenderSettings>(settings => IO.lift(() => edit(settings.UserDictionary)))));
}
