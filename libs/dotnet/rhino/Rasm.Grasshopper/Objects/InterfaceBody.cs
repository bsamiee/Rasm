using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Data;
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
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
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
        => new(owner => Faced(clock, owner, SolvedState<TInput, TOutput>(owner), groups));

    public static Body Of<TInput, TOutput>(TimeProvider clock, Interface<Solved<TInput, TOutput>> declaration) where TInput : notnull where TOutput : notnull
        => Of(clock, declaration, SolvedState<TInput, TOutput>);

    public static Body Of<TState>(TimeProvider clock, params Seq<Group<TState>> groups) where TState : notnull
        => new(owner => Faced(clock, owner, State<TState>(owner), groups));

    public static Body Of<TState>(TimeProvider clock, Interface<TState> declaration) where TState : notnull
        => Of(clock, declaration, State<TState>);

    public static Body Of<TState>(TimeProvider clock, Interface<TState> declaration, Func<IDocumentObject, Fin<StateSource<TState>>> state) where TState : notnull
        => new(owner => Faced(clock, owner, state(owner), declaration));

    private static Fin<StateSource<Solved<TInput, TOutput>>> SolvedState<TInput, TOutput>(IDocumentObject owner) where TInput : notnull where TOutput : notnull
        => Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId).Map(static host => Solving<TInput, TOutput>(host.Host));

    private static Fin<StateSource<TState>> State<TState>(IDocumentObject owner) where TState : notnull
        => owner switch {
            IStateHost host => host.State<TState>(),
            IParameter<TState> parameter => Persisted(parameter),
            _ => Fault.Of(RhinoReason.Mismatched, (owner.Nomen.Name, typeof(TState))),
        };

    internal static BodyFace Faced<TState>(TimeProvider clock, IDocumentObject owner, Fin<StateSource<TState>> source, Seq<Group<TState>> groups) where TState : notnull
        => Faced(clock, owner, source, new Interface<TState>(new Tool<TState>(owner.Nomen.Name, groups)) { Collapses = false });

    private static BodyFace Faced<TState>(TimeProvider clock, IDocumentObject owner, Fin<StateSource<TState>> source, Interface<TState> declaration) where TState : notnull {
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
            IO.lift(() => toSeq(parameter.PersistentData.NonNullItems).Strict()),
            Changes(parameter),
            commit => from document in IO.lift(() => Conversions.Required(parameter.Document, subject: parameter.InstanceId))
                      from environment in IO.env
                      from data in IO.lift(() => Try.lift(() =>
                          parameter.PersistentData.ConvertItems(item => commit.Change(item).ThrowIfFail(), token: environment.Token)).Run())
                      from applied in DocumentEdit.Apply(document, (commit.Name, parameter.Nomen.Name), new DocumentEdit.Assign(parameter, data))
                      select unit);

    private static StateSource<Solved<TInput, TOutput>> Solving<TInput, TOutput>(ComponentHost host) where TInput : notnull where TOutput : notnull {
        Grasshopper2.Components.Component owner = host.Owner;
        StateShape input = StateShape.Of<TInput>();
        StateShape output = StateShape.Of<TOutput>();
        Seq<StateMember> members = toSeq((input.Parameters + input.Stored).DistinctBy(static member => member.Key)).Strict();
        Atom<(Option<TInput> Input, Option<TOutput> Output)> kept = Atom((Option<TInput>.None, Option<TOutput>.None));
        HashMap<Key, Name> inlets = Bindings(members, host.Ports.Inputs);
        HashMap<Key, Name> outlets = Bindings(output.Parameters + output.Stored, host.Ports.Outputs);
        IO<HashMap<Key, AbstractParameter>> targets = IO.lift(() => Bound(inlets, toSeq(owner.Parameters.Inputs.OfType<AbstractParameter>())));
        IO<(Solved<TInput, TOutput> Shown, HashMap<Key, (AbstractParameter Parameter, ITree Tree, Option<(Site Site, IPear? Pear)> At)> Inputs)> read =
            from parameters in targets
            let inputs = parameters.Map(static parameter => {
                ITree tree = (parameter.IsDriven() ? parameter.State?.Data?.Tree() : null) ?? parameter.PersistentDataWeak ?? Garden.ITreeEmpty();
                Seq<(Site Site, IPear? Pear)> sites = toSeq(tree.Paths.Zip(tree.AllTwigs))
                    .Bind(static twig => toSeq<IPear?>(twig.Second.Pears).Map((pear, index) => (Site: new Site(twig.First, index), Pear: pear)));
                return (Parameter: parameter, Tree: tree, At: sites.Find(static row => row.Pear is not null) || sites.Head);
            })
            let outputs = Bound(outlets, toSeq(owner.Parameters.Outputs.OfType<AbstractParameter>()))
            let progress = owner.State.Phase switch {
                Grasshopper2.Doc.Phase.Completed => (Progress)new Progress.Done(),
                Grasshopper2.Doc.Phase.Computing => new Progress.Running(None),
                Grasshopper2.Doc.Phase.Expired or Grasshopper2.Doc.Phase.Irrelevant => new Progress.Waiting(),
                Grasshopper2.Doc.Phase.Cancelled => new Progress.Failed(Errors.Cancelled),
                Grasshopper2.Doc.Phase.Faulted => new Progress.Failed(Error.New(owner.State.FaultException)),
            }
            let current = input.Built<TInput>(member => inputs.Find(member.Key).Bind(static row => row.At).Bind(static at => Optional(at.Pear)).Map(static pear => pear.Item))
            let result = output.Built<TOutput>(member => outputs.Find(member.Key).Bind(static parameter => Optional(parameter.State?.Data?.Tree()))
                .Bind(static tree => toSeq(tree.NonNullItems).Head))
            from held in kept.SwapIO(prior => (current.ToOption() || prior.Input, progress is Progress.Done ? result.ToOption() : result.ToOption() || prior.Output))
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
            read.Map(static current => Seq(current.Shown)),
            Changes(owner),
            commit => from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
                      from current in read
                      from next in IO.lift(commit.Change(current.Shown))
                      from edits in IO.lift(members.Choose(member => {
                          Option<object> value = ShapeArchive.Held(member, next.Input);
                          return value == ShapeArchive.Held(member, current.Shown.Input) ? None : Some((member.Key, Value: value));
                      }).Traverse(change =>
                          from bound in current.Inputs.Find(change.Key).ToFin(Fault.Of(RhinoReason.Missing, change.Key))
                          from writable in Fault.Unless(!bound.Parameter.IsDriven(), RhinoReason.Declined, change.Key)
                          let edited = (bound.At.ToNullable(), change.Value.ValueUnsafe()) switch {
                              ( { Site: var site, Pear: var pear }, { } item) => bound.Tree.WithSite(site, pear?.WithItem(item) ?? Garden.IPear(item)),
                              ( { Site: var site }, null) => bound.Tree.WithSite(site, pear: null),
                              (null, { } item) => Garden.MergeITrees(bound.Tree,
                                  Garden.ITreeFromIPears(bound.Tree.Paths.First ?? Grasshopper2.Data.Path.Zero, [Garden.IPear(item)])),
                              (null, null) => bound.Tree,
                          }
                          select (DocumentEdit)new DocumentEdit.Assign(bound.Parameter, edited)).As())
                      from applied in DocumentEdit.Apply(document, (commit.Name, owner.Nomen.Name), edits)
                      select unit) {
            Locked = targets.Map(inputs => toHashSet(s_results + members.Filter(member => inputs.Find(member.Key).Exists(static parameter => parameter.IsDriven()))
                .Map(static member => member.Key.Under(s_input)))),
        };

        static HashMap<Key, Name> Bindings(Seq<StateMember> fields, Seq<Port> ports)
            => toHashMap(fields
                .Choose(member => ports.Find(port => port.Reaches(member.Owner, [member.Key.Identifier])).Map(port => (member.Key, port.Key))));

        static HashMap<Key, AbstractParameter> Bound(HashMap<Key, Name> bindings, Seq<AbstractParameter> parameters) {
            HashMap<Name, AbstractParameter> available = toHashMap(parameters.Map(static parameter => (Wire.Keyed(parameter), parameter)));
            return toHashMap(toSeq(bindings.AsIterable()).Choose(binding => available.Find(binding.Value).Map(parameter => (binding.Key, parameter))));
        }
    }

    private static Source<Unit> Changes(IDocumentObject owner)
        => Optional(owner.Document)
            .Map(static document => (HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler,
                    handler => document.Solution.SolutionStopped -= handler)
                + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStarted += handler,
                    handler => document.Solution.SolutionStarted -= handler)).Signal())
            .Fold(
                HostEvent.Of<ObjectEventArgs>(handler => owner.Expired += handler, handler => owner.Expired -= handler).Signal()
                    + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal(),
                static (signals, stopped) => signals + stopped)
            .PerTurn().Signal().Feed;

    internal static IO<(Bitmap Image, bool Flipped)> Raster(SKImage pixels) {
        IO<(Bitmap Image, bool Flipped)> Read(Bitmap bitmap)
            => IO.lift(() => {
                using BitmapData data = bitmap.Lock();
                SKImageInfo format = new(pixels.Width, pixels.Height,
                    (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                    data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul);
                return Fault.Unless(pixels.ReadPixels(format, data.Data, data.ScanWidth), RhinoReason.Unfinished, format).Map(_ => (Image: bitmap, data.Flipped));
            });
        return Scopes.Transfer(() => new Bitmap(pixels.Width, pixels.Height, PixelFormat.Format32bppRgba), Read);
    }

    // --- [SERVICES]

    private sealed class BodyPaneHost<TState>(TimeProvider clock, IDocumentObject owner, Fin<StateSource<TState>> source, Interface<TState> declaration)
        : Responses, IPaneHost, IResponsive where TState : notnull {
        private readonly Shaping _shaping = CanvasAppearance.Typography();
        private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
        private Stage _stage = new(SKRect.Create(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), 1f);
        private RectangleF _box;
        private Seq<MountedPane> _panes;
        private Routing _input = new();
        private Option<(Bitmap Image, bool Flipped)> _picture;
        private Canvas? _canvas;
        private ObjectSolutionState? _openedAt;
        private (EnvIO Scope, InterfaceSession<TState> Session)? _opened;
        private Option<Error> _openError;
        private Option<Error> _paintError;
        private bool _disposed;
        private bool _dirty = true;
        private bool _frames;

        public Responses Responder => this;

        internal static (SizeF Minimum, SizeF Maximum) Measure() => (new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), new SizeF(float.MaxValue, float.MaxValue));

        private IO<Canvas> Canvas => IO.lift(() => Conversions.Required(_canvas, subject: nameof(Editor.Canvas)));

        public IO<Stage> Stage => IO.lift(() => _stage);

        public IO<HostAppearance> Appearance
            => from canvas in Canvas
               from platform in EtoAppearance.Read(canvas, _shaping)
               let skin = canvas.Skin
               select CanvasAppearance.Of(platform, skin, skin.Shades[owner]);

        public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
            => from answered in IO.lift(() => { _answer = answer; })
               from canvas in Canvas
               let appeared = Appearance.Bind(appearance => answer(new HostSignal.Appeared(appearance))).Map(unit)
               from watched in Scopes.Acquired(EtoAppearance.Watch(canvas, appeared))
               from themed in CanvasAppearance.Watch(canvas).Within(_ => appeared)
               from objectStyle in (HostEvent.Of<ObjectEventArgs>(handler => owner.SelectedChanged += handler, handler => owner.SelectedChanged -= handler)
                   + HostEvent.Of<ObjectEventArgs>(handler => owner.ActivityChanged += handler, handler => owner.ActivityChanged -= handler)
                   + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler))
                   .Distinct(static _ => unit, _ => (owner.Selection, owner.Activity, owner.Display)).Within(_ => appeared)
               from focus in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler)
                   .Within(_ => IO.lift(() => Cleared(canvas, EventArgs.Empty)))
               from swapped in HostEvent.Of<EventArgs>(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler)
                   .Within(_ => IO.lift(() => Detached(canvas)), Delivery.Posted)
               select unit;

        public IO<Unit> Apply(Seq<PaneChange> changes)
            => IO.lift(() => {
                _input = changes.Fold(_input, static (input, change) => input.Changed(change));
                _dirty |= changes.Exists(static change => change is PaneChange.Opened or PaneChange.Moved or PaneChange.Backed or PaneChange.Painted or PaneChange.Closed);
                _ = changes.Iter(Platform);
                return _dirty;
            }).Bind(redraw => when(redraw, Redrawn).As());

        public IO<Unit> Run(bool frames) => IO.lift(() => { _frames = frames; }) >> when(frames, Redrawn).As();

        public void Dispose() {
            _disposed = true;
            Close();
            _shaping.Dispose();
        }

        private void Close() {
            LostFocus -= Cleared;
            _ = Keyboard(new InputEvent.Unfocused());
            MouseLeave();
            _opened?.Scope.Dispose();
            _opened = null;
            _ = _picture.Iter(static held => held.Image.Dispose());
            _picture = None;
            _input = new();
            _panes = [];
            _answer = static _ => IO.pure(value: false);
            _openError = None;
            _paintError = None;
            _frames = false;
            _dirty = true;
        }

        private IO<Unit> Redrawn => IO.lift(() => _canvas?.ScheduleRedraw());

        private void Open(Canvas canvas) {
            Close();
            _canvas = canvas;
            _openedAt = owner.State;
            _ = Session.Run(Scopes.Transfer(
                static () => EnvIO.New(token: CancellationToken.None),
                scope => (
                    from state in IO.lift(source)
                    from appearance in Appearance
                    from store in Scopes.Acquired(Store.Open(state, appearance.Format))
                    let start = declaration.Start.IfNone(() => new Key.Named(owner.Nomen.Name))
                    from session in Scopes.Acquired(declaration.Open(this, store, StateSource.Held(new SessionLayout(start)), clock))
                    select (Scope: scope, Session: session)).Scoped(Some(scope))))
                .Match(Succ: mounted => ignore(_opened = mounted), Fail: error => ignore(_openError = Some(error)));
            LostFocus += Cleared;
        }

        private void Cleared(object? sender, EventArgs e) {
            _ = Keyboard(new InputEvent.Unfocused());
            _input = _input with { Pressed = None };
            MouseLeave();
        }

        private void Detached(Canvas canvas) {
            if (!ReferenceEquals(canvas, _canvas) || canvas.Document == owner.Document) return;
            Close();
            _canvas = null;
        }

        // --- [DRAWING]

        internal void Draw(Context context, Skin skin, Shade shade, RectangleF box) {
            _box = box;
            Canvas? canvas = context.Control as Canvas ?? _canvas ?? Editor.Instance?.Canvas;
            float scale = context.Zoom * (canvas?.ParentWindow?.LogicalPixelSize ?? 1f);
            Stage stage = new(SKRect.Create(box.Width, box.Height), scale);
            bool retry = source.IsSucc && _openError.IsSome && !ReferenceEquals(_openedAt, owner.State);
            if (!_disposed && canvas is not null && canvas.Document == owner.Document && (canvas != _canvas || retry)) {
                _stage = stage;
                Open(canvas);
            }

            if (_opened is not { Session: var session }) {
                _ = _openError.Iter(error => DrawError(context.Graphics, skin, shade, box, error));
                return;
            }

            IO<Unit> resize = stage == _stage ? unitIO : IO.lift(() => {
                _stage = stage;
                _dirty = true;
            }) >> _answer(new HostSignal.Staged(stage)).Map(unit);
            IO<Unit> tick = when(_frames, _answer(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(clock.GetElapsedTime(0L)))).Map(unit)).As();
            IO<(Bitmap Image, bool Flipped)> Capture()
                => (from mount in session.Mounted
                    let panes = mount.Panes.Filter(pane => mount.Stage.Detached(pane.Region).IsNone).Strict()
                    from pixels in Scopes.Acquired(Composition.Mounted(stage.Bounds.Size, panes).Image(new SKImageInfo(0, 0), stage.Scale))
                    from raster in Raster(pixels)
                    from replaced in IO.lift(() => Replace(panes, raster))
                    select raster).Bracket();

            void Replace(Seq<MountedPane> panes, (Bitmap Image, bool Flipped) raster) {
                Option<(Bitmap Image, bool Flipped)> prior = _picture;
                (_picture, _panes, _dirty, _paintError) = (Some(raster), toSeq(panes.Reverse()).Strict(), false, None);
                prior.Iter(static held => held.Image.Dispose());
            }

            IO<(Bitmap Image, bool Flipped)> pictured = IO.lift(() => _picture.Filter(_ => !_dirty)).Bind(cached => cached.Match(Some: IO.pure, None: Capture));
            _ = Session.Run(resize >> tick >> pictured).Match(
                Succ: raster => fun(() => DrawRaster(context.Graphics, box, raster))(),
                Fail: error => fun(() => {
                    _paintError = Some(error);
                    DrawError(context.Graphics, skin, shade, box, error);
                })());

            if (_frames) context.Invalidate();
        }

        private static void DrawRaster(Graphics graphics, RectangleF box, (Bitmap Image, bool Flipped) raster) {
            using IDisposable transform = graphics.SaveTransformState();
            if (raster.Flipped) {
                graphics.TranslateTransform(0f, box.Top + box.Bottom);
                graphics.ScaleTransform(1f, -1f);
            }

            graphics.DrawImage(raster.Image, box);
        }

        private static void DrawError(Graphics graphics, Skin skin, Shade shade, RectangleF box, Error error) {
            graphics.FillRectangle(shade.Apex, box);
            using SolidBrush ink = new(skin.Messaging.Error);
            graphics.DrawText(skin.Shape.FontWord, ink, box, error.Message);
        }

        // --- [INPUT]

        private sealed record Routing {
            internal HashMap<Key, Seq<TouchShape>> Touches { get; init; }
            internal Option<(Key Pane, PointerButton Button)> Pressed { get; init; }
            internal Option<Key> Hovered { get; init; }
            internal Option<Key> Focused { get; init; }
            internal Option<Key> Typing { get; init; }
            internal CursorShape Cursor { get; init; } = CursorShape.Default;

            internal Routing Changed(PaneChange change)
                => change switch {
                    PaneChange.Touchable touch => this with { Touches = Touches.AddOrUpdate(touch.Pane, touch.Shapes) },
                    PaneChange.Focused focus => this with { Focused = focus.Pane },
                    PaneChange.Entering entering => this with { Typing = entering.Session.Map(static session => session.Pane) },
                    PaneChange.Pointing pointing => this with { Cursor = pointing.Cursor },
                    PaneChange.Closed closed => this with {
                        Touches = Touches.Remove(closed.Pane),
                        Pressed = Pressed.Filter(held => held.Pane != closed.Pane),
                        Hovered = Hovered.Filter(key => key != closed.Pane),
                        Focused = Focused.Filter(key => key != closed.Pane),
                        Typing = Typing.Filter(key => key != closed.Pane),
                    },
                    PaneChange.Opened or PaneChange.Moved or PaneChange.Backed or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken
                        or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => this,
                };
        }

        public Cursor? CursorAt(PointF local)
            => Aimed(new PointF(_box.Left + local.X, _box.Top + local.Y), Touches.None).Map(_ => RasterPaneHost.Pointer(_input.Cursor)).ValueUnsafe();

        public bool ShowTooltipAt(PointF _) => (_openError || _paintError).Exists(error => {
            Frame.Show(owner.Icon, owner.Nomen.Name, error.Message, errors: true);
            return true;
        });

        private void Platform(PaneChange change) {
            switch (change) {
                case PaneChange.Copied { Transfer: not Transfer.Keys and var transfer }:
                    Clipboard clipboard = Clipboard.Instance;
                    clipboard.Clear();
                    _ = RasterPaneHost.WriteTransfer(clipboard, transfer);
                    break;
                case PaneChange.Pasting pasting:
                    Request(pasting.Pane, static () => RasterPaneHost.ReadTransfer(Clipboard.Instance).Map(static InputEvent (transfer) => new InputEvent.Pasted(transfer)));
                    break;
                case PaneChange.Browsing browsing when _canvas is { } canvas:
                    Request(browsing.Pane, () => Some<InputEvent>(new InputEvent.Picked(browsing.Field, RasterPaneHost.Browse(canvas, browsing.Rules, browsing.Current))));
                    break;
                default:
                    break;
            }
        }

        private void Request(Key pane, Func<Option<InputEvent>> read) {
            (EnvIO Scope, InterfaceSession<TState> Session)? origin = _opened;
            bool Current() => origin is not null && origin == _opened && !_disposed && _input.Touches.ContainsKey(pane);
            Application.Instance.AsyncInvoke(() => {
                if (Current()) _ = read().Filter(_ => Current()).Iter(input => Sent(pane, input));
            });
        }

        private Option<(Key Pane, SKPoint At)> Aimed(PointF point, Touches takes, bool captured = false) {
            SKPoint at = new(point.X - _box.Left, point.Y - _box.Top);
            return captured
                ? _input.Pressed.Bind(held => _panes.Find(pane => pane.Pane == held.Pane)).Map(pane => (pane.Pane, At: at - pane.Frame.Location))
                : _panes.Choose(pane => Conversions.Present(pane.Opacity > 0f && pane.Clip.Contains(at) && pane.Frame.Contains(at),
                    (pane.Pane, At: at - pane.Frame.Location)))
                    .Find(aim => _input.Touches.Find(aim.Pane).Exists(shapes => shapes.Exists(shape => shape.Takes.HasFlag(takes) && shape.Holds(aim.At))));
        }

        private bool Sent(Key pane, InputEvent input) => Session.Run(_answer(new HostSignal.Received(pane, input))).IfFail(alternative: false);

        private Response Keyboard(InputEvent input) => (_input.Typing || _input.Focused).Exists(pane => Sent(pane, input)) ? Response.Handled : Response.Ignored;

        private Response Pointed(EditPhase phase, ResponseMouseArgs args, int clicks) {
            Option<(Key Pane, PointerButton Button)> pressed = _input.Pressed;
            if (phase == EditPhase.Begin && pressed.IsSome) return Response.Handled;
            Option<(Key Pane, PointerButton Button)> taken =
                from button in phase == EditPhase.Begin ? RasterPaneHost.Button(args.Buttons) : pressed.Map(static held => held.Button)
                from aim in Aimed(args.ContentLocation, button.Takes, captured: phase != EditPhase.Begin)
                where Sent(aim.Pane, new InputEvent.Pointer(phase, aim.At, button, clicks) {
                    Stylus = new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, Eraser: false),
                    Modifiers = RasterPaneHost.Modifiers(args.Modifiers),
                })
                select (aim.Pane, button);
            _input = _input with { Pressed = phase == EditPhase.Begin ? taken : phase == EditPhase.Commit ? None : _input.Pressed };
            return (phase, pressed.IsSome, taken.IsSome) switch {
                (var act, _, true) when act == EditPhase.Begin => Response.Capture,
                (var act, true, _) when act == EditPhase.Commit && (_input.Focused || _input.Typing).IsNone => Response.Release,
                (_, true, _) => Response.Handled,
                _ => Response.Ignored,
            };
        }

        public override Response MouseDown(ResponseMouseArgs e) => Pointed(EditPhase.Begin, e, 1);

        public override Response MouseDrag(ResponseMouseArgs e) => Pointed(EditPhase.Step, e, 0);

        public override Response MouseUp(ResponseMouseArgs e) => Pointed(EditPhase.Commit, e, 0);

        public override Response MouseDoubleClick(ResponseMouseArgs e) => Pointed(EditPhase.Begin, e, 2);

        public override void MouseOver(ResponseMouseArgs e) {
            Option<(Key Pane, SKPoint At)> aim = Aimed(e.ContentLocation, Touches.None);
            _ = _input.Hovered.Filter(previous => aim.ForAll(next => next.Pane != previous)).Iter(previous => Sent(previous, new InputEvent.Hover(None)));
            _input = _input with { Hovered = aim.Map(static held => held.Pane) };
            _ = aim.Iter(held => Sent(held.Pane, new InputEvent.Hover(held.At) { Modifiers = RasterPaneHost.Modifiers(e.Modifiers) }));
        }

        public override void MouseLeave() {
            _ = _input.Hovered.Iter(pane => Sent(pane, new InputEvent.Hover(None)));
            _input = _input with { Hovered = None };
        }

        public override Response MouseWheel(ResponseMouseArgs e)
            => Aimed(e.ContentLocation, Touches.Scroll).Exists(aim => Sent(aim.Pane, new InputEvent.Scroll(EditPhase.Step, aim.At, new Vector2(-e.Delta.Width, -e.Delta.Height)) {
                Modifiers = RasterPaneHost.Modifiers(e.Modifiers),
                IsDirectionInvertedFromDevice = e.UnderlyingEtoEventArgs.IsDirectionInverted,
            })) ? Response.Handled : Response.Ignored;

        public override Response Rotation(ResponseRotationArgs e)
            => Aimed(e.ContentLocation, Touches.Magnify).Exists(aim => Sent(aim.Pane, new InputEvent.Rotate(
                e.IsNewGesture ? EditPhase.Begin : EditPhase.Step, aim.At, float.DegreesToRadians(e.Rotation)))) ? Response.Handled : Response.Ignored;

        public override Response TextInput(TextInputEventArgs e) => Keyboard(new InputEvent.Inserted(e.Text));

        public override Response KeyDown(KeyEventArgs e) => RasterPaneHost.Keyed(e).Map(held => Keyboard(new InputEvent.Pressed(held.Key) { Modifiers = held.Modifiers })).IfNone(Response.Ignored);

        public override Response KeyUp(KeyEventArgs e) => RasterPaneHost.Keyed(e).Map(held => Keyboard(new InputEvent.Released(held.Key) { Modifiers = held.Modifiers })).IfNone(Response.Ignored);
    }
}
