using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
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
    public static Body Of<TInput, TOutput>(params Seq<Group<Solved<TInput, TOutput>>> groups) where TInput : notnull where TOutput : notnull
        => new(new BodyPart.Painted(owner => Faced(owner, Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId).Map(host => Solving<TInput, TOutput>(host, owner)), groups)));

    public static Body Of<TState>(params Seq<Group<TState>> groups) where TState : notnull
        => new(new BodyPart.Painted(owner => Faced(owner, Conversions.Cast<IStateHost<TState>>(owner, owner.InstanceId).Map(static host => host.State), groups)));

    private static BodyFace Faced<TState>(IDocumentObject owner, Fin<StateSource<TState>> source, Seq<Group<TState>> groups) where TState : notnull {
        BodyPaneHost host = new(owner);
        Fin<InterfaceSession<TState>> session = Session.Run(
            from state in IO.lift(source)
            from store in Store.Open(state)
            from opened in InterfaceSession.Open(
                host, store, StateSource.Held(new SessionLayout(new Key.Named(owner.Nomen.Name))), new Interface<TState>(new Tool<TState>(owner.Nomen.Name, groups)), TimeProvider.System)
            select opened);
        return new BodyFace(
            () => host.Minimum,
            () => host.Maximum,
            scope => ignore(session.Map(held => host.Painted(held.Picture, scope)).IfFail(error => Session.Failed(error)))) {
            Responder = Some<IResponsive>(host),
            Released = IO.lift(() => session.Iter(static held => held.Dispose())).Bind(_ => IO.lift(host.Dispose)),
        };
    }

    private static StateSource<Solved<TInput, TOutput>> Solving<TInput, TOutput>(IDeclaredHost host, IDocumentObject owner) where TInput : notnull where TOutput : notnull
        => new(
            IO.lift(() => Shaped<TInput>(host.Ports.Inputs, owner, static parameter => parameter.PersistentDataWeak)
                .Map(input => Seq(new Solved<TInput, TOutput>(input, host.Solved.Bind(_ => Shaped<TOutput>(host.Ports.Outputs, owner, static parameter => parameter.State.Data.Tree()).ToOption()))))),
            (HostEvent.Of<ObjectEventArgs>(handler => owner.Expired += handler, handler => owner.Expired -= handler).Signal
                + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal).Source,
            commit => from document in IO.lift(Conversions.Required(owner.Document, subject: owner.InstanceId))
                      from prior in IO.lift(() => Shaped<TInput>(host.Ports.Inputs, owner, static parameter => parameter.PersistentDataWeak))
                      from next in IO.lift(() => commit.Change(new Solved<TInput, TOutput>(prior, None)))
                      from applied in DocumentEdit.Apply(document, (commit.Name, owner.Nomen.Name), Assigned(host.Ports.Inputs, owner, prior, next.Input))
                      select unit);

    private static Fin<T> Shaped<T>(Seq<Port> ports, IDocumentObject owner, Func<AbstractParameter, Grasshopper2.Data.ITree> tree) where T : notnull
        => ShapeArchive.Built(StateShape.Of<T>(), member => Located(ports, owner, member.Key).Bind(parameter => Optional(tree(parameter))).Bind(static held => toSeq(held.AllItems).Head))
            .Bind(made => Conversions.Cast<T>(made, typeof(T)));

    private static Seq<DocumentEdit> Assigned<TInput>(Seq<Port> ports, IDocumentObject owner, TInput prior, TInput next) where TInput : notnull
        => StateShape.Of<TInput>() switch {
            StateShape.Record { Members: var members } => members
                .Choose(member => from parameter in Located(ports, owner, member.Key)
                                  from value in Member(next, member)
                                  where !Equals(Member(prior, member), Some(value))
                                  select (DocumentEdit)new DocumentEdit.Assign(parameter, Grasshopper2.Data.Garden.ITreeFromList(new[] { value }, [], [])))
                .Strict(),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
        };

    private static Option<object> Member(object state, StateMember member) => Optional(state.GetType().GetProperty(member.Key.Identifier)).Bind(property => Optional(property.GetValue(state)));

    private static Option<AbstractParameter> Located(Seq<Port> ports, IDocumentObject owner, Key key)
        => ports.Find(port => string.Equals(port.Key.ToString(), key.Identifier, StringComparison.Ordinal))
            .Bind(port => owner is Grasshopper2.Components.Component component
                ? toSeq(component.Parameters.Inputs).Concat(component.Parameters.Outputs).OfType<AbstractParameter>()
                    .Find(parameter => string.Equals(parameter.CustomValues.Get(Wire.KeyName, string.Empty), port.Key.ToString(), StringComparison.Ordinal))
                : None);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BodyPaneHost(IDocumentObject owner) : Responses, IPaneHost, IResponsive {
    private static readonly Lazy<RasterPaneHost> s_platform = new(static () => new RasterPaneHost(TimeProvider.System));
    private static readonly Key s_pane = new Key.Named(nameof(BodyPaneHost));
    private readonly Atom<Func<HostSignal, IO<bool>>> _answer = Atom<Func<HostSignal, IO<bool>>>(static _ => IO.pure(false));
    private readonly Atom<(RectangleF Box, float Step)> _frame = Atom((Box: RectangleF.Empty, Step: 1f));
    private readonly Atom<uint> _painted = Atom(0u);
    private readonly Atom<Option<(uint Painted, float Step, Bitmap Picture)>> _held = Atom(Option<(uint Painted, float Step, Bitmap Picture)>.None);

    public Responses Responder => this;

    internal SizeF Minimum => new(Grasshopper2.Doc.Attributes.StandardLayout.LargeObjectWidth, Grasshopper2.Doc.Attributes.StandardLayout.LargeObjectHeight);

    internal SizeF Maximum => new(float.MaxValue, float.MaxValue);

    // --- [HOST]

    public IO<Stage> Stage => _frame.ValueIO.Map(static frame => new Stage(SKRect.Create(frame.Box.Width * frame.Step, frame.Box.Height * frame.Step), frame.Step));

    public IO<HostAppearance> Appearance
        => from platform in s_platform.Value.Appearance
           from skin in IO.lift(() => Conversions.Required(Editor.Instance?.Canvas?.Skin, subject: owner.InstanceId))
           select CanvasAppearance.Of(platform, skin);

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
        => _answer.SwapIO(_ => answer)
            .Bind(_ => CanvasAppearance.Changed.Within(_ => Appearance.Bind(appearance => Sent(new HostSignal.Appeared(appearance))).Map(static _ => unit)))
            .Scoped();

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => _painted.SwapIO(painted => painted + (uint)changes.Filter(static change => change is PaneChange.Painted).Count).Bind(_ => Redrawn);

    public IO<Unit> Run(bool frames) => Redrawn;

    public void Dispose() => _held.Value.Iter(static held => held.Picture.Dispose());

    private static IO<Unit> Redrawn => IO.lift(() => Optional(Editor.Instance?.Canvas).Iter(static canvas => canvas.ScheduleRedraw()));

    private IO<bool> Sent(HostSignal signal) => _answer.ValueIO.Bind(answer => answer(signal));

    // --- [DRAWING]

    internal Unit Painted(Func<float, Option<SKImage>, IO<SKImage>> picture, BodyScope scope) {
        (RectangleF Box, float Step) frame = _frame.Swap(_ => (scope.Box, float.Pow(2f, float.Round(float.Log2(float.Max(scope.Context.Zoom, 1f / 64f)) * 2f) / 2f)));
        uint painted = _painted.Value;
        Bitmap shown = _held.Value.Filter(held => held.Painted == painted && held.Step.Equals(frame.Step)).Map(static held => held.Picture).IfNone(() => Pictured(picture, painted, frame.Step));
        scope.Context.Graphics.DrawImage(shown, scope.Box);
        return unit;
    }

    private Bitmap Pictured(Func<float, Option<SKImage>, IO<SKImage>> picture, uint painted, float step) {
        using SKImage image = Session.Run(picture(step, None)).ThrowIfFail();
        using SKData encoded = image.Encode(SKEncodedImageFormat.Png, 100);
        Bitmap made = new(encoded.ToArray());
        Option<(uint Painted, float Step, Bitmap Picture)> prior = _held.Value;
        _ = _held.Swap(_ => Some((painted, step, made)));
        _ = prior.Iter(static held => held.Picture.Dispose());
        return made;
    }

    // --- [INPUT]

    private SKPoint Local(PointF point) => new((point.X - _frame.Value.Box.Left) * _frame.Value.Step, (point.Y - _frame.Value.Box.Top) * _frame.Value.Step);

    private Response Answered(InputEvent input) => Session.Run(Sent(new HostSignal.Received(s_pane, input))).IfFail(false) ? Response.Handled : Response.Ignored;

    private static KeyModifiers Held(Keys keys)
        => toSeq([(Mask: Application.Instance.CommonModifier, Flag: KeyModifiers.Primary), (Mask: Application.Instance.AlternateModifier, Flag: KeyModifiers.Option), (Mask: Keys.Shift, Flag: KeyModifiers.Shift)])
            .Filter(row => (keys & row.Mask) != Keys.None)
            .Fold(KeyModifiers.None, static (held, row) => held | row.Flag);

    private Response Pointed(EditPhase phase, ResponseMouseArgs args, int clicks)
        => Answered(new InputEvent.Pointer(phase, new PointerSample(Local(args.ContentLocation)), args.Buttons.HasFlag(MouseButtons.Alternate) ? PointerButton.Secondary : PointerButton.Primary, clicks) {
            Modifiers = Held(args.Modifiers),
        });

    public override Response MouseDown(ResponseMouseArgs e) => Pointed(EditPhase.Begin, e, 1);

    public override Response MouseDrag(ResponseMouseArgs e) => Pointed(EditPhase.Step, e, 0);

    public override Response MouseUp(ResponseMouseArgs e) => Pointed(EditPhase.Commit, e, 0);

    public override Response MouseDoubleClick(ResponseMouseArgs e) => Pointed(EditPhase.Commit, e, 2);

    public override void MouseOver(ResponseMouseArgs e) => _ = Answered(new InputEvent.Hover(Some(Local(e.ContentLocation))) { Modifiers = Held(e.Modifiers) });

    public override void MouseLeave() => _ = Answered(new InputEvent.Hover(None));

    public override Response MouseWheel(ResponseMouseArgs e)
        => Answered(new InputEvent.Scroll(EditPhase.Step, Local(e.ContentLocation), new Vector2(-e.Delta.Width, -e.Delta.Height)) { Modifiers = Held(e.Modifiers) });

    public override Response Rotation(ResponseRotationArgs e) => Answered(new InputEvent.Rotate(EditPhase.Step, Local(e.ContentLocation), float.DegreesToRadians(e.Rotation)));

    public override Response TextInput(TextInputEventArgs e) => Answered(new InputEvent.Inserted(e.Text));

    public override Response KeyDown(KeyEventArgs e) => Keyed(e).Map(key => Answered(new InputEvent.Pressed(key) { Modifiers = Held(e.Modifiers) })).IfNone(Response.Ignored);

    public override Response KeyUp(KeyEventArgs e) => Keyed(e).Map(key => Answered(new InputEvent.Released(key) { Modifiers = Held(e.Modifiers) })).IfNone(Response.Ignored);

    private static Option<KeyName> Keyed(KeyEventArgs args)
        => Conversions.Present(args.IsChar && !char.IsControl(args.KeyChar), args.KeyChar).Map(static held => (KeyName)char.ToLowerInvariant(held))
            || Conversions.Present(Enum.TryParse(args.Key.ToString(), out ConsoleKey console), console).Map(static held => (KeyName)held);
}
