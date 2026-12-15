using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Widget(params Seq<WidgetPart> Parts) : Monoid<Widget> {
    public Option<Bound<Plane>> Frame { get; init; }
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;

    public static Widget Empty { get; } = new();

    public static implicit operator Widget(WidgetPart part) => new(part);

    public static Widget operator +(Widget left, Widget right) => left.Combine(right);

    public Widget Combine(Widget other)
        => (ReferenceEquals(this, Empty), ReferenceEquals(other, Empty)) switch {
            (true, _) => other,
            (_, true) => this,
            _ => new(Parts + other.Parts) { Frame = Frame | other.Frame, StyleSheet = StyleSheet.Combine(other.StyleSheet) },
        };

    public Widget Styled(WidgetStyleSheet sheet) => this with { StyleSheet = StyleSheet.Combine(sheet) };

    public Widget Under(params Seq<Motion> motions) => this with { Parts = Parts.Map(part => part with { Motions = motions + part.Motions, Origin = part.Origin }).Strict() };

    internal Seq<WidgetStyle> Styles => Parts.Map(part => WidgetStyleSheet.Base.Combine(StyleSheet)[part.Role, part.Series].Combine(part.Style));

    internal Seq<CameraPicture> Pictures => Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as CameraPicture));

    internal HashMap<Key, Point3d> Targets(ScalarScope scope) => toHashMap(Parts.Choose(part => part.Keyed.Map(key => (key, part.Anchor(scope)))));
}

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);

    public bool Captured { get; init; }
}

public closed record WidgetSource<TState> where TState : notnull {
    public sealed record State(StateSource<TState> Source, Residence Residence) : WidgetSource<TState> {
        public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);
        public IO<HashSet<Key>> Locked { get; init; } = IO.pure(HashSet<Key>());
        public ObjectResponses<TState> Responses { get; init; } = new();
        public bool Follows { get; init; }
        public Atom<Option<Key>> Hovered { get; init; } = Atom(Option<Key>.None);
        public Option<Func<Option<TState>, IO<Unit>>> Drafted { get; init; }
        public Atom<Option<SolvedTheme>> Theme { get; init; } = Atom(Option<SolvedTheme>.None);
    }

    public sealed record Following(CustomObjectDefinition<TState> Objects) : WidgetSource<TState>;
}

public sealed record ShownWidget(IO<BoundingBox> Bounds, WidgetNeeds Unserved) {
    internal rasm_rhino_handle Handle { get; init; }
    public IO<HashMap<Key, Point3d>> Targets { get; init; } = IO.pure(HashMap<Key, Point3d>());
    internal Func<DisplayPipeline, IO<Unit>> Painted { get; init; } = static _ => unitIO;
    internal Func<RhinoDoc, Line, IO<Unit>> Pressed { get; init; } = static (_, _) => unitIO;

    // --- [DRAWING]

    public unsafe IO<Unit> Draw(DisplayPipeline pipeline)
        => Native.Available && Handle.pool is not 0u
            ? Native.Call<Unit>(pipeline.Viewport.Id, (session, _) => HostNative.rasm_rhino_display_list_draw(session, Handle, (void*)Interop.NativeNonConstPointer(pipeline)))
            : Painted(pipeline);

    // --- [SESSIONS]

