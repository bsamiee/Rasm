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

    private static readonly Ref<HashMap<uint, (RenderSettings Original, RenderSettings Desired)>> s_replay = Ref(HashMap<uint, (RenderSettings, RenderSettings)>());

    private static IO<Unit> Enqueued(RhinoDoc doc, RenderSettings prior, RenderSettings applied)
        => (from original in use(Opened(doc, Copied))
            from desired in use(Snapshot(doc))
            from restored in RenderOverrides.Restore(prior, applied, desired)
            let serial = doc.RuntimeSerialNumber
            from queued in s_replay.Exchange(held => held.AddOrUpdate(serial, (original, desired)))
            from posted in MainLoop.Post(ApplyReplay(serial, original, desired))
                | @catch(error => s_replay.Exchange(held => Current(held, serial, desired)
                    ? queued.Find(serial).Match(Some: earlier => held.SetItem(serial, earlier), None: () => held.Remove(serial)) : held)
                    .Bind(_ => IO.fail<Unit>(error)))
            select unit).BracketFail().Uninterrupted;

    private static bool Current(HashMap<uint, (RenderSettings Original, RenderSettings Desired)> map, uint serial, RenderSettings desired)
        => map.Find(serial).Exists(held => ReferenceEquals(held.Desired, desired));

    private static IO<Unit> ApplyReplay(uint serial, RenderSettings original, RenderSettings desired) {
        bool Pending() => Current(s_replay.Value, serial, desired);
        return IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(doc => !doc.IsClosing && Pending()))
            .Bind(open => open.Traverse(doc => Read(doc, merged => Pending() ? Assigned(doc, merged, Pending) : unitIO)).As().Map(unit))
            .Ensuring(s_replay.Exchange(held => Current(held, serial, desired) ? held.Remove(serial) : held)
                .Bind(_ => IO.lift(original.Dispose).Ensuring(IO.lift(desired.Dispose))))
            .OnMainThread;
    }

    // --- [READS]

    public static IO<T> Read<T>(RenderSettingsSource source, Func<RenderSettings, IO<T>> read)
        => source switch {
            Live { Document: var document } => Opened(document, live => s_replay.Value.Find(document.RuntimeSerialNumber).Match(
                Some: replay => use(Copied(live)).Bind(merged => RenderOverrides.Restore(replay.Desired, replay.Original, merged).Bind(_ => read(merged))).Bracket(),
                None: () => read(live))).OnMainThread,
            Section { Host: var host } => SectionModels.Read(host, Provider.RhinoSettings, data => use(Calls.Of(data.GetRenderSettings)).Bind(read).Bracket()),
            Archive { File: var file } => IO.lift(() => file.Settings.RenderSettings).Bind(read),
            Detached { Settings: var settings } => read(settings),
        };

    public static IO<RenderSettings> Snapshot(RhinoDoc doc) => Read(doc, Copied);

    private static IO<RenderSettings> Copied(RenderSettings settings) => Scopes.Transfer(settings.Duplicate, copy => EffectList.OrderedLike(copy, settings).Map(copy));

    private static IO<T> Opened<T>(RhinoDoc doc, Func<RenderSettings, IO<T>> body) => use(() => doc.RenderSettings).Bind(body).Bracket();

    // --- [EDITS]

    public static IO<Unit> Edit(RenderSettingsSource source, params Seq<Step<RenderSettings>> steps)
        => source switch {
            Live { Document: var document } => (
                from staged in use(Snapshot(document))
                from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps)
                from written in document.UndoRecordingIsActive ? Recorded(document, edited) : Written(document, edited)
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
               from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps).OnMainThread
               let serial = doc.RuntimeSerialNumber
               from value in (Written(doc, edited) >> body).Ensuring(Restore(serial, prior, edited))
               select value).Bracket();

    private static IO<Unit> Restore(uint serial, RenderSettings prior, RenderSettings applied)
        => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static open => !open.IsClosing))
            .Bind(found => found.Traverse(doc => (
                from latest in use(Snapshot(doc))
                from restored in RenderOverrides.Restore(prior, applied, latest)
                from written in Written(doc, latest)
                select unit).Bracket()).As().Map(unit)).OnMainThread;

    public static Step<RenderSettings> Part<T>(Func<RenderSettings, T> part, params Seq<Step<T>> steps) where T : class, IDisposable
        => Step.Then<RenderSettings>(settings => use(() => part(settings)).Bind(held => EditStage.InPlace<T>().Apply(held, steps)).Map(_ => settings).Bracket());

    private static IO<Unit> Recorded(RhinoDoc doc, RenderSettings edited)
        => Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope => (
            from prior in use(Snapshot(doc))
            from next in use(Copied(edited))
            from registered in UndoRecords.Register(doc, nameof(RhinoDoc.RenderSettings), _ => Enqueued(doc, prior, next), _ => Enqueued(doc, next, prior), payload: Some<IDisposable>(scope))
            select unit).Scoped(Some(scope))) >> Written(doc, edited);

    private static IO<Unit> Written(RhinoDoc doc, RenderSettings settings)
        => (IO.lift(() => doc.RuntimeSerialNumber).Bind(serial => s_replay.Exchange(held => held.Remove(serial))).Map(unit) >> Assigned(doc, settings)).Uninterrupted.OnMainThread;

    private static IO<Unit> Assigned(RhinoDoc doc, RenderSettings settings, Func<bool>? current = null)
        => IO.lift(() => ignore(doc.RenderSettings = settings))
            .Bind(_ => current?.Invoke() is false ? unitIO : Opened(doc, live => EffectList.OrderedLike(live, settings))).OnMainThread;

    // --- [DICTIONARY]

    public static DictionaryOwner Dictionary(RenderSettingsSource source)
        => new(Read(source, static settings => IO.lift(() => settings.AttachedDictionary.Clone())),
            edit => Edit(source, Step.Write<RenderSettings>(settings => IO.lift(() => edit(settings.UserDictionary)))));
}
