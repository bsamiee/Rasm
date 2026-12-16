using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IStateHost<TState> where TState : notnull {
    public StateSource<TState> State { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Solved<TInput, TOutput>(TInput Input, Option<TOutput> Output) where TInput : notnull where TOutput : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InterfaceBody {
    public static Body Of<TInput, TOutput>(TimeProvider clock, params Seq<Group<Solved<TInput, TOutput>>> groups) where TInput : notnull where TOutput : notnull
        => new(new BodyPart.Painted(owner => Faced(clock, owner, Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId).Map(host => Solving<TInput, TOutput>(host, owner)), groups)));

    public static Body Of<TState>(TimeProvider clock, params Seq<Group<TState>> groups) where TState : notnull
        => new(new BodyPart.Painted(owner => Faced(clock, owner, Conversions.Cast<IStateHost<TState>>(owner, owner.InstanceId).Map(static host => host.State), groups)));

    private static BodyFace Faced<TState>(TimeProvider clock, IDocumentObject owner, Fin<StateSource<TState>> source, Seq<Group<TState>> groups) where TState : notnull
        => Session.Run((
                from host in use(static () => new BodyPaneHost())
                from state in IO.lift(source)
                from store in Store.Open(state)
                from opened in InterfaceSession.Open(
                    host, store, StateSource.Held(new SessionLayout(new Key.Named(owner.Nomen.Name))), new Interface<TState>(new Tool<TState>(owner.Nomen.Name, groups)), clock)
                select new BodyFace(static () => BodyPaneHost.Minimum, static () => BodyPaneHost.Maximum, scope => host.Painted(opened.Picture, scope)) {
                    Responder = Some<IResponsive>(host),
                    Released = IO.lift(opened.Dispose).Bind(_ => IO.lift(host.Dispose)),
                }).BracketFail())
            .IfFail(error => new BodyFace(static () => BodyPaneHost.Minimum, static () => BodyPaneHost.Maximum, _ => Session.Failed(error)));

    private static StateSource<Solved<TInput, TOutput>> Solving<TInput, TOutput>(IDeclaredHost host, IDocumentObject owner) where TInput : notnull where TOutput : notnull
        => new(
            IO.lift(() => Shaped<TInput>(host.Ports.Inputs, owner, static parameter => parameter.PersistentDataWeak)
                .Map(input => Seq(new Solved<TInput, TOutput>(input, host.Solved.Bind(_ => Shaped<TOutput>(host.Ports.Outputs, owner, static parameter => parameter.State.Data.Tree()).ToOption()))))),
            (HostEvent.Of<ObjectEventArgs>(handler => owner.Expired += handler, handler => owner.Expired -= handler).Signal
                + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal).Feed,
            commit => from document in IO.lift(Conversions.Required(owner.Document, subject: owner.InstanceId))
                      from prior in IO.lift(() => Shaped<TInput>(host.Ports.Inputs, owner, static parameter => parameter.PersistentDataWeak))
                      from next in IO.lift(() => commit.Change(new Solved<TInput, TOutput>(prior, None)))
                      from applied in DocumentEdit.Apply(document, (commit.Name, owner.Nomen.Name), Assigned(host.Ports.Inputs, owner, prior, next.Input))
                      select unit);

    private static Fin<T> Shaped<T>(Seq<Port> ports, IDocumentObject owner, Func<AbstractParameter, Grasshopper2.Data.ITree> tree) where T : notnull
        => StateShape.Of<T>().Built(member => Located(ports, owner, member.Key).Bind(parameter => Optional(tree(parameter))).Bind(static held => toSeq(held.AllItems).Head))
            .Bind(made => Conversions.Cast<T>(made, typeof(T)));

    private static Seq<DocumentEdit> Assigned<TInput>(Seq<Port> ports, IDocumentObject owner, TInput prior, TInput next) where TInput : notnull
        => StateShape.Of<TInput>() switch {
            StateShape.Record { Members: var members } => members
                .Choose(member => from parameter in Located(ports, owner, member.Key)
                                  from value in member.Read(next)
                                  where !Equals(member.Read(prior), Some(value))
                                  select (DocumentEdit)new DocumentEdit.Assign(parameter, Grasshopper2.Data.Garden.ITreeFromList(new[] { value }, [], [])))
                .Strict(),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
        };

    private static Option<AbstractParameter> Located(Seq<Port> ports, IDocumentObject owner, Key key)
        => from port in ports.Find(port => PortSet.Matches(port.Key, key.Identifier))
           from component in Optional(owner as Grasshopper2.Components.Component)
           from found in Wire.Found(component, Grasshopper2.Components.Side.Input, port.Key) || Wire.Found(component, Grasshopper2.Components.Side.Output, port.Key)
           from parameter in Optional(found.Parameter as AbstractParameter)
           select parameter;

    // --- [SERVICES]

    internal sealed class BodyPaneHost : Responses, IPaneHost, IResponsive {
        private static readonly Key s_pane = new Key.Named(nameof(BodyPaneHost));
        private readonly Shaping _shaping = new();
        private readonly Atom<Func<HostSignal, IO<bool>>> _answer = Atom<Func<HostSignal, IO<bool>>>(static _ => IO.pure(value: false));
        private readonly Atom<Option<IDisposable>> _watch = Atom(Option<IDisposable>.None);
        private readonly Atom<(RectangleF Box, float Step)> _frame = Atom((Box: RectangleF.Empty, Step: 1f));
        private readonly Atom<uint> _painted = Atom(0u);
        private readonly Atom<Option<(uint Painted, float Step, Bitmap Picture)>> _held = Atom(Option<(uint Painted, float Step, Bitmap Picture)>.None);

        public Responses Responder => this;

        internal static SizeF Minimum => new(Grasshopper2.Doc.Attributes.StandardLayout.LargeObjectWidth, Grasshopper2.Doc.Attributes.StandardLayout.LargeObjectHeight);

        internal static SizeF Maximum => new(float.MaxValue, float.MaxValue);

        private static IO<Canvas> Canvas => IO.lift(static () => Conversions.Required(Editor.Instance?.Canvas, subject: nameof(Editor.Canvas)));

        // --- [HOST]

        public IO<Stage> Stage => _frame.ValueIO.Map(static frame => new Stage(SKRect.Create(frame.Box.Width * frame.Step, frame.Box.Height * frame.Step), frame.Step));

        public IO<HostAppearance> Appearance
            => from canvas in Canvas
               from platform in EtoAppearance.Read(canvas, _shaping)
               select CanvasAppearance.Of(platform, canvas.Skin);

        public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
            => from answered in _answer.SwapIO(_ => answer)
               from canvas in Canvas
               from watched in EtoAppearance.Watch(canvas, Appeared)
               from prior in _watch.SwapIO(_ => Some(watched))
               from themed in CanvasAppearance.Changed.Within(_ => Appeared).Scoped()
               select unit;

        public IO<Unit> Apply(Seq<PaneChange> changes)
            => _painted.SwapIO(painted => painted + (uint)changes.Filter(static change => change is PaneChange.Painted).Count).Bind(_ => Redrawn);

        public IO<Unit> Run(bool frames) => Redrawn;

        public void Dispose() {
            _ = _held.Value.Iter(static held => held.Picture.Dispose());
            _ = _watch.Value.Iter(static held => held.Dispose());
            _shaping.Dispose();
        }

        private IO<Unit> Appeared => Appearance.Bind(appearance => Sent(new HostSignal.Appeared(appearance))).Map(static _ => unit);

        private static IO<Unit> Redrawn => IO.lift(static () => Optional(Editor.Instance?.Canvas).Iter(static canvas => canvas.ScheduleRedraw()));

        private IO<bool> Sent(HostSignal signal) => _answer.ValueIO.Bind(answer => answer(signal));

        // --- [DRAWING]

        internal Unit Painted(Func<float, Option<SKImage>, IO<SKImage>> picture, BodyScope scope) {
            (RectangleF Box, float Step) frame = _frame.Swap(_ => (scope.Box, float.Pow(2f, float.Round(float.Log2(float.Max(scope.Context.Zoom, 1f / 64f)) * 2f, MidpointRounding.ToEven) / 2f)));
            uint painted = _painted.Value;
            Bitmap shown = _held.Value.Filter(held => held.Painted == painted && held.Step.Equals(frame.Step)).Map(static held => held.Picture).IfNone(() => Pictured(picture, painted, frame.Step));
            scope.Context.Graphics.DrawImage(shown, scope.Box);
            return unit;
        }

        private Bitmap Pictured(Func<float, Option<SKImage>, IO<SKImage>> picture, uint painted, float step) {
            using SKImage image = Session.Run(picture(step, None)).ThrowIfFail();
            Bitmap made = new(image.Width, image.Height, PixelFormat.Format32bppRgba);
            using BitmapData rows = made.Lock();
            _ = Fault.Unless(image.ReadPixels(new SKImageInfo(image.Width, image.Height, SKColorType.Rgba8888, SKAlphaType.Premul), rows.Data, rows.ScanWidth), RhinoReason.Unfinished, painted).ThrowIfFail();
            Option<(uint Painted, float Step, Bitmap Picture)> prior = _held.Value;
            _ = _held.Swap(_ => Some((painted, step, made)));
            _ = prior.Iter(static held => held.Picture.Dispose());
            return made;
        }

        // --- [INPUT]

        private SKPoint Local(PointF point) => new((point.X - _frame.Value.Box.Left) * _frame.Value.Step, (point.Y - _frame.Value.Box.Top) * _frame.Value.Step);

        private Response Answered(InputEvent input) => Session.Run(Sent(new HostSignal.Received(s_pane, input))).IfFail(alternative: false) ? Response.Handled : Response.Ignored;

        private Response Pointed(EditPhase phase, ResponseMouseArgs args, int clicks)
            => RasterPaneHost.Button(args.Buttons)
                .Map(button => Answered(new InputEvent.Pointer(phase, new PointerSample(Local(args.ContentLocation)), button, clicks) { Modifiers = RasterPaneHost.Modifiers(args.Modifiers) }))
                .IfNone(Response.Ignored);

        public override Response MouseDown(ResponseMouseArgs e) => Pointed(EditPhase.Begin, e, 1);

        public override Response MouseDrag(ResponseMouseArgs e) => Pointed(EditPhase.Step, e, 0);

        public override Response MouseUp(ResponseMouseArgs e) => Pointed(EditPhase.Commit, e, 0);

        public override Response MouseDoubleClick(ResponseMouseArgs e) => Pointed(EditPhase.Commit, e, 2);

        public override void MouseOver(ResponseMouseArgs e)
            => _ = Answered(new InputEvent.Hover(Some(Local(e.ContentLocation))) { Modifiers = RasterPaneHost.Modifiers(e.Modifiers) });

        public override void MouseLeave() => _ = Answered(new InputEvent.Hover(None));

        public override Response MouseWheel(ResponseMouseArgs e)
            => Answered(new InputEvent.Scroll(EditPhase.Step, Local(e.ContentLocation), new Vector2(-e.Delta.Width, -e.Delta.Height)) { Modifiers = RasterPaneHost.Modifiers(e.Modifiers) });

        public override Response Rotation(ResponseRotationArgs e) => Answered(new InputEvent.Rotate(EditPhase.Step, Local(e.ContentLocation), float.DegreesToRadians(e.Rotation)));

        public override Response TextInput(TextInputEventArgs e) => Answered(new InputEvent.Inserted(e.Text));

        public override Response KeyDown(KeyEventArgs e)
            => RasterPaneHost.Keyed(e).Map(held => Answered(new InputEvent.Pressed(held.Key) { Modifiers = held.Modifiers })).IfNone(Response.Ignored);

        public override Response KeyUp(KeyEventArgs e)
            => RasterPaneHost.Keyed(e).Map(held => Answered(new InputEvent.Released(held.Key) { Modifiers = held.Modifiers })).IfNone(Response.Ignored);
    }
}