    public static unsafe IO<Unit> Focus(RhinoDoc doc)
        => Native.Available
            ? Native.Call<Unit>(doc.RuntimeSerialNumber, (session, _) => HostNative.rasm_rhino_host_focus(session, doc.RuntimeSerialNumber))
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, nameof(Focus)));

    public static unsafe IO<Seq<ShownWidget>> Of(RhinoDoc doc, Guid associated)
        => Native.Available
            ? from read in IO.lift(static () => new StrongBox<Fin<Seq<rasm_rhino_handle>>>(Fault.Of(RhinoReason.Missing, nameof(Of))))
              from called in Native.Call<Unit>(associated, (session, _) => Delivered(read, session, new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = associated }))
              from handles in IO.lift(read.Value)
              select handles.Map(handle => new ShownWidget(Native.Call<BoundingBox>(handle, (session, bounds) => HostNative.rasm_rhino_display_list_bounds_read(session, handle, bounds)), WidgetNeeds.None) {
                  Handle = handle,
              })
            : IO.fail<Seq<ShownWidget>>(Fault.Of(RhinoReason.Unavailable, nameof(Of)));

    private static unsafe rasm_rhino_status Delivered(StrongBox<Fin<Seq<rasm_rhino_handle>>> read, rasm_rhino_session* session, rasm_rhino_object owner)
        => (read.Value = Native.Rows<rasm_rhino_handle, rasm_rhino_handle>(owner.id, static handle => handle, rows => HostNative.rasm_rhino_host_widgets_read(session, owner, *rows)))
            .Match(Succ: static _ => rasm_rhino_status.done, Fail: static _ => rasm_rhino_status.declined);
}

public sealed record WidgetDefinition<TState>(Func<WidgetState<TState>, Widget> Of) where TState : notnull {
    public Seq<Command<TState>> Commands { get; init; }

    // --- [SHOWING]

    public IO<ShownWidget> Show(WidgetSource<TState> source)
        => source switch {
            WidgetSource<TState>.State state => Shown(state, None),
            WidgetSource<TState>.Following following => Hosts.Following.Show(this, following),
        };

    internal IO<ShownWidget> Shown(WidgetSource<TState>.State source, Option<CustomObjectDefinition<TState>> objects)
        => from document in IO.lift(source.Residence.Document)
           from store in Products.Acquired(Store<TState>.Open(source.Source))
           from made in atomIO(HashMap<object, Seq<GeometryBase>>())
           from running in atomIO(HashMap<object, ForkIO<Unit>>())
           from retired in atomIO(Seq<GeometryBase>())
           from released in Products.Released(() => (toSeq(made.Value.Values).Bind(static geometry => geometry) + retired.Value).Iter(static geometry => geometry.Dispose()))
           from refresh in atomIO(unitIO)
           from pictures in atomIO(Seq<CameraPicture>())
           let refreshed = IO.lift(() => refresh.Value).Bind(static held => held)
           let defined = Defined(source, document, store, (made, running, retired), refreshed).Bind(held => pictures.SwapIO(_ => held.Widget.Pictures).Map(_ => held))
           from first in defined
           from presence in source.Presence
           let needs = source.Residence.Needs(first.Widget, presence, source.Responses.GripsDeleted.IsSome)
           from hosted in Native.Available && (needs is not WidgetNeeds.None || source.Residence is Residence.Drawn)
               ? DisplayList.Open(source, document, defined, objects)
               : source.Residence switch {
                   Residence.DocumentObject or Residence.Unselectable => IO.fail<(ShownWidget Shown, IO<Unit> Refreshed)>(Fault.Of(RhinoReason.Unavailable, needs)),
                   Residence.Grips => GripHost<TState>.Open(source, document, defined, needs, objects),
                   Residence.Overlay or Residence.Drawn => OverlayHost<TState>.Open(source, document, defined, needs),
               }
           from wired in refresh.SwapIO(_ => hosted.Refreshed)
           from drawn in CameraPicture.Shown(pictures, document)
           from watched in (HostEvent.Of(store.Changed).Signal
                   + DocumentEvents.PropertiesChanged.In(document).Signal
                   + DocumentEvents.UnitsChanged.In(document).Signal
                   + RhinoAppearance.Changed
                   + HostEvent.Of(source.Hovered).Signal
                   + HostEvent.Of(source.Theme).Signal)
               .PerTurn
               .Within(_ => hosted.Refreshed)
           from drafted in source.Drafted.Traverse(draft => Drafts(draft, store)).As()
           from pressed in Answered(source.Source, store)
           select hosted.Shown;

