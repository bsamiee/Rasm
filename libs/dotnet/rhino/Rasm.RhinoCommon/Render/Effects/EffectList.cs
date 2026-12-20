using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Render.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record EffectListSource {
    public sealed record Settings(RenderSettingsSource Source) : EffectListSource;
    public sealed record Section(EtoPostEffectCollapsibleSection Host) : EffectListSource;
    public sealed record File(FrameFile Value) : EffectListSource;

    public static implicit operator EffectListSource(RenderSettingsSource source) => new Settings(source);

    public static implicit operator EffectListSource(RhinoDoc document) => new Settings(document);
}

public sealed record EffectEntry(Guid Id, string Name, PostEffectType Stage, bool On, bool Shown, bool Selected) {
    public bool Runs => Stage is PostEffectType.ToneMapping ? Selected : On && Shown;
}

public closed record ListEdit {
    public sealed record Switched(Guid Effect, bool On, bool Shown) : ListEdit;
    public sealed record Selected(Guid ToneMapper) : ListEdit;
    public sealed record Ordered(Seq<Guid> Effects) : ListEdit;
    public sealed record Parameter(Guid Effect, string Name, object Value) : ListEdit;
    internal sealed record StateParameter(Guid Effect, PostEffectType Stage, string Name, PostEffectStyles Styles, string Encoded) : ListEdit;
    public sealed record CopiedFrom(RenderSettings Settings) : ListEdit;

    public static Fin<ListEdit> State<TEffect, TState>(TState state)
        where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => from effect in Conversions.Required(typeof(TEffect).GetCustomAttribute<CustomPostEffectAttribute>(), subject: typeof(TEffect))
           from definition in DefinedEffect<TEffect, TState>.PreparedDefinition()
           from encoded in Try.lift(() => EffectList.Encoded(state, definition.Codec)).Run()
           select (ListEdit)new StateParameter(typeof(TEffect).GUID, effect.PostEffectType, effect.Name, effect.Styles, encoded);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EffectList {

    // --- [CONSTANTS]

    internal const string StateParameter = "state";

    private const PostEffectType ToneMappingStage = (PostEffectType)rhino_post_effect_stage.tone_mapping;

    // --- [READS]

    public static IO<Seq<EffectEntry>> Read(EffectListSource source)
        => source switch {
            EffectListSource.Settings { Source: var settings } => RenderSettingsSource.Read(settings, static rendering => Collected(rendering, static effects =>
                from held in Scopes.Acquired(Calls.Many(() => effects, minimum: 0))
                let selected = Selected(effects)
                select held.Map(data => new EffectEntry(data.Id, data.LocalName, data.Type, data.On, data.Shown, data.Id == selected)).Strict())),
            EffectListSource.Section { Host: var host } => IO.lift(() => Listed(host)
                .Map(static effect => new EffectEntry(effect.Id, effect.LocalName, effect.PostEffectType, effect.On, effect.Shown, effect.IsSelected)).Strict()).OnMainThread,
            EffectListSource.File { Value: var file } => IO.pure(file.Effects),
        };

    public static IO<Option<object>> Parameter(EffectListSource source, Guid effect, string name)
        => source switch {
            EffectListSource.Settings { Source: var settings } => RenderSettingsSource.Read(settings, rendering => Collected(rendering, effects => Parameter<object>(effects, effect, name))),
            EffectListSource.Section { Host: var host } => Running(host, effect).Map(listed => Param(listed, name)).OnMainThread,
            EffectListSource.File { Value: var file } => IO.pure(file.Parameters.Find(effect).Bind(fields => fields.Find(name)).Map(static object (text) => text)),
        };

    public static IO<TState> State<TEffect, TState>(EffectListSource source)
        where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => from definition in IO.lift(DefinedEffect<TEffect, TState>.PreparedDefinition)
           from found in Parameter(source, typeof(TEffect).GUID, StateParameter)
           from state in IO.lift(found.Map(value => Conversions.Cast<string>(value, typeof(TEffect)).Bind(text => Decoded(text, definition.Codec)))
               .IfNone(() => definition.Default))
           select state;

    private static HostEvent<uint> Changes
        => DocumentEvents.PropertiesChanged.Choose(static args => Optional(args.Document)
               .Filter(static document => !document.UndoActive && !document.RedoActive).Bind(Conversions.Serial))
           + DocumentEvents.UndoRedone.Choose(static args => Conversions.Present(args.IsEndUndo || args.IsEndRedo, args.DocumentSerialNumber));

    public static HostEvent<Unit> Changed(RhinoDoc doc)
        => Changes.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).PerTurn().Signal();

    // --- [EDITS]

    public static IO<Unit> Edit(EffectListSource source, params Seq<ListEdit> edits)
        => source switch {
            EffectListSource.Settings { Source: var settings } =>
                RenderSettingsSource.Edit(settings, Staged(edits)),
            EffectListSource.Section { Host: var host } =>
                SectionModels.Write(host, Provider.PostEffects, _ => edits.IterM(edit => Written(source, host, edit))).OnMainThread,
            EffectListSource.File => edits.MapM(edit => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (source, edit)))).Map(static _ => unit),
        };

    internal static Step<RenderSettings> Staged(params Seq<ListEdit> edits)
        => RenderSettingsSource.Part(static held => held.PostEffects, edits.Map(Stepped));

    private static Step<PostEffectCollection> Stepped(ListEdit edit)
        => Step.Write<PostEffectCollection>(effects => edit switch {
            ListEdit.Switched { Effect: var id, On: var on, Shown: var shown } =>
                Data(effects, id).Bind(data => IO.lift(() => ignore((data.On, data.Shown) = (on, shown)))),
            ListEdit.Selected { ToneMapper: var id } =>
                from data in Data(effects, id)
                let stage = data.Type
                from valid in IO.lift(Fault.Unless(stage is PostEffectType.ToneMapping, RhinoReason.Mismatched, (id, stage)))
                from selected in IO.lift(() => effects.SetSelectedPostEffect(ToneMappingStage, id))
                select unit,
            ListEdit.Ordered { Effects: var ids } => Ordered(effects, ids),
            ListEdit.Parameter { Effect: var id, Name: var name, Value: var value } => Data(effects, id).Bind(data => new ParameterOwner.Effect(data).Write(name, value)),
            ListEdit.StateParameter state => Stated(effects, state),
            ListEdit.CopiedFrom { Settings: var other } => Collected(other, copied => IO.lift(() => effects.CopyFrom(copied)) >> OrderedLike(effects, copied)),
        });

    internal static IO<Unit> OrderedLike(RenderSettings target, RenderSettings source) => Collected(source, prior => Collected(target, effects => OrderedLike(effects, prior)));

    internal static IO<Unit> Restore(RenderSettings prior, RenderSettings applied, RenderSettings current) {
        static IO<Seq<(Guid Id, uint State, bool Selected)>> States(RenderSettings settings) => Collected(settings, effects =>
            from data in Scopes.Acquired(Calls.Many(() => effects, minimum: 0))
            let selected = Selected(effects)
            select data.Map(row => (row.Id, row.DataCRC(0u), row.Id == selected)).Strict());

        return from before in States(prior)
               from written in States(applied)
               from restored in before == written ? unitIO : States(current).Bind(live => live == written
                   ? Staged(new ListEdit.CopiedFrom(prior)).Run(current).Map(unit) : unitIO)
               select unit;
    }

    private static IO<Unit> OrderedLike(PostEffectCollection target, PostEffectCollection source)
        => Order(source).Bind(expected => Order(target).Bind(actual => expected == actual ? unitIO : Ordered(target, expected)));

    private static IO<Seq<Guid>> Order(PostEffectCollection effects) => Scopes.Acquired(Calls.Many(() => effects, minimum: 0)).Map(static rows => rows.Map(static row => row.Id).Strict()).Bracket();

    private static IO<Unit> Ordered(PostEffectCollection effects, Seq<Guid> ids)
        => IO.lift(() => Calls.Each(ids, (id, index) => Fault.Unless(effects.MovePostEffectBefore(id, Guid.Empty), RhinoReason.Declined, id, index)).Map(static _ => unit));

    private static IO<Unit> Written(EffectListSource source, EtoPostEffectCollapsibleSection host, ListEdit edit)
        => edit switch {
            ListEdit.Parameter { Effect: var id, Name: var name, Value: var value } => Running(host, id).Bind(listed => Calls.Accepted(() => listed.SetParam(name, value))),
            ListEdit.StateParameter { Effect: var id, Encoded: var value } => Running(host, id).Bind(listed => Calls.Accepted(() => listed.SetParam(StateParameter, value))),
            ListEdit.Switched { Effect: var id, On: var on, Shown: var shown } => Running(host, id).Bind(listed => IO.lift(() => ignore((listed.On, listed.Shown) = (on, shown)))),
            ListEdit.Selected or ListEdit.Ordered or ListEdit.CopiedFrom => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (source, edit))),
        };

    private static unsafe IO<Unit> Stated(PostEffectCollection effects, ListEdit.StateParameter state)
        => iff(IO.lift(static () => Native.Available),
            IO.lift(() => Native.Value<byte>(state.Effect, _ => Native.Sent(state.Name, name => Native.Sent(StateParameter, key => Native.Sent(state.Encoded, value =>
                HostNative.rhino_post_effect_parameter_write((void*)CollectionPointer(effects), state.Stage switch {
                    PostEffectType.Early => rhino_post_effect_stage.early,
                    PostEffectType.ToneMapping => rhino_post_effect_stage.tone_mapping,
                    PostEffectType.Late => rhino_post_effect_stage.late,
                }, state.Effect, name, new() { key = key, value = value }, state.Styles.HasFlag(PostEffectStyles.DefaultOn),
                    state.Styles.HasFlag(PostEffectStyles.DefaultShown))))), effects)).Map(unit),
            Data(effects, state.Effect).Bind(data => new ParameterOwner.Effect(data).Write(StateParameter, state.Encoded))).As();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint CollectionPointer(DocumentOrFreeFloatingBase collection);

    // --- [CODECS]

    internal static string Encoded<T>(T state, JsonTypeInfo<T> codec) where T : notnull => JsonSerializer.Serialize(state, codec);

    internal static Fin<T> Decoded<T>(string text, JsonTypeInfo<T> codec) where T : notnull => DictionaryCodec.Decoded(typeof(T).Name, () => JsonSerializer.Deserialize(text, codec));

    internal static Guid ToneMapper(Option<Guid> chosen) => chosen.Bind(Conversions.Present).IfNone(static () => PostEffectUuids.ToneMapper_Clamp);

    private static Guid Selected(PostEffectCollection effects)
        => ToneMapper(Conversions.Present(effects.GetSelectedPostEffect(ToneMappingStage, out Guid id), id));

    internal static IO<(Option<float> Gamma, Guid ToneMapper)> Workflow(RhinoDoc doc)
        => RenderSettingsSource.Read(doc, static settings =>
            (from workflow in use(() => settings.LinearWorkflow)
             from effects in use(Calls.Of(() => settings.PostEffects))
             select (Gamma: Conversions.Present(workflow.PostProcessGammaOn, workflow.PostProcessGamma), ToneMapper: Selected(effects))).Bracket());

    // --- [INSTANCES]

    private static readonly AtomHashMap<int, (Guid Effect, Func<Option<Guid>> Rendering, Func<Guid, Option<string>, IO<Unit>> Refresh)> s_running =
        AtomHashMap<int, (Guid, Func<Option<Guid>>, Func<Guid, Option<string>, IO<Unit>>)>();

    internal static IO<Unit> Following
        => when(IO.lift(static () => Native.Available),
            Changes.PerTurn().Within(static serials =>
                from running in IO.lift(static () => toSeq(s_running.Values).Choose(static instance =>
                    instance.Rendering().Map(id => (Rendering: id, instance.Effect, instance.Refresh))).Strict())
                from sessions in Calls.Each(running.Map(static row => row.Rendering).Distinct().Map(RenderSession.Find))
                let owners = toHashMap(sessions.Somes().Choose(static session => session.Document.Map(doc => (session.Id, doc.RuntimeSerialNumber))))
                let grouped = running.Choose(row => owners.Find(row.Rendering).Map(serial => (Serial: serial, Row: row)))
                    .ToLookup(static row => row.Serial, static row => row.Row)
                from synced in serials.Distinct().Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).MapM(changed => {
                    Seq<(Guid Rendering, Guid Effect, Func<Guid, Option<string>, IO<Unit>> Refresh)> matching = toSeq(grouped[changed.RuntimeSerialNumber]);
                    return matching.IsEmpty ? unitIO : Stored(changed, matching.Map(static row => row.Effect).Distinct())
                        .Bind(states => Calls.Each(matching.Map(row => row.Refresh(row.Rendering, states.Find(row.Effect))))).Map(unit);
                })
                select unit)).As().Scoped();

    internal static Unit Held(PostEffect effect, Func<Option<Guid>> rendering, Func<Guid, Option<string>, IO<Unit>> refresh)
        => s_running.AddOrUpdate(effect.SerialNumber, (effect.Id, rendering, refresh));

    internal static Unit Released(PostEffect effect) => s_running.Remove(effect.SerialNumber);

    private static IO<HashMap<Guid, string>> Stored(RhinoDoc doc, Seq<Guid> effects)
        => RenderSettingsSource.Read(doc, settings => Collected(settings, collection =>
            from rows in effects.MapM(id => Parameter<string>(collection, id, StateParameter).Map(text => text.Map(value => (id, value))))
            select toHashMap(rows.Somes())));

    // --- [SCOPES]

    private static readonly Seq<PostEffectType> s_stages = toSeq(Enum.GetValues<PostEffectType>());

    private static Seq<PostEffect> Listed(EtoPostEffectCollapsibleSection host) => s_stages.Bind(type => toSeq(host.GetPostEffects(type))).Strict();

    private static IO<PostEffect> Running(EtoPostEffectCollapsibleSection host, Guid id) => IO.lift(() => Conversions.Required(Listed(host).Find(listed => listed.Id == id), subject: id));

    private static Option<object> Param(PostEffect effect, string name) {
        object? value = null;
        return effect.GetParam(name, ref value) ? Optional(value) : None;
    }

    private static IO<T> Collected<T>(RenderSettings settings, Func<PostEffectCollection, IO<T>> body) => use(Calls.Of(() => settings.PostEffects)).Bind(body).Bracket();

    private static IO<Option<PostEffectData>> Found(PostEffectCollection effects, Guid id) => Scopes.Acquired(Calls.Maybe(() => effects.PostEffectDataFromId(id)));
    private static IO<PostEffectData> Data(PostEffectCollection effects, Guid id) => Found(effects, id).Bind(found => IO.lift(Conversions.Required(found, subject: id)));

    private static IO<Option<T>> Parameter<T>(PostEffectCollection effects, Guid id, string name) where T : notnull
        => Found(effects, id).Bind(data => data.Traverse(held => new ParameterOwner.Effect(held).Read<T>(name)).As()).Map(static found => found.Flatten());
}
