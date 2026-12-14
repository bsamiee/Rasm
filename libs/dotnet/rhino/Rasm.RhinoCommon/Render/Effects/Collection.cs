using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Render.Views;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record EffectEntry {
    private EffectEntry(Guid id) => Id = id;

    public Guid Id { get; }
    public bool Runs => Switch(listed: static listed => listed.On && listed.Shown, selectable: static selectable => selectable.Selected);

    public sealed record Listed(Guid Id, bool On, bool Shown) : EffectEntry(Id);

    public sealed record Selectable(Guid Id, bool Selected) : EffectEntry(Id);

    internal static EffectEntry Of(PostEffectData data, Guid selected)
        => data.Type is PostEffectType.ToneMapping ? new Selectable(data.Id, data.Id == selected) : new Listed(data.Id, data.On, data.Shown);

    internal static EffectEntry Of(PostEffect effect)
        => effect.PostEffectType is PostEffectType.ToneMapping ? new Selectable(effect.Id, effect.IsSelected) : new Listed(effect.Id, effect.On, effect.Shown);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EffectList {

    // --- [ENTRIES]

    internal const string StateKey = "state";

    private const PostEffectType ToneMappingStage = PostEffectType.ToneMapping + 1;

    public static IO<Seq<EffectEntry>> Read(RenderSettings settings)
        => Within(settings, static (effects, held) =>
            from selected in IO.lift(() => ToneMapper(Conversions.Present(effects.GetSelectedPostEffect(ToneMappingStage, out Guid id), id)))
            select held.Map(data => EffectEntry.Of(data, selected)).Strict());

    public static IO<Seq<EffectEntry>> Read(RenderSettingsSource source) => RenderSettingsSource.Read(source, static scope => Read(scope.Settings));

    public static IO<Seq<EffectEntry>> Read(EtoPostEffectCollapsibleSection section) => IO.lift(() => Listed(section).Map(EffectEntry.Of).Strict());

    public static HostEvent<Unit> Changed(RhinoDoc doc) => Documents.PropertiesChanged.Documents().In(doc.RuntimeSerialNumber).Signal;

    // --- [STATE]

    public static IO<TState> State<TState>(RenderSettings settings, Guid effect, TState @default) where TState : notnull
        => Within(settings, (_, held) => held.Find(data => data.Id == effect).Match(
            Some: data => Recalled(ContentField.Unwrapped<string>(() => data.GetParameter(StateKey), StateKey), @default),
            None: () => IO.pure(@default)));

    public static IO<TState> State<TEffect, TState>(RenderSettingsSource source) where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => RenderSettingsSource.Read(source, static scope => State(scope.Settings, typeof(TEffect).GUID, TEffect.Definition.Default));

    public static IO<TState> State<TEffect, TState>(EtoPostEffectCollapsibleSection section) where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => Running(section, typeof(TEffect).GUID).Bind(static listed => Recalled(IO.lift(() => {
            object? value = null;
            return listed.GetParam(StateKey, ref value) ? Optional(value as string) : None;
        }), TEffect.Definition.Default));

    public static Fin<TState> State<TEffect, TState>(Rimage image) where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => image.State.Find(typeof(TEffect).GUID).Bind(static fields => fields.Find(StateKey)).Match(Some: Decoded<TState>, None: static () => TEffect.Definition.Default);

    public static IO<Unit> Tune<TEffect, TState>(RenderSettingsSource source, TState state) where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => RenderSettingsSource.Edit(source, scope => Edit(scope.Settings, [Tuned(typeof(TEffect).GUID, state)]));

    public static IO<Unit> Tune<TEffect, TState>(EtoPostEffectCollapsibleSection section, TState state) where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => SectionModels.Write(section, new ProviderId<IDisposable>(ProviderIds.RdkRenderingPostEffects), _ =>
            Running(section, typeof(TEffect).GUID).Bind(listed => Products.Accepted(() => listed.SetParam(StateKey, Encoded(state)))));

    // --- [EDITS]

    public static IO<Unit> Edit(RenderSettings settings, Seq<Step<PostEffectCollection>> steps)
        => (from effects in use(Products.Of(() => settings.PostEffects))
            from edited in Edits.Apply(Stage.InPlace<PostEffectCollection>(), effects, steps)
            select unit).Bracket();

    public static Step<PostEffectCollection> Shown(Guid effect, bool on, bool shown)
        => new(effects => Found(effects, effect).Map(data => {
            data.On = on;
            data.Shown = shown;
            return effects;
        }), (effect, on, shown));

    public static Step<PostEffectCollection> Selected(Guid effect)
        => new(effects => Found(effects, effect).Map(_ => {
            effects.SetSelectedPostEffect(ToneMappingStage, effect);
            return effects;
        }), effect);

    public static Step<PostEffectCollection> Ordered(Seq<Guid> ids)
        => new(effects => IO.lift(() => Products.Each(ids, (id, index) => Fault.Unless(effects.MovePostEffectBefore(id, Guid.Empty), RhinoReason.Declined, id, index))).Map(_ => effects), ids);

    public static Step<PostEffectCollection> Tuned<TState>(Guid effect, TState state) where TState : notnull
        => new(effects => Found(effects, effect).Bind(data => Products.Accepted(() => data.SetParameter(StateKey, Encoded(state)))).Map(_ => effects), effect);

    // --- [EXECUTION]

    private static readonly AtomHashMap<int, (PostEffect Effect, Func<string, bool> Holds, Func<string, bool> Accepts)> s_running =
        AtomHashMap<int, (PostEffect Effect, Func<string, bool> Holds, Func<string, bool> Accepts)>();

    internal static IO<Unit> Following
        => Documents.PropertiesChanged.Attach(static args => Synced(args.Document));

    internal static Unit Held(PostEffect effect, Func<string, bool> holds, Func<string, bool> accepts)
        => s_running.AddOrUpdate(effect.SerialNumber, (effect, holds, accepts));

    internal static Unit Released(PostEffect effect) => s_running.Remove(effect.SerialNumber);

    private static IO<Unit> Synced(RhinoDoc changed)
        => from running in IO.lift(static () => toSeq(s_running.Values).Strict())
           let effects = toHashSet(running.Map(static instance => instance.Effect.Id))
           from states in running.IsEmpty ? IO.pure(HashMap<Guid, string>()) : Stored(changed, effects)
           let candidates = running.Choose(instance => states.Find(instance.Effect.Id).Filter(text => !instance.Holds(text) && instance.Accepts(text)).Map(text => (Instance: instance, Text: text))).Strict()
           from others in candidates.IsEmpty
               ? IO.pure(Seq<HashMap<Guid, string>>())
               : IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()))
                   .Bind(documents => Products.Each(documents.Filter(doc => doc.RuntimeSerialNumber != changed.RuntimeSerialNumber).Map(doc => Stored(doc, effects))))
           from synced in Products.Each(candidates
               .Filter(row => !others.Exists(other => other.Find(row.Instance.Effect.Id).Exists(row.Instance.Holds)))
               .Map(static row => Products.Accepted(() => row.Instance.Effect.SetParam(StateKey, row.Text))))
           select unit;

    private static IO<HashMap<Guid, string>> Stored(RhinoDoc doc, HashSet<Guid> effects)
        => RenderSettingsSource.Read(doc, scope => Within(scope.Settings, (_, held) =>
            held.Filter(data => effects.Contains(data.Id))
                .TraverseM(static data => ContentField.Unwrapped<string>(() => data.GetParameter(StateKey), StateKey).Map(text => text.Map(stored => (data.Id, stored)))).As()
                .Map(static rows => toHashMap(rows.Somes()))));

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern uint RhinoDocumentId([UnsafeAccessorType("Rhino.Render.Rendering, RhinoCommon")] object rendering);

    // --- [CODECS]

    internal static string Encoded<TState>(TState state) where TState : notnull => JsonSerializer.Serialize(state, ArchivableDictionaries.Options);

    internal static Fin<TState> Decoded<TState>(string text) where TState : notnull
        => ArchivableDictionaries.Decoded(typeof(TState).Name, () => JsonSerializer.Deserialize<TState>(text, ArchivableDictionaries.Options));

    internal static Guid ToneMapper(Option<Guid> chosen) => chosen.Bind(Conversions.Present).IfNone(static () => PostEffectUuids.ToneMapper_Clamp);

    private static IO<TState> Recalled<TState>(IO<Option<string>> stored, TState @default) where TState : notnull
        => stored.Bind(text => IO.lift(text.Match(Some: Decoded<TState>, None: () => (Fin<TState>)@default)));

    // --- [SCOPES]

    private static readonly Seq<PostEffectType> s_stages = toSeq(Enum.GetValues<PostEffectType>());

    private static Seq<PostEffect> Listed(EtoPostEffectCollapsibleSection host) => s_stages.Bind(type => toSeq(host.GetPostEffects(type))).Strict();

    private static IO<PostEffect> Running(EtoPostEffectCollapsibleSection host, Guid id)
        => IO.lift(() => Conversions.Required(Listed(host).Find(listed => listed.Id == id), subject: id));

    private static IO<T> Within<T>(RenderSettings settings, Func<PostEffectCollection, Seq<PostEffectData>, IO<T>> body)
        => (from effects in use(Products.Of(() => settings.PostEffects))
            from held in Products.Acquired(Products.Many(() => effects, required: false))
            from value in body(effects, held)
            select value).Bracket();

    private static IO<PostEffectData> Found(PostEffectCollection effects, Guid id)
        => Products.Acquired(Products.Many(() => effects, required: false)).Bind(held => IO.lift(() => Conversions.Required(held.Find(data => data.Id == id), subject: id)));
}