    private IO<(Widget Widget, WidgetState<TState> State)> Defined(
        WidgetSource<TState>.State source,
        RhinoDoc document,
        Store<TState> store,
        (Atom<HashMap<object, Seq<GeometryBase>>> Made, Atom<HashMap<object, ForkIO<Unit>>> Running, Atom<Seq<GeometryBase>> Retired) builds,
        IO<Unit> refreshed)
        => from snapshot in store.Now
           from units in DocumentUnits.Read(document)
           from theme in source.Theme.ValueIO
           from locked in source.Locked
           from hovered in source.Hovered.ValueIO
           let state = new WidgetState<TState>(snapshot, source.Source.Write, locked, document, units, theme)
           let widget = snapshot.Targets.IsEmpty ? Widget.Empty : Of(state)
           from resolved in Built(widget, document, units.Tolerances, builds, refreshed)
           select (Hovered(resolved, hovered), state);

    private static Widget Hovered(Widget widget, Option<Key> hovered)
        => hovered.Match(
            Some: key => widget with {
                Parts = widget.Parts.Map(part => part.Keyed == Some(key)
                    ? part with { Style = part.Style.Combine(WidgetStyleSheet.Base.Combine(widget.StyleSheet)[part.Role, part.Series].States.Find(WidgetStyleState.Hover).IfNone(WidgetStyle.Empty)) }
                    : part).Strict(),
            },
            None: () => widget);

    // --- [BUILDS]

    private static IO<Widget> Built(
        Widget widget,
        RhinoDoc document,
        Tolerances tolerances,
        (Atom<HashMap<object, Seq<GeometryBase>>> Made, Atom<HashMap<object, ForkIO<Unit>>> Running, Atom<Seq<GeometryBase>> Retired) builds,
        IO<Unit> refreshed)
        => from disposed in builds.Retired.ValueIO.Bind(held => IO.lift(() => held.Iter(static geometry => geometry.Dispose())))
           let wanted = toSeq(widget.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Built)).DistinctBy(static built => built.Identity))
           let identities = toHashSet(wanted.Map(static built => built.Identity))
           from stale in builds.Running.ValueIO.Map(running => toSeq(running).Filter(row => !identities.Contains(row.Key)))
           from cancelled in stale.Traverse(static row => row.Value.Cancel).As()
           from forked in wanted.Filter(built => !builds.Made.Value.ContainsKey(built.Identity) && !builds.Running.Value.ContainsKey(built.Identity))
               .Traverse(built => Products.Forked(
                       built.Make(new Conditions(tolerances) { Fidelity = Fidelity.Draft })
                           .Bind(geometry => builds.Made.SwapIO(made => made.AddOrUpdate(built.Identity, geometry)))
                           .Bind(_ => refreshed))
                   .Map(fork => (built.Identity, Fork: fork)))
               .As()
           from tracked in builds.Running.SwapIO(running => forked.Fold(running.RemoveRange(stale.Map(static row => row.Key)), static (held, row) => held.AddOrUpdate(row.Identity, row.Fork)))
           from made in builds.Made.ValueIO
           let prior = toSeq(made).Filter(row => !identities.Contains(row.Key)).Map(static row => row.Value).Last.IfNone(Seq<GeometryBase>())
           let replaced = wanted.ForAll(built => made.ContainsKey(built.Identity))
           from kept in builds.Made.SwapIO(held => replaced ? toHashMap(toSeq(held).Filter(row => identities.Contains(row.Key))) : held)
           from retiring in builds.Retired.SwapIO(_ => replaced ? toSeq(made).Filter(row => !identities.Contains(row.Key)).Bind(static row => row.Value) : Seq<GeometryBase>())
           select widget with {
               Parts = widget.Parts.Map(part => part with {
                   Primitives = part.Primitives.Bind(primitive => primitive switch {
                       Primitive.Built { Identity: var identity } => made.Find(identity).IfNone(prior).Map(static geometry => (Primitive)new Primitive.Geometry(geometry)),
                       _ => Seq(primitive),
                   }),
               }).Strict(),
           };

    // --- [DRAFTS]

    private static IO<Unit> Drafts(Func<Option<TState>, IO<Unit>> drafted, Store<TState> store)
        => from drafting in atomIO(false)
           from followed in HostEvent.Of(store.Changed).Within(snapshot =>
               from prior in drafting.ValueIO
               from held in drafting.SwapIO(_ => snapshot.Held.IsSome)
               from sent in (prior, held) switch {
                   (_, true) => drafted(snapshot.Targets.Head),
                   (true, false) => drafted(None),
                   (false, false) => unitIO,
               }
               select unit)
           select unit;

    // --- [COMMANDS]

    private IO<Unit> Answered(StateSource<TState> source, Store<TState> store)
        => Commands.IsEmpty
            ? unitIO
            : HeldKeys.Pressed.Within(key =>
                from held in HeldKeys.Read
                from snapshot in store.Now
                let struck = Seq((HeldKey.Command, KeyModifiers.Primary), (HeldKey.Option, KeyModifiers.Option), (HeldKey.Shift, KeyModifiers.Shift), (HeldKey.Control, KeyModifiers.Control))
                    .Filter(row => held.HasFlag(row.Item1))
                    .Fold(KeyModifiers.None, static (modifiers, row) => modifiers | row.Item2)
                from ran in snapshot.Targets.Head.Map(state => Commands
                        .Filter(command => command.Shown(state) && command.Ready(state).IsSucc && command.Keys.Exists(keys => keys with { Key = (ConsoleKey)(int)key, Modifiers = struck } == keys))
                        .Traverse(command => command.Read(new Pressing(source, state)))
                        .As()
                        .Map(static _ => unit))
                    .IfNone(unitIO)
                select ran);

    private sealed record Pressing(StateSource<TState> Source, TState State) : CommandReader<TState, IO<Unit>> {
        public override IO<Unit> Read(Update<TState> change) => Source.Write(new Commit<TState>(change.Name.IfNone(typeof(TState).Name), change.Apply));

        public override IO<Unit> Read(Operation<TState> effect) => IO.lift(effect.Effect(State)).Bind(static run => run);

        public override IO<Unit> Read<T>(Offer<TState, T> offer)
            => offer.Offered(State).Head.Map(item => Source.Write(new Commit<TState>(offer.Name.IfNone(typeof(TState).Name), state => offer.Apply(state, item)))).IfNone(unitIO);
    }
}

