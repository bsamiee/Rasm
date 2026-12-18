using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Styling;
using Rasm.Grasshopper.Widgets;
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InterfaceBody {
    private static readonly Key s_input = new Key.Named(nameof(Solved<,>.Input));
    private static readonly Seq<Key> s_results = [new Key.Named(nameof(Solved<,>.Output)), new Key.Named(nameof(Solved<,>.Progress))];

    public static Body Of<TInput, TOutput>(TimeProvider clock, params Seq<Group<Solved<TInput, TOutput>>> groups) where TInput : notnull where TOutput : notnull
        => new(owner => Faced(clock, owner, Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId).Map(host => Solving<TInput, TOutput>(host.Host)), groups));

    public static Body Of<TState>(TimeProvider clock, params Seq<Group<TState>> groups) where TState : notnull
        => new(owner => Faced(clock, owner, owner switch {
            IStateHost host => host.State<TState>(),
            IParameter<TState> parameter => Persisted(parameter),
            _ => Fault.Of(RhinoReason.Mismatched, (owner.Nomen.Name, typeof(TState))),
        }, groups));

    internal static BodyFace Faced<TState>(TimeProvider clock, IDocumentObject owner, Fin<StateSource<TState>> source, Seq<Group<TState>> groups) where TState : notnull
        => Session.Run(Scopes.Transfer(
            static () => EnvIO.New(token: CancellationToken.None),
            scope => (
                from state in IO.lift(source)
                from host in Scopes.Acquired(IO.lift(() => new BodyPaneHost(clock)))
                from appearance in host.Appearance
                from store in Scopes.Acquired(Store.Open(state, appearance.Format))
                let tool = new Tool<TState>(owner.Nomen.Name, groups)
                from opened in Scopes.Acquired(new Interface<TState>(tool).Open(host, store, StateSource.Held(new SessionLayout(tool.Key)), clock))
                select new BodyFace(BodyPaneHost.Measure, (_, context, _, _, box) => host.Draw(opened, context, box)) {
                    Responder = Some<IResponsive>(host),
                    Released = IO.lift(scope.Dispose),
                }).Scoped(Some(scope))))
            .IfFail(error => new BodyFace(BodyPaneHost.Measure, (_, _, _, _, _) => Session.Failed(error)));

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
        HashMap<Key, string> inlets = Bindings(members, host.Ports.Inputs);
        HashMap<Key, string> outlets = Bindings(output.Parameters + output.Stored, host.Ports.Outputs);
        IO<HashMap<Key, AbstractParameter>> targets = IO.lift(() => Bound(inlets, toSeq(owner.Parameters.Inputs.OfType<AbstractParameter>())));
        IO<(Solved<TInput, TOutput> Shown, HashMap<Key, (AbstractParameter Parameter, ITree Tree, Option<(Site Site, IPear? Pear)> At)> Inputs)> read =
            from parameters in targets
            let inputs = parameters.Map(static parameter => {
                ITree tree = (WidgetInstances.Driven(parameter) ? parameter.State?.Data?.Tree() : null) ?? parameter.PersistentDataWeak ?? Garden.ITreeEmpty();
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
            let status = current.Match(
                Succ: _ => progress is Progress.Done ? result.Match(Succ: _ => progress, Fail: static error => new Progress.Failed(error)) : progress,
                Fail: static error => new Progress.Failed(error))
            from shown in IO.lift(held.Input.Match(Some: static value => value, None: () => current))
            select (Shown: new Solved<TInput, TOutput>(shown, held.Output) { Progress = status }, Inputs: inputs);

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
                          from writable in Fault.Unless(!WidgetInstances.Driven(bound.Parameter), RhinoReason.Declined, change.Key)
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
            Locked = targets.Map(inputs => toHashSet(s_results + members.Filter(member => inputs.Find(member.Key).Exists(WidgetInstances.Driven))
                .Map(static member => member.Key.Under(s_input)))),
        };

        static HashMap<Key, string> Bindings(Seq<StateMember> fields, Seq<Port> ports)
            => toHashMap(fields
                .Choose(member => ports.Find(port => port.Reaches(member.Owner, [member.Key.Identifier])).Map(port => (member.Key, port.Key.ToString()))));

        static HashMap<Key, AbstractParameter> Bound(HashMap<Key, string> bindings, Seq<AbstractParameter> parameters) {
            HashMap<string, AbstractParameter> available = toHashMap(parameters.Map(static parameter => (Wire.Keyed(parameter), parameter)));
            return toHashMap(toSeq(bindings.AsIterable()).Choose(binding => available.Find(binding.Value).Map(parameter => (binding.Key, parameter))));
        }
    }

    private static Source<Unit> Changes(IDocumentObject owner)
        => Optional(owner.Document)
            .Map(static document => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler,
                handler => document.Solution.SolutionStopped -= handler).Signal())
            .Fold(
                HostEvent.Of<ObjectEventArgs>(handler => owner.Expired += handler, handler => owner.Expired -= handler).Signal()
                    + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal(),
                static (signals, stopped) => signals + stopped)
            .Feed;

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

    private sealed class BodyPaneHost : Responses, IPaneHost, IResponsive {
        private readonly Shaping _shaping = new();
        private readonly TimeProvider _clock;
        private readonly long _epoch;
        private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
        private Stage _stage = new(SKRect.Create(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), 1f);
        private RectangleF _box;
        private Seq<MountedPane> _panes;
        private Routing _input = new();
        private Option<(Bitmap Image, bool Flipped)> _picture;
        private bool _dirty = true;
        private bool _frames;

        internal BodyPaneHost(TimeProvider clock) {
            (_clock, _epoch) = (clock, clock.GetTimestamp());
            LostFocus += (_, _) => {
                _ = Keyboard(new InputEvent.Unfocused());
                _input = _input with { Pressed = None };
                MouseLeave();
            };
        }

        public Responses Responder => this;

        internal static (SizeF Minimum, SizeF Maximum) Measure() => (new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), new SizeF(float.MaxValue, float.MaxValue));

        private static IO<Canvas> Canvas => IO.lift(static () => Conversions.Required(Editor.Instance?.Canvas, subject: nameof(Editor.Canvas)));

        public IO<Stage> Stage => IO.lift(() => _stage);

        public IO<HostAppearance> Appearance
            => from canvas in Canvas
               from platform in EtoAppearance.Read(canvas, _shaping)
               select CanvasAppearance.Of(platform, canvas.Skin);

        public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
            => from answered in IO.lift(() => { _answer = answer; })
               from canvas in Canvas
               let appeared = Appearance.Bind(appearance => answer(new HostSignal.Appeared(appearance))).Map(unit)
               from watched in Scopes.Acquired(EtoAppearance.Watch(canvas, appeared))
               from themed in CanvasAppearance.Changed.Within(_ => appeared)
               select unit;

        public IO<Unit> Apply(Seq<PaneChange> changes)
            => IO.lift(() => {
                _input = changes.Fold(_input, static (input, change) => input.Changed(change));
                _dirty |= changes.Exists(static change => change is PaneChange.Opened or PaneChange.Moved or PaneChange.Backed or PaneChange.Painted or PaneChange.Closed);
                return _dirty;
            }).Bind(redraw => when(redraw, Redrawn).As());

        public IO<Unit> Run(bool frames) => IO.lift(() => { _frames = frames; }) >> when(frames, Redrawn).As();

        public void Dispose() {
            _ = _picture.Iter(static held => held.Image.Dispose());
            _picture = None;
            _shaping.Dispose();
        }

        private static IO<Unit> Redrawn => IO.lift(static () => Optional(Editor.Instance?.Canvas).Iter(static canvas => canvas.ScheduleRedraw()));

        // --- [DRAWING]

        internal void Draw<TState>(InterfaceSession<TState> session, Context context, RectangleF box) where TState : notnull {
            _box = box;
            Stage stage = new(SKRect.Create(box.Width, box.Height), context.Zoom * ((context.Control as Control)?.ParentWindow?.LogicalPixelSize ?? 1f));
            IO<Unit> resize = stage == _stage ? unitIO : _answer(new HostSignal.Staged(stage)).Map(_ => {
                _stage = stage;
                _dirty = true;
                return unit;
            });
            IO<Unit> tick = when(_frames, _answer(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(_epoch))))
                .Map(_ => fun(context.Invalidate)())).As();
            IO<(Bitmap Image, bool Flipped)> Capture()
                => (from mount in session.Mounted
                    from pixels in Scopes.Acquired(session.Picture(None, stage.Scale))
                    from raster in Raster(pixels)
                    from replaced in IO.lift(() => Replace(mount, raster))
                    select raster).Bracket();

            void Replace(Mount mount, (Bitmap Image, bool Flipped) raster) {
                Option<(Bitmap Image, bool Flipped)> prior = _picture;
                (_picture, _panes, _dirty) = (Some(raster), toSeq(mount.Panes.Reverse()).Strict(), false);
                prior.Iter(static held => held.Image.Dispose());
            }

            IO<(Bitmap Image, bool Flipped)> pictured = IO.lift(() => _picture.Filter(_ => !_dirty)).Bind(cached => cached.Match(Some: IO.pure, None: Capture));
            (Bitmap image, bool flipped) = Session.Run(resize >> tick >> pictured).ThrowIfFail();
            Graphics graphics = context.Graphics;
            using IDisposable transform = graphics.SaveTransformState();
            graphics.TranslateTransform(0f, flipped ? box.Top + box.Bottom : 0f);
            graphics.ScaleTransform(1f, flipped ? -1f : 1f);
            graphics.DrawImage(image, box);
        }

        // --- [INPUT]

        private sealed record Routing {
            internal HashMap<Key, Seq<TouchShape>> Touches { get; init; }
            internal Option<(Key Pane, PointerButton Button)> Pressed { get; init; }
            internal Option<Key> Hovered { get; init; }
            internal Option<Key> Focused { get; init; }
            internal Option<Key> Typing { get; init; }

            internal Routing Changed(PaneChange change)
                => change switch {
                    PaneChange.Touchable touch => this with { Touches = Touches.AddOrUpdate(touch.Pane, touch.Shapes) },
                    PaneChange.Focused focus => this with { Focused = focus.Pane },
                    PaneChange.Entering entering => this with { Typing = entering.Session.Map(static session => session.Pane) },
                    PaneChange.Closed closed => this with {
                        Touches = Touches.Remove(closed.Pane),
                        Pressed = Pressed.Filter(held => held.Pane != closed.Pane),
                        Hovered = Hovered.Filter(key => key != closed.Pane),
                        Focused = Focused.Filter(key => key != closed.Pane),
                        Typing = Typing.Filter(key => key != closed.Pane),
                    },
                    PaneChange.Opened or PaneChange.Moved or PaneChange.Backed or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing
                        or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => this,
                };
        }

        private Option<(Key Pane, SKPoint At)> Aimed(PointF point, Touches takes) {
            SKPoint at = new(point.X - _box.Left, point.Y - _box.Top);
            return _input.Pressed.Bind(held => _panes.Find(pane => pane.Pane == held.Pane).Map(pane => (pane.Pane, At: at - pane.Frame.Location)))
                || _panes.Filter(pane => pane.Opacity > 0f && pane.Clip.Contains(at) && pane.Frame.Contains(at))
                    .Map(pane => (pane.Pane, At: at - pane.Frame.Location))
                    .Find(aim => _input.Touches.Find(aim.Pane).Exists(shapes => shapes.Exists(shape => shape.Takes.HasFlag(takes) && shape.Holds(aim.At))));
        }

        private bool Sent(Key pane, InputEvent input) => Session.Run(_answer(new HostSignal.Received(pane, input))).IfFail(alternative: false);

        private Response Keyboard(InputEvent input) => (_input.Focused || _input.Typing).Exists(pane => Sent(pane, input)) ? Response.Handled : Response.Ignored;

        private Response Pointed(EditPhase phase, ResponseMouseArgs args, int clicks) {
            Option<(Key Pane, PointerButton Button)> taken =
                from button in _input.Pressed.Map(static held => held.Button) || RasterPaneHost.Button(args.Buttons)
                from aim in Aimed(args.ContentLocation, button.Takes)
                where Sent(aim.Pane, new InputEvent.Pointer(phase, aim.At, button, clicks) {
                    Stylus = new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, Eraser: false),
                    Modifiers = RasterPaneHost.Modifiers(args.Modifiers),
                })
                select (aim.Pane, button);
            bool captured = _input.Pressed.IsSome;
            _input = _input with { Pressed = phase == EditPhase.Begin ? taken : phase == EditPhase.Commit ? None : _input.Pressed };
            return (captured, _input.Pressed.IsSome, taken.IsSome) switch {
                (true, false, _) => Response.Release,
                (false, true, _) => Response.Capture,
                (_, true, _) or (_, _, true) => Response.Handled,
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
