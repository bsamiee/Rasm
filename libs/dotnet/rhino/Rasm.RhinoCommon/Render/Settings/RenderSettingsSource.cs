using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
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

public closed record RenderSettingsSource {
    public sealed record Live(RhinoDoc Document) : RenderSettingsSource;

    public sealed record Section(ICollapsibleSection Host) : RenderSettingsSource;

    public sealed record Archive(File3dm File) : RenderSettingsSource;

    public sealed record Detached(RenderSettings Settings) : RenderSettingsSource;

    public static implicit operator RenderSettingsSource(RhinoDoc document) => new Live(document);

    // --- [REPLAY]

    private static readonly Ref<HashMap<uint, RenderSettings>> s_replay = Ref(HashMap<uint, RenderSettings>());

    private static IO<Unit> Enqueued(uint serial, RenderSettings settings)
        => Scopes.Transfer(Copied(settings), replay => s_replay.Exchange(held => held.AddOrUpdate(serial, replay))
            .Bind(_ => MainLoop.Post(ApplyReplay(serial, replay)))).Uninterrupted;

    private static bool IsCurrent(uint serial, RenderSettings replay) => s_replay.Value.Find(serial).Exists(held => ReferenceEquals(held, replay));

    private static IO<Unit> ApplyReplay(uint serial, RenderSettings replay)
        => IO.lift(() => IsCurrent(serial, replay) ? Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static doc => !doc.IsClosing) : None)
            .Bind(open => open.Traverse(doc => Assigned(doc, replay, () => IsCurrent(serial, replay))).As().Map(unit))
            .Ensuring(s_replay.Exchange(held => held.Find(serial).Exists(row => ReferenceEquals(row, replay)) ? held.Remove(serial) : held)
                .Bind(_ => IO.lift(replay.Dispose)))
            .OnMainThread;

    // --- [READS]

    public static IO<T> Read<T>(RenderSettingsSource source, Func<RenderSettings, IO<T>> read)
        => source switch {
            Live { Document: var document } => IO.lift(() => s_replay.Value.Find(document.RuntimeSerialNumber))
                .Bind(pending => pending.Match(Some: replay => use(Copied(replay)).Bind(read).Bracket(), None: () => Opened(document, read))).OnMainThread,
            Section { Host: var host } => SectionModels.Read(host, Provider.RhinoSettings, data => use(Calls.Of(data.GetRenderSettings)).Bind(read).Bracket()),
            Archive { File: var file } => IO.lift(() => file.Settings.RenderSettings).Bind(read),
            Detached { Settings: var settings } => read(settings),
        };

    public static IO<RenderSettings> Snapshot(RhinoDoc doc)
        => IO.lift(() => s_replay.Value.Find(doc.RuntimeSerialNumber))
            .Bind(pending => pending.Match(Some: Copied, None: () => Opened(doc, Copied))).OnMainThread;

    private static IO<RenderSettings> Copied(RenderSettings settings) => Scopes.Transfer(settings.Duplicate, copy => EffectList.OrderedLike(copy, settings).Map(copy));

    private static IO<T> Opened<T>(RhinoDoc doc, Func<RenderSettings, IO<T>> body) => use(() => doc.RenderSettings).Bind(body).Bracket();

    // --- [EDITS]

    public static IO<Unit> Edit(RenderSettingsSource source, params Seq<Step<RenderSettings>> steps)
        => source switch {
            Live { Document: var document } => (
                from staged in use(Snapshot(document))
                from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps)
                let recording = document.UndoRecordingIsActive
                from written in iff(
                    recording,
                    Recorded(document, edited),
                    Written(document, edited)).As()
                select unit).Bracket().OnMainThread,
            Section { Host: var host } => SectionModels.Write(host, Provider.RhinoSettings, data => (
                from lent in use(Calls.Of(data.GetRenderSettings))
                from edited in EditStage.InPlace<RenderSettings>().Apply(lent, steps)
                from written in IO.lift(() => data.SetRenderSettings(edited))
                from preset in IO.lift(() => data.CustomImageSizeIsPreset = !edited.UseViewportSize && data.GetCustomRenderSizes().Contains(edited.ImageSize))
                select unit).Bracket()),
            Archive or Detached => Read(source, settings => EditStage.InPlace<RenderSettings>().Apply(settings, steps)).Map(static _ => unit),
        };

    public static IO<T> Within<T>(RhinoDoc doc, Seq<Step<RenderSettings>> steps, IO<T> body)
        => steps.IsEmpty ? body
            : (from prior in use(Snapshot(doc))
               from staged in use(Copied(prior).OnMainThread)
               from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps)
               from value in (Written(doc, edited) >> body).Ensuring(
                   IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber)).Filter(static open => !open.IsClosing))
                       .Bind(found => found.Traverse(open => Written(open, prior)).As().Map(unit)).OnMainThread)
               select value).Bracket();

    public static Step<RenderSettings> Part<T>(Func<RenderSettings, T> part, params Seq<Step<T>> steps) where T : class, IDisposable
        => Step.Then<RenderSettings>(settings => use(() => part(settings)).Bind(held => EditStage.InPlace<T>().Apply(held, steps)).Map(_ => settings).Bracket());

    private static IO<Unit> Recorded(RhinoDoc doc, RenderSettings edited)
        => Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope => (
            from prior in use(Snapshot(doc))
            from next in use(Copied(edited))
            let serial = doc.RuntimeSerialNumber
            from registered in UndoRecords.Register(doc, nameof(RhinoDoc.RenderSettings), _ => Enqueued(serial, prior), _ => Enqueued(serial, next), payload: Some<IDisposable>(scope))
            select unit).Scoped(Some(scope))) >> Written(doc, edited);

    private static IO<Unit> Written(RhinoDoc doc, RenderSettings settings)
        => (IO.lift(() => doc.RuntimeSerialNumber).Bind(serial => s_replay.Exchange(held => held.Remove(serial))).Map(unit) >> Assigned(doc, settings)).Uninterrupted.OnMainThread;

    private static IO<Unit> Assigned(RhinoDoc doc, RenderSettings settings, Func<bool>? current = null)
        => IO.lift(() => ignore(doc.RenderSettings = settings))
            .Bind(_ => current?.Invoke() is false ? unitIO : Opened(doc, live => EffectList.OrderedLike(live, settings))).OnMainThread;

    // --- [DICTIONARY]

    public static DictionaryOwner Dictionary(RenderSettingsSource source)
        => new(Read(source, static settings => IO.lift(() => settings.UserDictionary.Clone())),
            edit => Edit(source, Step.Write<RenderSettings>(settings => IO.lift(() => edit(settings.UserDictionary)))));
}