public sealed record WidgetRequest<TState>(WidgetDefinition<TState> Definition, TState Initial) : Request<TState> where TState : notnull {
    private const string Finished = "Press Enter when done";

    public StateSource<TState> Source { get; init; } = StateSource.Held(Initial);

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered)
        => (from shown in Definition.Show(new WidgetSource<TState>.State(Source, new Residence.Overlay { Document = Some(doc) }))
            from answer in Asking(doc, asked, answered, shown)
            select answer).Bracket();

    internal IO<TState> Asked(RhinoDoc doc) => Prompt.Of(Finished, this).Ask(doc);

    private IO<T> Asking<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, ShownWidget shown)
        => asked.Run<GetPoint>(
            doc,
            static () => new GetPoint(),
            static (getter, _) => IO.lift(() => getter.AcceptNothing(true)).Map(_ => getter.Get(onMouseUp: false)),
            getter => [
                new Route<T>(GetResult.Nothing, Source.Read.Bind(states => IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))).Bind(answered)),
                new Route<T>(GetResult.Point, Optional(getter.View()).ToFin(Fault.Of(RhinoReason.Missing, nameof(GetPoint.View)))
                    .Bind(view => view.ActiveViewport.GetFrustumLine(getter.Point2d().X, getter.Point2d().Y, out Line line) ? Fin.Succ(line) : Fault.Of(RhinoReason.Declined, getter.Point2d()))
                    .Match(Succ: line => shown.Pressed(doc, line), Fail: IO.fail<Unit>)
                    .Bind(_ => Asking(doc, asked, answered, shown))),
            ]);
}
