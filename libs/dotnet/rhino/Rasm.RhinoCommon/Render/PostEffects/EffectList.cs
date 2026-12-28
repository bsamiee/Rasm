using System.ComponentModel;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where the effects of a render are listed: settings of a document or a render, a section of the render window, or a saved frame, which takes no edit")]
public readonly union EffectListSource(RenderSettingsSource, EtoPostEffectCollapsibleSection, FrameFile) {
    public static implicit operator EffectListSource(RhinoDoc document) => (RenderSettingsSource)document;
}

public sealed record EffectEntry(Guid Id, string Name, PostEffectType Stage, bool On, bool Shown, bool Selected) {
    public bool Runs => Stage is PostEffectType.ToneMapping ? Selected : On && Shown;
}

public closed record ListEdit {
    public sealed record Switched(Guid Effect, bool On, bool Shown) : ListEdit;
    public sealed record Selected(Guid ToneMapper) : ListEdit;
    public sealed record Ordered(Seq<Guid> Effects) : ListEdit;
    public sealed record CopiedFrom(RenderSettings Settings) : ListEdit;

    public sealed record Parameter(Guid Effect, string Name, object Value) : ListEdit {
        internal Option<(CustomPostEffectAttribute Effect, Seq<RenderChannel> Needs)> Declared { get; init; }
    }

    [Description("The state of an effect of a plug-in, which also lists the effect where a document has not met it and asks for the channels it reads")]
    public static Fin<ListEdit> State<TEffect, TState>(TState state)
        where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => from effect in Conversions.Required(typeof(TEffect).GetCustomAttribute<CustomPostEffectAttribute>(), subject: typeof(TEffect))
           from definition in DefinedEffect<TEffect, TState>.PreparedDefinition()
           from edit in Try.lift(() => new Parameter(typeof(TEffect).GUID, EffectList.StateParameter, definition.Encoded(state)) { Declared = Some((effect, definition.Needs(state))) }).Run()
           select (ListEdit)edit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EffectList {
    internal const string StateParameter = "state";

    private const PostEffectType ToneMappingStage = (PostEffectType)rhino_post_effect_stage.tone_mapping;

    // --- [READS]

    public static IO<Seq<EffectEntry>> Read(EffectListSource source)
        => source switch {
            RenderSettingsSource settings => RenderSettingsSource.Read(settings, static rendering => Collected(rendering, static effects =>
                from held in Rows(effects)
                let selected = Selected(effects)
                select held.Map(data => new EffectEntry(data.Id, data.LocalName, data.Type, data.On, data.Shown, data.Id == selected)).Strict())),
            EtoPostEffectCollapsibleSection host => IO.lift(() => Listed(host)
                .Map(static effect => new EffectEntry(effect.Id, effect.LocalName, effect.PostEffectType, effect.On, effect.Shown, effect.IsSelected)).Strict()).OnMainThread,
            FrameFile file => IO.pure(file.Effects),
        };

    public static IO<Option<object>> Parameter(EffectListSource source, Guid effect, string name)
        => source switch {
            RenderSettingsSource settings => RenderSettingsSource.Read(settings, rendering => Collected(rendering, effects => Parameter<object>(effects, effect, name))),
            EtoPostEffectCollapsibleSection host => Running(host, effect).Map(listed => Param(listed, name)).OnMainThread,
            FrameFile file => IO.pure(file.Parameters.Find(effect).Bind(fields => fields.Find(name)).Map(static object (text) => text)),
        };

    public static IO<TState> State<TEffect, TState>(EffectListSource source)
        where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => from definition in IO.lift(DefinedEffect<TEffect, TState>.PreparedDefinition)
           from stored in Stored<TEffect, TState>(source)
           select stored.IfNone(() => source is FrameFile ? definition.Default : definition.Start);

    public static IO<Option<TState>> Stored<TEffect, TState>(EffectListSource source)
        where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => from definition in IO.lift(DefinedEffect<TEffect, TState>.PreparedDefinition)
           from found in Parameter(source, typeof(TEffect).GUID, StateParameter)
           from state in IO.lift(found.Traverse(value => Conversions.Cast<string>(value, typeof(TEffect)).Bind(definition.Decoded)).As())
           select state;

    private static HostEvent<uint> Changes
        => DocumentEvents.PropertiesChanged.Choose(static args => Optional(args.Document)
               .Filter(static document => !document.UndoActive && !document.RedoActive).Bind(Conversions.Serial))
           + DocumentEvents.UndoRedone.Choose(static change => Conversions.Present(change.Stepped, change.DocumentSerialNumber));

    public static HostEvent<Unit> Changed(RhinoDoc doc)
        => Changes.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).PerTurn().Signal();

    // --- [EDITS]

    [Description("The state of an effect in a document as something to read, follow and edit, one undo step for each edit")]
    public static StateSource<TState> Source<TEffect, TState>(RhinoDoc doc) where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => StateSource.Of(
            State<TEffect, TState>(doc),
            Changed(doc).Feed,
            commit => Commits.Commit(doc, commit.Name,
                    from current in State<TEffect, TState>(doc)
                    from next in IO.lift(commit.Change(current))
                    from written in Write<TEffect, TState>(doc, next)
                    select unit, echo: true)
                .Map(unit));

    [Description("Writes the state of an effect together with other settings of the render")]
    public static IO<Unit> Write<TEffect, TState>(RenderSettingsSource target, TState state, params Seq<Step<RenderSettings>> steps)
        where TEffect : DefinedEffect<TEffect, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull
        => IO.lift(ListEdit.State<TEffect, TState>(state)).Bind(edit => RenderSettingsSource.Edit(target, Staged(edit) + steps));

    public static IO<Unit> Edit(EffectListSource source, params Seq<ListEdit> edits)
        => source switch {
            RenderSettingsSource settings =>
                RenderSettingsSource.Edit(settings, Staged(edits)),
            EtoPostEffectCollapsibleSection host =>
                SectionModels.Write(host, Provider.PostEffects, _ => edits.IterM(edit => Written(source, host, edit))).OnMainThread,
            FrameFile => edits.IterM(edit => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (source, edit)))),
        };

    public static Seq<Step<RenderSettings>> Staged(params Seq<ListEdit> edits) {
        Seq<RenderChannel> channels = edits.Bind(static edit => edit is ListEdit.Parameter { Declared: var declared } ? declared.Map(static held => held.Needs).IfNone([]) : []);
        Step<RenderSettings> effects = RenderSettingsSource.Part(static held => held.PostEffects, edits.Map(Stepped));
        return channels.IsEmpty ? [effects] : [effects, ChannelRequest.Including(channels)];
    }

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
            ListEdit.Parameter { Declared: var declared } parameter => declared.Filter(static _ => Native.Available).Match(
                Some: held => Listed(effects, parameter, held.Effect),
                None: () => Data(effects, parameter.Effect).Bind(data => data.WriteParameter(parameter.Name, parameter.Value))),
            ListEdit.CopiedFrom { Settings: var other } => Collected(other, copied => Copied(effects, copied)),
        });

    internal static IO<Unit> OrderedLike(RenderSettings target, RenderSettings source) => Collected(source, prior => Collected(target, effects => OrderedLike(effects, prior)));

    private static IO<Unit> Copied(PostEffectCollection target, PostEffectCollection source) => IO.lift(() => target.CopyFrom(source)) >> OrderedLike(target, source);

    private static IO<Seq<PostEffectData>> Rows(PostEffectCollection effects) => Scopes.Acquired(Calls.Many(() => effects, minimum: 0));

    private static IO<Unit> OrderedLike(PostEffectCollection target, PostEffectCollection source)
        => Order(source).Bind(expected => Order(target).Bind(actual => expected == actual ? unitIO : Ordered(target, expected)));

    private static IO<Seq<Guid>> Order(PostEffectCollection effects) => Rows(effects).Map(static rows => rows.Map(static row => row.Id).Strict()).Bracket();

    private static IO<Unit> Ordered(PostEffectCollection effects, Seq<Guid> ids)
        => IO.lift(() => Calls.Each(ids, (id, index) => Fault.Unless(effects.MovePostEffectBefore(id, Guid.Empty), RhinoReason.Declined, id, index)).Map(static _ => unit));

    // --- [RESTORATION]

    internal static IO<Unit> Restore(RenderSettings prior, RenderSettings applied, RenderSettings current)
        => (from before in StackState.Open(prior)
            from written in StackState.Open(applied)
            from restored in before.Matches(written) ? unitIO : StackState.Open(current).Bind(live => live.Restore(before, written))
            select unit).Bracket();

    private sealed record StackState(
        PostEffectCollection Collection, Seq<Guid> Order, HashMap<Guid, (uint Data, bool On, bool Shown)> Effects, HashMap<rhino_post_effect_stage, Guid> Selection) {
        internal static IO<StackState> Open(RenderSettings settings)
            => from effects in use(Calls.Of(() => settings.PostEffects))
               from rows in Rows(effects)
               select new StackState(effects, rows.Map(static row => row.Id).Strict(),
                   toHashMap(rows.Map(static row => (row.Id, (row.DataCRC(0u), row.On, row.Shown)))),
                   toHashMap(toSeq(Enum.GetValues<rhino_post_effect_stage>()).Map(stage =>
                       (stage, effects.GetSelectedPostEffect((PostEffectType)stage, out Guid id) ? id : Guid.Empty))));

        internal bool Matches(StackState other) => Order == other.Order && Effects == other.Effects && Selection == other.Selection;

        internal IO<Unit> Restore(StackState before, StackState written)
            => Matches(written) ? Copied(Collection, before.Collection) :
                from ordered in RenderSettingsSource.Changed(before.Order, written.Order, Order)
                    .Filter(ids => ids.Count == Order.Count && ids.ForAll(Effects.ContainsKey)).Map(ids => Ordered(Collection, ids)).IfNone(unitIO)
                from selected in IO.lift(() => toSeq(Selection.Keys).Iter(stage => RenderSettingsSource.Changed(before.Selection[stage], written.Selection[stage], Selection[stage])
                    .Filter(id => id == Guid.Empty || Effects.ContainsKey(id)).Iter(id => Collection.SetSelectedPostEffect((PostEffectType)stage, id))))
                from changed in before.Order.Filter(id => Effects.ContainsKey(id) && written.Effects.Find(id).Exists(value => before.Effects[id] != value))
                    .IterM(id => Restore(id, before, written))
                select unit;

        private unsafe IO<Unit> Restore(Guid id, StackState before, StackState written)
            => Data(Collection, id).Bind(row => IO.lift(() => {
                RenderSettingsSource.Changed(before.Effects[id].On, written.Effects[id].On, row.On).Iter(on => row.On = on);
                RenderSettingsSource.Changed(before.Effects[id].Shown, written.Effects[id].Shown, row.Shown).Iter(shown => row.Shown = shown);
                return Native.Available ? Native.Value<byte>(id, _ => HostNative.rhino_post_effect_parameters_restore(
                    (ON_PostEffects*)CollectionPointer(Collection), (ON_PostEffects*)CollectionPointer(before.Collection), (ON_PostEffects*)CollectionPointer(written.Collection), id),
                    Collection, before.Collection, written.Collection).Map(static _ => unit) : unit;
            }));
    }

    // --- [WRITES]

    private static IO<Unit> Written(EffectListSource source, EtoPostEffectCollapsibleSection host, ListEdit edit)
        => edit switch {
            ListEdit.Parameter { Effect: var id, Name: var name, Value: var value } => Running(host, id).Bind(listed => Calls.Accepted(() => listed.SetParam(name, value))),
            ListEdit.Switched { Effect: var id, On: var on, Shown: var shown } => Running(host, id).Bind(listed => IO.lift(() => ignore((listed.On, listed.Shown) = (on, shown)))),
            ListEdit.Selected or ListEdit.Ordered or ListEdit.CopiedFrom => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (source, edit))),
        };

    private static unsafe IO<Unit> Listed(PostEffectCollection effects, ListEdit.Parameter parameter, CustomPostEffectAttribute effect)
        => IO.lift(() => Conversions.Cast<string>(parameter.Value, parameter.Effect).Bind(text =>
            Native.Value<Unit>(parameter.Effect, _ => Native.Sent(effect.Name, name => Native.Sent(parameter.Name, key => Native.Sent(text, value => {
                rhino_post_effect_parameter written = new() {
                    effect = parameter.Effect, effect_name = name, name = key, value = value,
                    on = effect.Styles.HasFlag(PostEffectStyles.DefaultOn), shown = effect.Styles.HasFlag(PostEffectStyles.DefaultShown),
                    stage = effect.PostEffectType switch {
                        PostEffectType.Early => rhino_post_effect_stage.early,
                        PostEffectType.ToneMapping => rhino_post_effect_stage.tone_mapping,
                        PostEffectType.Late => rhino_post_effect_stage.late,
                    },
                };
                return HostNative.rhino_post_effect_parameter_write((ON_PostEffects*)CollectionPointer(effects), &written);
            }))), effects)));

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint CollectionPointer(DocumentOrFreeFloatingBase collection);

    // --- [TONE_MAPPING]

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
                from synced in serials.Distinct().Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).IterM(changed => {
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
            from rows in effects.ChooseM(id => Parameter<string>(collection, id, StateParameter).Map(text => text.Map(value => (id, value))))
            select toHashMap(rows)));

    // --- [LOOKUP]

    private static readonly Seq<PostEffectType> s_stages = toSeq(Enum.GetValues<PostEffectType>());

    private static Seq<PostEffect> Listed(EtoPostEffectCollapsibleSection host) => s_stages.Bind(type => toSeq(host.GetPostEffects(type))).Strict();

    private static IO<PostEffect> Running(EtoPostEffectCollapsibleSection host, Guid id) => IO.lift(() => Conversions.Required(Listed(host).Find(listed => listed.Id == id), subject: id));

    private static Option<object> Param(PostEffect effect, string name) {
        object? value = null;
        return effect.GetParam(name, ref value) ? Optional(value) : None;
    }

    private static IO<T> Collected<T>(RenderSettings settings, Func<PostEffectCollection, IO<T>> body) => use(Calls.Of(() => settings.PostEffects)).Bind(body).Bracket();

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint FindPostEffect(PostEffectCollection collection, Guid id);

    private static IO<Option<PostEffectData>> Found(PostEffectCollection effects, Guid id)
        => Scopes.Acquired(Calls.Maybe(() => FindPostEffect(effects, id) == 0 ? null : effects.PostEffectDataFromId(id)));
    private static IO<PostEffectData> Data(PostEffectCollection effects, Guid id) => Found(effects, id).Bind(found => IO.lift(Conversions.Required(found, subject: id)));

    private static IO<Option<T>> Parameter<T>(PostEffectCollection effects, Guid id, string name) where T : notnull
        => Found(effects, id).Bind(data => data.Traverse(held => held.ReadParameter<T>(name)).As()).Map(static found => found.Flatten());
}
