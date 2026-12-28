using System.Collections;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record RenderSettingsSource {
    public sealed record Live(RhinoDoc Document) : RenderSettingsSource;
    public sealed record Section(ICollapsibleSection Host) : RenderSettingsSource;
    public sealed record Archive(File3dm File) : RenderSettingsSource;
    public sealed record Detached(RenderSettings Settings) : RenderSettingsSource;

    public static implicit operator RenderSettingsSource(RhinoDoc document) => new Live(document);

    // --- [REPLAY]

    private static readonly Ref<HashMap<uint, (RenderSettings Original, RenderSettings Desired)>> s_replay = Ref(HashMap<uint, (RenderSettings, RenderSettings)>());

    private static IO<LanguageExt.Unit> Enqueued(RhinoDoc doc, RenderSettings prior, RenderSettings applied)
        => (from original in use(Opened(doc, Copied))
            from desired in use(Snapshot(doc))
            from restored in Restore(prior, applied, desired)
            let serial = doc.RuntimeSerialNumber
            from queued in s_replay.Exchange(held => held.AddOrUpdate(serial, (original, desired)))
            from posted in MainLoop.Post(ApplyReplay(serial, original, desired))
                | @catch(error => s_replay.Exchange(held => Current(held, serial, desired)
                    ? queued.Find(serial).Match(Some: earlier => held.SetItem(serial, earlier), None: () => held.Remove(serial)) : held)
                    .Bind(_ => IO.fail<LanguageExt.Unit>(error)))
            select unit).BracketFail().Uninterrupted;

    private static bool Current(HashMap<uint, (RenderSettings Original, RenderSettings Desired)> map, uint serial, RenderSettings desired)
        => map.Find(serial).Exists(held => ReferenceEquals(held.Desired, desired));

    private static IO<LanguageExt.Unit> ApplyReplay(uint serial, RenderSettings original, RenderSettings desired) {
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
                Some: replay => use(Copied(live)).Bind(merged => Restore(replay.Desired, replay.Original, merged).Bind(_ => read(merged))).Bracket(),
                None: () => read(live))).OnMainThread,
            Section { Host: var host } => SectionModels.Read(host, Provider.RhinoSettings, data => use(Calls.Of(data.GetRenderSettings)).Bind(read).Bracket()),
            Archive { File: var file } => IO.lift(() => file.Settings.RenderSettings).Bind(read),
            Detached { Settings: var settings } => read(settings),
        };

    public static IO<T> Read<TPart, T>(RenderSettingsSource source, Func<RenderSettings, TPart> part, Func<TPart, Fin<T>> read) where TPart : class, IDisposable
        => Read(source, settings => use(() => part(settings)).Bind(held => IO.lift(() => read(held))).Bracket());

    public static IO<RenderSettings> Snapshot(RhinoDoc doc) => Read(doc, Copied);

    private static IO<RenderSettings> Copied(RenderSettings settings) => Scopes.Transfer(settings.Duplicate, copy => EffectList.OrderedLike(copy, settings).Map(copy));

    private static IO<T> Opened<T>(RhinoDoc doc, Func<RenderSettings, IO<T>> body) => use(() => doc.RenderSettings).Bind(body).Bracket();

    // --- [EDITS]

    public static IO<LanguageExt.Unit> Edit(RenderSettingsSource source, params Seq<Step<RenderSettings>> steps) {
        IO<RenderSettings> Apply(RenderSettings settings) => EditStage.InPlace<RenderSettings>().Apply(settings, steps);
        return source switch {
            Live { Document: var doc } => use(Snapshot(doc)).Bind(Apply)
                .Bind(edited => doc.UndoRecordingIsActive ? Recorded(doc, edited) : Written(doc, edited)).Bracket().OnMainThread,
            Section { Host: var host } => SectionModels.Write(host, Provider.RhinoSettings, data =>
                use(Calls.Of(data.GetRenderSettings)).Bind(Apply).Bind(edited => IO.lift(() => {
                    data.SetRenderSettings(edited);
                    data.CustomImageSizeIsPreset = !edited.UseViewportSize && data.GetCustomRenderSizes().Contains(edited.ImageSize);
                })).Bracket()),
            Archive or Detached => Read(source, Apply).Map(unit),
        };
    }

    public static IO<T> Within<T>(RhinoDoc doc, Seq<Step<RenderSettings>> steps, IO<T> body)
        => steps.IsEmpty ? body
            : (from prior in use(Snapshot(doc))
               from staged in use(Copied(prior).OnMainThread)
               from edited in EditStage.InPlace<RenderSettings>().Apply(staged, steps).OnMainThread
               let serial = doc.RuntimeSerialNumber
               from value in (Written(doc, edited) >> body).Ensuring(Restore(serial, prior, edited))
               select value).Bracket();

    private static IO<LanguageExt.Unit> Restore(uint serial, RenderSettings prior, RenderSettings applied)
        => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static open => !open.IsClosing))
            .Bind(found => found.Traverse(doc => (
                from latest in use(Snapshot(doc))
                from restored in Restore(prior, applied, latest)
                from written in Written(doc, latest)
                select unit).Bracket()).As().Map(unit)).OnMainThread;

    public static Step<RenderSettings> Part<T>(Func<RenderSettings, T> part, params Seq<Step<T>> steps) where T : class, IDisposable
        => Step.Then<RenderSettings>(settings => use(() => part(settings)).Bind(held => EditStage.InPlace<T>().Apply(held, steps)).Map(_ => settings).Bracket());

    private static IO<LanguageExt.Unit> Recorded(RhinoDoc doc, RenderSettings edited)
        => Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope => (
            from prior in use(Snapshot(doc))
            from next in use(Copied(edited))
            from registered in UndoRecords.Register(doc, nameof(RhinoDoc.RenderSettings), Enqueued(doc, prior, next), Enqueued(doc, next, prior), payload: Some<IDisposable>(scope))
            select unit).Scoped(Some(scope))) >> Written(doc, edited);

    private static IO<LanguageExt.Unit> Written(RhinoDoc doc, RenderSettings settings)
        => (IO.lift(() => doc.RuntimeSerialNumber).Bind(serial => s_replay.Exchange(held => held.Remove(serial))).Map(unit) >> Assigned(doc, settings)).Uninterrupted.OnMainThread;

    private static IO<LanguageExt.Unit> Assigned(RhinoDoc doc, RenderSettings settings, Func<bool>? current = null)
        => IO.lift(() => ignore(doc.RenderSettings = settings))
            .Bind(_ => current?.Invoke() is false ? unitIO : Opened(doc, live => EffectList.OrderedLike(live, settings))).OnMainThread;

    public static DocumentDictionary Stored { get; } = new(
        static doc => Dictionary(doc),
        static header => new DictionaryOwner(
            header.Settings(static settings => use(() => settings.RenderSettings).Bind(static render => IO.lift(() => render.AttachedDictionary.Clone())).Bracket()),
            _ => IO.fail<LanguageExt.Unit>(Fault.Of(RhinoReason.Unwritable, header))),
        EffectList.Changed);

    public static DictionaryOwner Dictionary(RenderSettingsSource source)
        => new(Read(source, static settings => IO.lift(() => settings.AttachedDictionary.Clone())),
            edit => Edit(source, Step.Write<RenderSettings>(settings => IO.lift(() => edit(settings.UserDictionary))))) {
            Changed = source is Live { Document: var doc } ? Some(EffectList.Changed(doc)) : None,
        };

    // --- [RESTORATION]

    private static IO<LanguageExt.Unit> Restore(RenderSettings prior, RenderSettings applied, RenderSettings current)
        => IO.lift(() => {
            Fields<RenderSettings>.Restore(prior, applied, current);
            Part(static settings => settings.RenderChannels);
            Part(static settings => settings.LinearWorkflow);
            Part(static settings => settings.Dithering);
            Part(static settings => settings.SafeFrame);
            Part(static settings => settings.GroundPlane);
            Part(static settings => settings.Skylight);
            Part(static settings => settings.Sun);
            return Dictionary(prior.AttachedDictionary, applied.AttachedDictionary, current);

            void Part<T>(Func<RenderSettings, T> select) where T : class, IDisposable {
                using T before = select(prior);
                using T written = select(applied);
                using T live = select(current);
                Fields<T>.Restore(before, written, live);
            }
        }) >> RenderEnvironments.Usages.IterM(usage => {
            EnvironmentUse Read(RenderSettings settings) => EnvironmentUse.Of(settings, usage, RenderSettings.EnvironmentPurpose.Standard);
            return Changed(Read(prior), Read(applied), Read(current)).Map(row => row.Applied(current)).IfNone(unitIO);
        }) >> EffectList.Restore(prior, applied, current);

    internal static Option<T> Changed<T>(T prior, T applied, T current)
        => Conversions.Present(!Same(prior, applied) && Same(applied, current), prior);

    private static bool Same<T>(T left, T right)
        => (left, right) switch {
            (ArchivableDictionary a, ArchivableDictionary b) => a.Count == b.Count && string.Equals(a.Name, b.Name, StringComparison.Ordinal) && a.Version == b.Version
                && a.All(pair => b.TryGetValue(pair.Key, out object value) && Same(pair.Value, value)),
            (Array a, Array b) => StructuralComparisons.StructuralEqualityComparer.Equals(a, b),
            _ => Conversions.Same(left, right),
        };

    private static Fin<LanguageExt.Unit> Dictionary(ArchivableDictionary prior, ArchivableDictionary applied, RenderSettings current) {
        ArchivableDictionary live = current.AttachedDictionary;
        return Calls.Each(toSeq(prior.Keys.Concat(applied.Keys).Distinct(StringComparer.Ordinal)), (key, _) => {
            object? Value(ArchivableDictionary dictionary) => dictionary.TryGetValue(key, out object value) ? value : null;
            object? before = Value(prior);
            object? written = Value(applied);
            return Same(before, written) || !Same(written, Value(live)) ? unit
                : before is null ? current.UserDictionary.Erase(key) : current.UserDictionary.Put(key, before);
        }).Map(static _ => unit);
    }

    private sealed class Fields<T> : TypeShapeVisitor where T : class {
        private static readonly Seq<Func<T, T, T, Option<Action>>> s_members = ReflectionTypeShapeProvider.Default.GetTypeShape<T>() is IObjectTypeShape<T> shape
            ? toSeq(shape.Properties.Select(static property => property.Accept(new Fields<T>())).OfType<Func<T, T, T, Option<Action>>>()).Strict() : [];

        internal static void Restore(T prior, T applied, T current)
            => (s_members.Choose(read => read(prior, applied, current)) + (prior, applied, current) switch {
                (Sun before, Sun written, Sun live) => Changed(before.GetDateTime(DateTimeKind.Local), written.GetDateTime(DateTimeKind.Local), live.GetDateTime(DateTimeKind.Local))
                    .Map<Action>(value => () => live.SetDateTime(value, DateTimeKind.Local)).ToSeq()
                    + Changed(before.Vector, written.Vector, live.Vector).Filter(_ => before.ManualControlOn && live.ManualControlOn == written.ManualControlOn)
                        .Map<Action>(value => () => live.Vector = value).ToSeq(),
                _ => Seq<Action>(),
            }).Strict().Iter(static apply => apply());

        public override object? VisitProperty<TDeclaringType, TPropertyType>(IPropertyShape<TDeclaringType, TPropertyType> propertyShape, object? state = null)
            => propertyShape is IPropertyShape<T, TPropertyType> { HasGetter: true, IsGetterPublic: true, HasSetter: true, IsSetterPublic: true } property
                and not IPropertyShape<RenderSettings, TPropertyType> { Name: nameof(RenderSettings.BackgroundStyle) }
                and not IPropertyShape<Sun, TPropertyType> { Name: nameof(Sun.Vector) or nameof(Sun.Azimuth) or nameof(Sun.Altitude) }
                && property.AttributeProvider.GetCustomAttribute<ObsoleteAttribute>(inherit: true) is null ? Assign(property) : null;

        private static Func<T, T, T, Option<Action>> Assign<TValue>(IPropertyShape<T, TValue> property) {
            Getter<T, TValue> read = property.GetGetter();
            Setter<T, TValue> write = property.GetSetter();
            return (prior, applied, current) => (applied, current, property.Name) switch {
                (RenderSettings a, RenderSettings b, nameof(RenderSettings.UseViewportSize)) when a.ImageSize != b.ImageSize => None,
                (RenderSettings a, RenderSettings b, nameof(RenderSettings.RenderSource)) when RenderView.Of(a) != RenderView.Of(b) => None,
                (RenderChannels a, RenderChannels b, nameof(RenderChannels.Mode)) when !Same(a.CustomList, b.CustomList) => None,
                (Sun a, Sun b, nameof(Sun.ManualControlOn)) when a.ManualControlOn && a.Vector != b.Vector => None,
                _ => Changed(read(ref prior), read(ref applied), read(ref current)).Map<Action>(value => () => write(ref current, value)),
            };
        }
    }
}
