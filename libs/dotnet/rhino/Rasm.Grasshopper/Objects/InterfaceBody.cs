using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Tooltip;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Eto.Input;
using Rasm.Eto.Panes;
using Rasm.Eto.Rendering;
using Rasm.Eto.Styling;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IStateHost {
    public Fin<StateSource<TState>> State<TState>() where TState : notnull;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Solved<TInput, TOutput>(TInput Input, Option<TOutput> Output) where TInput : notnull where TOutput : notnull {
    public Progress Progress { get; init; } = new Progress.Done();
    public Seq<Message> Notices { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InterfaceBody {
    private static readonly Key s_input = new Key.Named(nameof(Solved<,>.Input));
    private static readonly Seq<Key> s_results = [
        new Key.Named(nameof(Solved<,>.Output)), new Key.Named(nameof(Solved<,>.Progress)), new Key.Named(nameof(Solved<,>.Notices)),
    ];

    public static Body Of<TInput, TOutput>(TimeProvider clock, params Seq<Group<Solved<TInput, TOutput>>> groups) where TInput : notnull where TOutput : notnull
        => Of(clock, static owner => State<TInput, TOutput>(owner), groups);

    public static Body Of<TInput, TOutput>(TimeProvider clock, Interface<Solved<TInput, TOutput>> declaration) where TInput : notnull where TOutput : notnull
        => Of(clock, declaration, static owner => State<TInput, TOutput>(owner));

    public static Body Of<TState>(TimeProvider clock, params Seq<Group<TState>> groups) where TState : notnull
        => Of(clock, State<TState>, groups);

    public static Body Of<TState>(TimeProvider clock, Interface<TState> declaration) where TState : notnull
        => Of(clock, declaration, State<TState>);

    public static Body Of<TState>(TimeProvider clock, Interface<TState> declaration, Func<IDocumentObject, Fin<StateSource<TState>>> state) where TState : notnull
        => new(owner => Faced(clock, owner, () => state(owner), declaration));

    private static Body Of<TState>(TimeProvider clock, Func<IDocumentObject, Fin<StateSource<TState>>> state, Seq<Group<TState>> groups) where TState : notnull
        => new(owner => Faced(clock, owner, () => state(owner), Declared(owner, groups)));

    public static Fin<StateSource<Solved<TInput, TOutput>>> State<TInput, TOutput>(IDocumentObject owner, Func<Port, Option<Site>>? focus = null)
        where TInput : notnull where TOutput : notnull
        => Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId).Map(host => Solving<TInput, TOutput>(host.Host, focus));

    public static Fin<StateSource<TState>> State<TState>(IDocumentObject owner) where TState : notnull
        => owner switch {
            IStateHost host => host.State<TState>(),
            IParameter<TState> parameter => Persisted(parameter),
            _ => Fault.Of(RhinoReason.Mismatched, (owner.Nomen.Name, typeof(TState))),
        };

    internal static BodyFace Faced<TState>(TimeProvider clock, IDocumentObject owner, Fin<StateSource<TState>> source, Seq<Group<TState>> groups) where TState : notnull
        => Faced(clock, owner, () => source, Declared(owner, groups));

    private static Interface<TState> Declared<TState>(IDocumentObject owner, Seq<Group<TState>> groups) where TState : notnull
        => new(new Tool<TState>(owner.Nomen.Name, groups)) { Collapses = false };

    private static BodyFace Faced<TState>(TimeProvider clock, IDocumentObject owner, Func<Fin<StateSource<TState>>> source, Interface<TState> declaration) where TState : notnull {
        BodyPaneHost<TState> host = new(clock, owner, source, declaration);
        return new BodyFace(BodyPaneHost<TState>.Measure, (_, context, skin, shade, box) => host.Draw(context, skin, shade, box)) {
            Responder = Some<IResponsive>(host),
            CursorAt = host.CursorAt,
            ShowTooltipAt = host.ShowTooltipAt,
            Released = IO.lift(host.Dispose),
        };
    }

    // --- [SOURCES]

    private static StateSource<T> Persisted<T>(IParameter<T> parameter) where T : notnull
        => new(
            IO.lift(() => toSeq(parameter.PersistentData.NonNullItems).Strict()).OnMainThread,
            Changes(parameter),
            commit => (from document in IO.lift(() => Conversions.Required(parameter.Document, subject: parameter.InstanceId))
                       from environment in IO.env
                       from applied in DocumentEdit.Apply(document, (commit.Name, parameter.Nomen.Name), () =>
                           DocumentEdit.Assign.Updated(parameter, before => before.NonNullPears.Any(static pear => pear.Meta.HasReferenceId())
                               ? Fault.Of(RhinoReason.Unwritable, parameter.InstanceId) : before.MapItems(commit.Change, environment.Token)))
                       select unit).OnMainThread) { Atomic = true };

    private static StateSource<Solved<TInput, TOutput>> Solving<TInput, TOutput>(ComponentHost host, Func<Port, Option<Site>>? focus)
        where TInput : notnull where TOutput : notnull {
        Component owner = host.Owner;
        Field input = Field.Of(StateShape.Of<TInput>(), host.Ports.Inputs, Grasshopper2.Components.Side.Input);
        Field output = Field.Of(StateShape.Of<TOutput>(), host.Ports.Outputs, Grasshopper2.Components.Side.Output);
        Seq<Field> members = input.Leaves;
        Seq<Field> outputs = output.Leaves;
        Atom<(Option<TInput> Input, Option<TOutput> Output)> kept = Atom((Option<TInput>.None, Option<TOutput>.None));
        IO<ParameterLayout> layout = IO.lift(() => new ParameterLayout(owner, host.Ports));
        HashMap<Key, Bound> Bindings(ParameterLayout ports, Seq<Field> fields)
            => toHashMap(fields.Choose(field => field.Port.Bind(port => {
                Option<Site> site = focus?.Invoke(port) ?? Option<Site>.None;
                Seq<Target> attached = ports.Attached(port, field.Side)
                    .Map(parameter => Target.Of(parameter, field.Side, port.Placement is Placement.Repeated ? Access.Item : port.Access, site)).Strict();
                return Conversions.Present(!attached.IsEmpty || port.Placement is Placement.Repeated or Placement.Panel or Placement.Pinned,
                    (field.Path, new Bound(owner, field, port, attached)));
            })));

        IO<(Solved<TInput, TOutput> Shown, HashMap<Key, Bound> Inputs)> read =
            from ports in layout
            let inputs = Bindings(ports, members)
            let state = owner.State
            let progress = state.Phase switch {
                Grasshopper2.Doc.Phase.Completed => (Progress)new Progress.Done(),
                Grasshopper2.Doc.Phase.Computing => new Progress.Running(None),
                Grasshopper2.Doc.Phase.Expired or Grasshopper2.Doc.Phase.Irrelevant => new Progress.Waiting(),
                Grasshopper2.Doc.Phase.Cancelled => new Progress.Failed(Errors.Cancelled),
                Grasshopper2.Doc.Phase.Faulted => new Progress.Failed(Error.New(state.FaultException)),
            }
            let current = input.Value<TInput>(inputs)
            let result = output.Value<TOutput>(Bindings(ports, outputs))
            from held in kept.SwapIO(prior => (current.ToOption() || prior.Input, progress is Progress.Done ? result.ToOption() : prior.Output || result.ToOption()))
            let notices = toSeq(owner.IterateOverAllMessages()).Strict()
            let errors = notices.Filter(static message => message.Level is MessageLevel.Error)
                .Map(static Error (message) => Fault.Of(RhinoReason.Unfinished, message.Text,
                    inner: Conversions.Present(message.Info).Map(static info => Error.New(info))))
                .Strict()
            let status = current.Match(
                Succ: _ => progress switch {
                    Progress.Done when !errors.IsEmpty => new Progress.Failed(Error.Many(errors)),
                    Progress.Done => result.Match(Succ: _ => progress, Fail: static error => new Progress.Failed(error)),
                    Progress.Waiting or Progress.Running or Progress.Failed => progress,
                },
                Fail: static error => new Progress.Failed(error))
            from shown in IO.lift(held.Input.Match(Some: static value => value, None: () => current))
            select (Shown: new Solved<TInput, TOutput>(shown, held.Output) { Progress = status, Notices = notices }, Inputs: inputs);

        return new(
            read.Map(static current => Seq(current.Shown)).OnMainThread,
            Changes(owner),
            commit => (from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
                       from applied in DocumentEdit.Apply(document, (commit.Name, owner.Nomen.Name),
                       from current in read
                       from next in IO.lift(commit.Change(current.Shown))
                       from edits in IO.lift(Assigned(members, current.Inputs, current.Shown.Input, next.Input))
                       select edits)
                       select unit).OnMainThread) {
            Atomic = true,
            Locked = layout.Map(ports => Bindings(ports, members)).Map(inputs => toHashSet(s_results + members.Filter(member => inputs.Find(member.Path).ForAll(static bound => bound.Locked))
                .Map(static member => member.Path))).OnMainThread,
        };
    }

    private static Fin<Seq<DocumentEdit>> Assigned(Seq<Field> members, HashMap<Key, Bound> bindings, object held, object next)
        => members.Choose(member => {
            Option<object> value = member.Held(next);
            return value == member.Held(held) ? None : Some((Key: member.Path, Value: value));
        }).Traverse(change => bindings.Find(change.Key).ToFin(Fault.Of(RhinoReason.Missing, change.Key)).Bind(bound => bound.Assign(change.Value))).As()
            .Map(static edits => edits.Flatten().Strict());

    private sealed record Field(Grasshopper2.Components.Side Side, StateShape Shape, Seq<StateMember> Members, Option<Port> Port, Seq<Field> Children) {
        internal Key Path { get; } = Members.Fold(s_input, static (outer, member) => member.Key.Under(outer));
        internal bool Compact { get; } = Shape is StateShape.Sequence { Element: not StateShape.Maybe } && Slot.Element(Shape.Type).IsNone;
        internal Func<object?, Fin<object?>>? Read { get; } = Port.IsSome ? Inlet.Plain(Shape.Type, new Slot()).Project : null;
        internal Func<object?, Fin<object?>>? Write { get; } = Port.IsSome && Side is Grasshopper2.Components.Side.Input ? Outlet.Projection(Shape) : null;
        internal Seq<Field> Leaves => Children.IsEmpty ? [this] : Children.Bind(static child => child.Leaves).Strict();

        internal static Field Of(StateShape shape, Seq<Port> ports, Grasshopper2.Components.Side side, Seq<StateMember> members = default) {
            Seq<string> chain = members.Map(static member => member.Key.Identifier).Strict();
            Option<Port> match = members switch {
                [] when ports is [var only] && (only.ValueType == shape.Type || shape is StateShape.Sequence or StateShape.Maybe || Slot.Element(shape.Type).IsSome) => Some(only),
                [] => None,
                [var first, ..] => ports.Find(port => port.Reaches(first.Owner, chain))
                    || ports.Find(port => members.Count is 1 && port.Key.Cons(port.Origin.Cons(port.Formerly))
                        .Exists(key => string.Equals(key.Label, first.Key.Identifier, StringComparison.OrdinalIgnoreCase))),
            };
            bool expand = match.IsNone && (members.IsEmpty || members.Last.Exists(last => ports.Exists(port => port.MemberPaths.Exists(path =>
                path.Count > members.Count && path.Take(path.Count - 1).Exists(step => step.Owner == last.Owner && string.Equals(step.Member, last.Key.Identifier, StringComparison.Ordinal))))));
            return new(side, shape, members, match, expand
                ? toSeq((shape.Parameters + shape.Stored).DistinctBy(static member => member.Key))
                    .Map(member => Of(member.Shape, ports, side, members.Add(member))).Strict() : []);
        }

        internal Option<object> Held(object owner) => Members.Fold(Some(owner), static (held, member) => held.Bind(member.Held));

        internal Fin<T> Value<T>(HashMap<Key, Bound> bindings) where T : notnull
            => Decoded(bindings).Bind(value => value.ToFin(Fault.Of(RhinoReason.Missing, Shape.Type))).Bind(value => Conversions.Cast<T>(value));

        private Fin<Option<object>> Decoded(HashMap<Key, Bound> bindings)
            => Children.IsEmpty && (Port.IsSome || !Members.IsEmpty)
                ? bindings.Find(Path).Traverse(static bound => bound.Value).As().Map(static value => value.Flatten())
                : Children.Traverse(child => child.Decoded(bindings).Map(value => (child.Members[^1].Key, value))).As()
                    .Bind(values => Shape.Read(new Constructing(Shape, toHashMap(values))));
    }

    private sealed class Constructing(StateShape shape, HashMap<Key, Option<object>> values) : IShapeReader<Fin<Option<object>>> {
        public Fin<Option<object>> Read<T>() where T : notnull => shape.Built<T>(member => values.Find(member.Key).Flatten()).Map(static value => Some<object>(value));
    }

    private sealed record Bound(Component Owner, Field Field, Port Port, Seq<Target> Targets) {
        internal bool Locked => Port.Placement is Placement.Pinned || (Port.Placement is not Placement.Panel
            && (!Port.Wire.CanInitialize || Targets.Exists(static target => target.Locked)));

        internal Fin<Option<object>> Value
            => (Port.Placement switch {
                Placement.Panel or Placement.Pinned => Port.Setting(Owner),
                Placement.Repeated => Port.Wire.Unpacked(Garden.ITwigFromPears(Targets.Select(static target => target.Data as IPear))),
                Placement.Wired or Placement.Optional or Placement.Viewport => Port.Wire.Unpacked(Targets[0].Data),
            }).Bind(value => value is null && Field.Side is Grasshopper2.Components.Side.Input && Port.HasDefault ? Port.Setting(Owner) : Fin.Succ(value))
            .Bind(Fin<Option<object>> (value) => (value, Field.Read) switch {
                (null, _) when Field.Shape is not StateShape.Maybe => Fin.Succ<Option<object>>(None),
                (_, { } read) => read(value).Map(static held => Optional(held)),
                (IPear pear, _) => Some(pear.Item),
                _ => Optional(value),
            });

        internal Fin<Seq<DocumentEdit>> Assign(Option<object> value)
            => from writable in Fault.Unless(!Locked, RhinoReason.Declined, Port.Key)
               from held in Field.Write is { } write && value.IsSome ? write(value.ValueUnsafe()) : Fin.Succ<object?>(value.ValueUnsafe())
               from edits in Port.Placement is Placement.Panel ? Port.Stored(held).Map(change =>
                   Seq<DocumentEdit>(change.At(Owner))) : Assigned(held)
               select edits;

        private Fin<Seq<DocumentEdit>> Assigned(object? held)
            => from data in Port.Wire.Packed(Port.Access, held)
               let targets = Field.Compact && Port.Placement is Placement.Repeated && Targets.Count != data.LeafCount
                   ? Targets.Filter(static target => target.Data is not null).Strict() : Targets
               from matched in Fault.Unless(Port.Placement is not Placement.Repeated || targets.Count == data.LeafCount,
                   RhinoReason.Mismatched, (Port.Key, targets.Count, data.LeafCount))
               select targets.Map<DocumentEdit>((target, index) => target.Assign(data, index, held is not (IPear or ITwig or ITree), Field.Compact)).Strict();
    }

    private sealed record Target(IParameter Parameter, ITree Tree, Access Mode, Site Site) {
        internal static Target Of(IParameter parameter, Grasshopper2.Components.Side side, Access mode, Option<Site> focus) {
            ITree tree = (side is Grasshopper2.Components.Side.Output || parameter.IsDriven() ? parameter.State?.Data?.Tree() : null)
                ?? (side is Grasshopper2.Components.Side.Input ? parameter.PersistentDataWeak : null) ?? Garden.ITreeEmpty();
            return new(parameter, tree, mode, focus.IfNone(() => tree.FirstSite(mode)));
        }

        internal object? Data => Mode switch {
            Access.Item => Tree.IsCoincidentWith(Site) ? Tree.Pears[Site] : null,
            Access.Twig => Tree.Paths.Exists(Site.Path) ? Tree.Twigs[Site.Path] : Garden.ITwigEmpty(),
            Access.Tree => Tree,
        };

        internal bool Locked => Parameter.IsDriven() || Data switch {
            IPear pear => pear.Meta.HasReferenceId(),
            ITwig twig => twig.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            ITree tree => tree.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            _ => Site.Item is not 0 && !Tree.IsCoincidentWith(Site),
        };

        internal DocumentEdit.Assign Assign(ITree data, int index, bool preserve, bool compact)
            => new DocumentEdit.Assign(Parameter, Mode switch {
                Access.Item => Tree.WithPear(Site, index < data.LeafCount ? data.Pears[index] : null, preserve),
                Access.Twig => Tree.WithBranch(Site.Path, data.PathCount is 0 ? Garden.ITwigEmpty() : data.Twigs[0], preserve, compact),
                Access.Tree => compact ? Tree.WithValues(data) : data,
            }) { Expected = Some(Tree) };
    }

    private static Source<Unit> Changes(IDocumentObject owner)
        => Optional(owner.Document)
            .Map(static document => Solutions.Started(document).Signal() + Solutions.Stopped(document).Signal())
            .Fold(
                HostEvent.Of<ObjectEventArgs>(handler => owner.Expired += handler, handler => owner.Expired -= handler).Signal()
                    + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal(),
                static (signals, stopped) => signals + stopped)
            .PerTurn().Signal().Feed;

    // --- [SERVICES]

    private sealed class BodyPaneHost<TState>(TimeProvider clock, IDocumentObject owner, Func<Fin<StateSource<TState>>> source, Interface<TState> declaration)
        : Responses, IPaneHost, IResponsive where TState : notnull {
        private readonly Shaping _shaping = CanvasAppearance.Typography();
        private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
        private Stage _stage = new(SKRect.Create(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), 1f);
        private RectangleF _box;
        private HostLedger _ledger = HostLedger.Empty;
        private HostLedger _drawn = HostLedger.Empty;
        private HashMap<Key, int> _order;
        private Option<(PaneTicket Ticket, PointerButton Button)> _pressed;
        private Option<PaneTicket> _hovered;
        private Option<(PaneTicket Source, Skia.Parts.Transfer Value, Option<PaneTicket> Target)> _drag;
        private Canvas? _canvas;
        private ObjectSolutionState? _openedAt;
        private (EnvIO Scope, InterfaceSession<TState> Session, RasterSurface Raster)? _opened;
        private Option<Error> _error;
        private bool _disposed;
        private bool _dirty = true;
        private bool _frames;

        public Responses Responder => this;

        internal static (SizeF Minimum, SizeF Maximum) Measure() => (new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), new SizeF(float.MaxValue, float.MaxValue));

        private IO<Canvas> Canvas => IO.lift(() => Conversions.Required(_canvas, subject: nameof(Editor.Canvas)));

        public IO<Stage> Stage => IO.lift(() => _stage);

        public IO<HostAppearance> Appearance => Canvas.Bind(canvas => Styled(canvas, ShadeState.Of(owner, canvas)));

        private IO<HostAppearance> Styled(Canvas canvas, ShadeState state)
            => EtoAppearance.Read(canvas, _shaping).Map(platform => CanvasAppearance.Of(platform, canvas.Skin, state));

        public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => { _answer = answer; });

        private IO<Unit> Watch(Canvas canvas) {
            IO<Unit> Appeared(HostAppearance style) => _answer(new HostSignal.Appeared(style)).Map(unit);
            return from watched in Scopes.Acquired(EtoAppearance.Watch(canvas, Appearance.Bind(Appeared)))
                   from themed in CanvasAppearance.Watch(canvas, owner).Within(shade => Styled(canvas, shade).Bind(Appeared))
                   from focus in HostEvent.Of<EventHandler, Unit>(handler => LostFocus += handler, handler => LostFocus -= handler,
                       static deliver => (_, _) => deliver(unit)).Within(_ => IO.lift(Cleared))
                   from swapped in CanvasEvents.DocumentChanged(canvas).Within(_ => IO.lift(() => Detached(canvas)), Delivery.Posted)
                   select unit;
        }

        public IO<Unit> Apply(Seq<PaneChange> changes)
            => IO.lift(() => _ledger.Apply(changes, static _ => true)).Bind(step => {
                _ledger = step.Next;
                _pressed = _pressed.Filter(held => _ledger.Owns(held.Ticket));
                _hovered = _hovered.Filter(_ledger.Owns);
                _drag = _drag.Filter(held => _ledger.Owns(held.Source));
                _dirty |= step.Redraw;
                _drawn = _dirty ? _drawn : _ledger;
                step.Actions.Iter(action => Platform(action));
                return when(_dirty, Redrawn).As();
            });

        public IO<Unit> Run(bool frames) => IO.lift(() => { _frames = frames; }) >> when(frames, Redrawn).As();

        public void Dispose() {
            try {
                _ = Close();
            } finally {
                _disposed = true;
                _shaping.Dispose();
            }
        }

        private Unit Close() {
            EnvIO? scope = _opened?.Scope;
            _opened = null;
            try {
                Cleared();
            } finally {
                try {
                    scope?.Dispose();
                } finally {
                    (_ledger, _pressed, _hovered, _drag, _canvas, _openedAt, _error) = (_ledger.Cleared(), None, None, None, null, null, None);
                    (_frames, _dirty, _drawn, _order) = (false, true, HostLedger.Empty, default);
                    _answer = static _ => IO.pure(value: false);
                }
            }

            return unit;
        }

        private IO<Unit> Redrawn => IO.lift(() => _canvas?.ScheduleRedraw());

        private bool Retrying => _opened is null && _error.IsSome && !ReferenceEquals(_openedAt, owner.State);

        private bool Attached => !_disposed && _canvas?.Document is { } document && ReferenceEquals(owner.Document, document);

        private Unit Open(Canvas canvas, Stage stage) {
            _ = Close();
            (_stage, _canvas, _openedAt) = (stage, canvas, owner.State);
            _ = Session.Run(Scopes.Transfer(
                static () => EnvIO.New(token: CancellationToken.None),
                scope => (
                    from state in IO.lift(source)
                    from appearance in Appearance
                    from store in Scopes.Acquired(Skia.Editing.Store.Open(state, appearance.Format))
                    let start = declaration.Start.IfNone(() => new Key.Named(owner.Nomen.Name))
                    from session in Scopes.Acquired(declaration.Open(this, store, StateSource.Held(new SessionLayout(start)), clock))
                    from raster in Scopes.Acquired(IO.lift(static () => new RasterSurface()))
                    from watched in Watch(canvas)
                    select (Scope: scope, Session: session, Raster: raster)).Scoped(Some(scope))))
                .Match(Succ: mounted => ignore(_opened = mounted), Fail: error => ignore(_error = Some(error)));
            return unit;
        }

        private void Cleared() {
            _ = (_ledger.KeyboardOwner || _pressed.Map(static held => held.Ticket.Pane)).Iter(pane => Sent(pane, new InputEvent.Unfocused()));
            _pressed = None;
            _ = Dropped(EditPhase.Cancel, PointF.Empty, default);
            MouseLeave();
        }

        private Unit Detached(Canvas canvas)
            => ReferenceEquals(canvas, _canvas) && canvas.Document != owner.Document ? Close() : unit;

        // --- [DRAWING]

        internal void Draw(Context context, Skin skin, Shade shade, RectangleF box) {
            bool exported = context.Bitmap is not null;
            _box = exported ? _box : box;
            Canvas? canvas = context.Control as Canvas ?? _canvas ?? Editor.Instance?.Canvas;
            Stage stage = new(SKRect.Create(box.Width, box.Height), context.Zoom * (exported ? 1f : canvas?.ParentWindow?.LogicalPixelSize ?? 1f));
            _ = canvas switch {
                { Document: { } document } live when !_disposed && ReferenceEquals(document, owner.Document) && (live != _canvas || Retrying) => Open(live, stage),
                _ => unit,
            };
            _ = (Attached ? _opened : null) switch {
                { } live when exported => Session.Run(Exported(live.Session, context.Graphics, box, stage))
                    .IfFail(error => DrawError(context.Graphics, skin, shade, box, error)),
                { } live when stage == _stage && !_frames && !_dirty => live.Raster.Drawn(context.Graphics, box)
                    .IfFail(error => Failed(context.Graphics, skin, shade, box, error)),
                { } live => Session.Run(Painted(live.Session, live.Raster, context.Graphics, box, stage))
                    .IfFail(error => Failed(context.Graphics, skin, shade, box, error)),
                null => _error.Iter(error => DrawError(context.Graphics, skin, shade, box, error)),
            };
            _ = Conversions.Present(_frames && !exported && Attached, context).Iter(static drawing => drawing.Invalidate());
        }

        private IO<Unit> Painted(InterfaceSession<TState> session, RasterSurface raster, Graphics graphics, RectangleF box, Stage stage)
            => from resized in stage == _stage ? unitIO : IO.lift(() => {
                _stage = stage;
                _dirty = true;
            }) >> _answer(new HostSignal.Staged(stage)).Map(unit)
               from ticked in _frames ? _answer(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(clock.GetElapsedTime(0L)))).Map(unit) : unitIO
               from drawn in _dirty ? Captured(session, raster, graphics, box, stage) : IO.lift(() => raster.Drawn(graphics, box))
               select drawn;

        private static IO<Unit> Exported(InterfaceSession<TState> session, Graphics graphics, RectangleF box, Stage stage)
            => (from panes in session.Mounted.Map(Paintable)
                from raster in use(static () => new RasterSurface())
                from drawn in Rasterized(raster, graphics, box, stage, panes)
                select drawn).Bracket();

        private IO<Unit> Captured(InterfaceSession<TState> session, RasterSurface raster, Graphics graphics, RectangleF box, Stage stage)
            => from started in IO.lift(() => { _dirty = false; })
               from panes in session.Mounted.Map(Paintable)
               let snapshot = _ledger
               let order = toHashMap(panes.Map(static (pane, index) => (pane.Pane, index)))
               from drawn in Rasterized(raster, graphics, box, stage, panes)
               from updated in IO.lift(() => { (_drawn, _order, _error) = (snapshot, order, None); })
               select unit;

        private static Seq<MountedPane> Paintable(Mount mount)
            => mount.Panes.Filter(pane => mount.Stage.Detached(pane.Region).IsNone).Strict();

        private static IO<Unit> Rasterized(RasterSurface raster, Graphics graphics, RectangleF box, Stage stage, Seq<MountedPane> panes)
            => Scopes.Acquired(Composition.Mounted(stage.Bounds.Size, panes).Image(new SKImageInfo(0, 0), stage.Scale))
                .Bind(pixels => IO.lift(() => raster.Drawn(graphics, pixels, box))).Bracket();

        private Unit Failed(Graphics graphics, Skin skin, Shade shade, RectangleF box, Error error) {
            (_drawn, _order, _error, _dirty) = (HostLedger.Empty, default, Some(error), true);
            return DrawError(graphics, skin, shade, box, error);
        }

        private static Unit DrawError(Graphics graphics, Skin skin, Shade shade, RectangleF box, Error error) {
            graphics.FillRectangle(shade.Apex, box);
            using SolidBrush ink = new(skin.Messaging.Error);
            graphics.DrawText(skin.Shape.FontWord, ink, box, error.Message);
            return unit;
        }

        // --- [INPUT]

        public Cursor? CursorAt(PointF local)
            => Aimed(new PointF(_box.Left + local.X, _box.Top + local.Y), Touches.None).Map(_ => RasterPaneHost.Pointer(_ledger.Cursor)).ValueUnsafe();

        public bool ShowTooltipAt(PointF _) => _error.Exists(error => {
            Frame.Show(owner.Icon, owner.Nomen.Name, error.Message, errors: true);
            return true;
        });

        private Unit Platform((PaneChange Change, Option<PaneTicket> Ticket) action)
            => action.Change switch {
                PaneChange.Copied copied => EtoTransfer.Copy(copied.Transfer),
                PaneChange.Lifted lifted => action.Ticket.Iter(ticket => _drag = Some((ticket, lifted.Transfer, Option<PaneTicket>.None))),
                PaneChange.Pasting pasting => action.Ticket.Iter(ticket => Request(ticket,
                    _ => EtoTransfer.Read(Clipboard.Instance).Map<InputEvent>(transfer => new InputEvent.Pasted(transfer, pasting.Request)))),
                PaneChange.Browsing browsing => action.Ticket.Iter(ticket => Request(ticket,
                    canvas => new InputEvent.Picked(browsing.Field, RasterPaneHost.Browse(canvas, browsing.Rules, browsing.Current)))),
                PaneChange.Opened or PaneChange.Moved or PaneChange.Backed or PaneChange.Touchable or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken
                    or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Closed => unit,
            };

        private Unit Request(PaneTicket ticket, Func<Canvas, Option<InputEvent>> read)
            => (from canvas in Optional(_canvas)
                from document in Optional(canvas.Document)
                select (Canvas: canvas, Document: document))
                .Iter(mount => Application.Instance.AsyncInvoke(() => {
                    bool Current() => Attached && ReferenceEquals(_canvas, mount.Canvas) && ReferenceEquals(owner.Document, mount.Document)
                        && _ledger.Owns(ticket);
                    _ = Some(mount.Canvas).Filter(_ => Current()).Bind(read).Filter(_ => Current())
                        .Iter(input => Sent(ticket.Pane, input));
                }));

        private Option<(PaneTicket Ticket, SKPoint At)> Aimed(PointF point, Touches takes, bool captured = false) {
            SKPoint at = new(point.X - _box.Left, point.Y - _box.Top);
            return !Attached ? None : captured ? _pressed.Bind(held => _drawn.Find(held.Ticket)).Map(seat => (seat.Ticket, seat.ToLocal(at)))
                : _drawn.Hit(at, takes, seat => _ledger.Owns(seat.Ticket) && _order.ContainsKey(seat.Ticket.Pane) && seat.Frame.Contains(at),
                    seat => _order[seat.Ticket.Pane]).Map(static hit => (hit.Pane.Ticket, hit.Local));
        }

        private bool Sent(Key pane, InputEvent input) => Attached && Session.Run(_answer(new HostSignal.Received(pane, input))).IfFail(alternative: false);

        private Response Keyboard(InputEvent input) => _ledger.KeyboardOwner.Exists(pane => Sent(pane, input)) ? Response.Handled : Response.Ignored;

        private Response Pointed(EditPhase phase, ResponseMouseArgs args, int clicks)
            => phase == EditPhase.Begin && _pressed.IsSome ? Response.Handled
                : _drag.IsSome ? Dropped(phase, args.ContentLocation, RasterPaneHost.Modifiers(args.Modifiers))
                : Routed(phase, args, clicks, _pressed);

        private Response Dropped(EditPhase phase, PointF at, KeyModifiers modifiers) {
            _ = _drag.Iter(held => {
                Option<(PaneTicket Ticket, SKPoint At)> aim = phase == EditPhase.Cancel ? None : Aimed(at, Touches.Press);
                _ = held.Target.Filter(_ledger.Owns).Filter(previous => aim.ForAll(next => previous != next.Ticket))
                    .Iter(previous => Sent(previous.Pane, new InputEvent.Drop(EditPhase.Cancel, SKPoint.Empty, held.Value)));
                _drag = phase == EditPhase.Step && _ledger.Owns(held.Source) ? Some((held.Source, held.Value, aim.Map(static row => row.Ticket))) : None;
                _ = aim.Filter(row => _ledger.Owns(held.Source) && _ledger.Owns(row.Ticket))
                    .Iter(row => Sent(row.Ticket.Pane, new InputEvent.Drop(phase, row.At, held.Value) { Modifiers = modifiers }));
            });
            _pressed = phase == EditPhase.Step ? _pressed : None;
            return _pressed.IsNone && _ledger.KeyboardOwner.IsNone ? Response.Release : Response.Handled;
        }

        private Response Routed(EditPhase phase, ResponseMouseArgs args, int clicks, Option<(PaneTicket Ticket, PointerButton Button)> pressed) {
            Option<(PaneTicket Ticket, PointerButton Button)> taken =
                from button in phase == EditPhase.Begin ? RasterPaneHost.Button(args.Buttons) : pressed.Map(static held => held.Button)
                from aim in Aimed(args.ContentLocation, button.Takes, captured: phase != EditPhase.Begin)
                where Sent(aim.Ticket.Pane, new InputEvent.Pointer(phase, aim.At, button, clicks) {
                    Stylus = new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, Eraser: false),
                    Modifiers = RasterPaneHost.Modifiers(args.Modifiers),
                })
                select (aim.Ticket, button);
            _pressed = phase == EditPhase.Begin ? taken.Filter(row => _ledger.Owns(row.Ticket)) : phase == EditPhase.Commit ? None : _pressed;
            return (phase, pressed.IsSome, taken.IsSome) switch {
                (var act, _, true) when act == EditPhase.Begin => _pressed.IsSome ? Response.Capture : Response.Handled,
                (var act, true, _) when act == EditPhase.Commit && _ledger.KeyboardOwner.IsNone => Response.Release,
                (_, true, _) => Response.Handled,
                _ => Response.Ignored,
            };
        }

        public override Response MouseDown(ResponseMouseArgs e) => Pointed(EditPhase.Begin, e, 1);

        public override Response MouseDrag(ResponseMouseArgs e) => Pointed(EditPhase.Step, e, 0);

        public override Response MouseUp(ResponseMouseArgs e) => Pointed(EditPhase.Commit, e, 0);

        public override Response MouseDoubleClick(ResponseMouseArgs e) => Pointed(EditPhase.Begin, e, 2);

        public override void MouseOver(ResponseMouseArgs e) => Hover(Aimed(e.ContentLocation, Touches.None), RasterPaneHost.Modifiers(e.Modifiers));

        public override void MouseLeave() => Hover(None, default);

        private void Hover(Option<(PaneTicket Ticket, SKPoint At)> aim, KeyModifiers modifiers) {
            _ = _hovered.Filter(previous => aim.ForAll(next => next.Ticket != previous)).Iter(previous => Sent(previous.Pane, new InputEvent.Hover(None)));
            _hovered = aim.Map(static held => held.Ticket).Filter(_ledger.Owns);
            _ = aim.Filter(held => _ledger.Owns(held.Ticket)).Iter(held => Sent(held.Ticket.Pane, new InputEvent.Hover(held.At) { Modifiers = modifiers }));
        }

        public override Response MouseWheel(ResponseMouseArgs e)
            => Aimed(e.ContentLocation, Touches.Scroll).Exists(aim => Sent(aim.Ticket.Pane, new InputEvent.Scroll(EditPhase.Step, aim.At, new Vector2(-e.Delta.Width, -e.Delta.Height)) {
                Modifiers = RasterPaneHost.Modifiers(e.Modifiers),
                IsDirectionInvertedFromDevice = e.UnderlyingEtoEventArgs.IsDirectionInverted,
            })) ? Response.Handled : Response.Ignored;

        public override Response Rotation(ResponseRotationArgs e)
            => Aimed(e.ContentLocation, Touches.Magnify).Exists(aim => Sent(aim.Ticket.Pane, new InputEvent.Rotate(
                e.IsNewGesture ? EditPhase.Begin : EditPhase.Step, aim.At, float.DegreesToRadians(e.Rotation)))) ? Response.Handled : Response.Ignored;

        public override Response TextInput(TextInputEventArgs e)
            => Keyboard(new InputEvent.Inserted(e.Text) {
                Field = _ledger.Entering.Map(static session => session.Field),
                Revision = _ledger.Entering.Map(static session => session.Revision),
            });

        public override Response KeyDown(KeyEventArgs e)
            => e.Key is Keys.Escape && _drag.IsSome ? Dropped(EditPhase.Cancel, PointF.Empty, RasterPaneHost.Modifiers(e.Modifiers))
                : RasterPaneHost.Keyed(e).Map(held => Keyboard(new InputEvent.Pressed(held.Key) { Modifiers = held.Modifiers })).IfNone(Response.Ignored);

        public override Response KeyUp(KeyEventArgs e) => RasterPaneHost.Keyed(e).Map(held => Keyboard(new InputEvent.Released(held.Key) { Modifiers = held.Modifiers })).IfNone(Response.Ignored);
    }
}
