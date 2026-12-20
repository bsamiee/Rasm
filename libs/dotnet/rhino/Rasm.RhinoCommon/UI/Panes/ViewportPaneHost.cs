using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Depth;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Eto;
using Rasm.Presentation.Eto.Panes;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rhino;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ViewportPaneHost(PaneHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area) : IPaneHost {

    // --- [STATE]

    private sealed record Routed {
        internal HashMap<Key, PanePlane> Opened { get; init; }
        internal HashMap<Key, PaneChange.Placed> Controls { get; init; }
        internal HashMap<Key, PaneChange.Moved> Moves { get; init; }
        internal HashMap<Key, PaneChange.Touchable> Touches { get; init; }
        internal HashMap<Key, PaneChange.Painted> Paints { get; init; }
        internal HashMap<Key, PaneChange.Backed> Backs { get; init; }
        internal Option<Key> Entering { get; init; }
        internal Option<Key> Focused { get; init; }
        internal Seq<PaneChange> Docked { get; init; }
        internal Seq<PaneChange> Tagged { get; init; }

        internal bool Framed(Key pane) => Opened.Find(pane).Exists(static plane => plane == PanePlane.Framed);

        internal Routed Editing(Option<Key> next, PaneChange change) {
            Seq<PaneChange> leaving = Entering.Filter(previous => next != Some(previous)).ToSeq()
                .Map(static PaneChange (previous) => new PaneChange.Closed(previous));
            Seq<PaneChange> opening = next.Filter(current => Entering != Some(current)).ToSeq().Bind(Replayed);
            return this with {
                Entering = next,
                Docked = next.IsNone ? Docked.Add(change) + leaving : (Docked + leaving + opening).Add(change),
            };
        }

        private Seq<PaneChange> Replayed(Key pane)
            => Seq(
                    Some<PaneChange>(new PaneChange.Opened(pane, PanePlane.Above)),
                    Moves.Find(pane).Map(static held => (PaneChange)held),
                    Backs.Find(pane).Map(static held => (PaneChange)held),
                    Touches.Find(pane).Map(static held => (PaneChange)held),
                    Paints.Find(pane).Map(static held => (PaneChange)held))
                .Somes();
    }

    private static readonly Seq<(HeldKey Held, KeyModifiers Modifiers)> s_modifiers =
        [(HeldKey.Control, KeyModifiers.Primary), (HeldKey.Option, KeyModifiers.Option), (HeldKey.Shift, KeyModifiers.Shift)];

    private readonly ConditionalWeakTable<object, Task<Fin<Unit>>> _pending = [];
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Atom<Routed> _routed = Atom(new Routed());
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private Option<uint> _pointedView;

    internal IO<Unit> Refreshed { private get; set; } = unitIO;
    internal bool PointerDepth { private get; init; }

    // --- [KEYBOARD]

    internal static Option<Func<KeyGuardContext, bool>> InterceptsKey(RhinoDoc document) => OperatingSystem.IsMacOS() ? Some<Func<KeyGuardContext, bool>>(context => Allowed(document, context)) : None;

    [SupportedOSPlatform("macos")]
    private static unsafe bool Allowed(RhinoDoc document, KeyGuardContext context) {
        NSEventModifierMask modifiers = context.Event.ModifierFlags & (NSEventModifierMask.AlternateKeyMask | NSEventModifierMask.CommandKeyMask
            | NSEventModifierMask.ControlKeyMask | NSEventModifierMask.ShiftKeyMask);
        return context.InOwnedWindow && context.Event.CharactersIgnoringModifiers is [var key, ..]
            && context.FirstResponder.ForAll(static responder => responder is not NSText)
            && Native.Value<rhino_input_state_flags>(document, state => HostNative.rhino_input_state_read(document.RuntimeSerialNumber, state))
                is Fin<rhino_input_state_flags>.Succ(var flags) && Accepts(flags, modifiers, key);
    }

    [SupportedOSPlatform("macos")]
    private static bool Accepts(rhino_input_state_flags state, NSEventModifierMask modifiers, char key) {
        bool plain = modifiers is default(NSEventModifierMask) or NSEventModifierMask.ShiftKeyMask && !char.IsControl(key) && key < (char)NSFunctionKey.UpArrow;
        bool entry = char.IsDigit(key) || key is '-' or '+' or '.' or '(' or '\t' or '\u0019' or '\r' or '\u0003'
            || (NSFunctionKey)key is NSFunctionKey.UpArrow or NSFunctionKey.DownArrow or NSFunctionKey.LeftArrow or NSFunctionKey.RightArrow;
        return !state.HasFlag(rhino_input_state_flags.overlay_entering)
            && !(state.HasFlag(rhino_input_state_flags.in_command) && (key == '\u001b' || plain))
            && !(state.HasFlag(rhino_input_state_flags.prompt_active) && plain)
            && !(state.HasFlag(rhino_input_state_flags.overlay_focused) && entry);
    }

    // --- [STAGE]

    public IO<Stage> Stage => docked.Hosted.Stage.Bind(measured => area.Map(held => held.Staged(measured)).IfNone(() => IO.pure(measured)));

    public IO<HostAppearance> Appearance => docked.Hosted.Appearance.Bind(platform => RhinoAppearance.Over(platform, doc));

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
        => from kept in IO.lift(() => ignore(_answer = answer))
           from registered in docked.Hosted.Listen(signal => IO.lift(() => Session.Run(Rewritten(signal))))
           from pointed in Follow.Scoped(Some(_scope))
           from followed in RhinoAppearance.Changed.Within(_ => Appearance.Bind(appeared => Sent(new HostSignal.Appeared(appeared))).Map(unit)).Scoped(Some(_scope))
           from typed in when(OperatingSystem.IsWindows() && area.IsSome, HeldKeys.Pressed.Within(Pressed).Scoped(Some(_scope))).As()
           select unit;

    public IO<Unit> Dispatch(object owner, IO<Unit> actions)
        => IO.lift(() => {
            lock (_pending) {
                IO<Unit> wait = _pending.TryGetValue(owner, out Task<Fin<Unit>>? previous) && !previous.IsCompleted
                    ? Session.Waited<Fin<Unit>>(previous.WaitAsync).Map(unit)
                    : unitIO;
                CancellationToken token = _scope.Token;
                IO<Unit> queued = wait >> IO.lift(token.ThrowIfCancellationRequested) >> actions.OnMainThread;
                _pending.AddOrUpdate(owner, Session.StartAsync(queued, nameof(Dispatch)));
                return unit;
            }
        });

    internal IO<bool> Sent(HostSignal signal) => _answer(signal);

    private IO<Unit> Pressed(ConsoleKey key)
        => from keys in HeldKeys.Read
           let routed = _routed.Value
           from sent in (routed.Focused || toSeq(routed.Opened.Keys).Head)
               .Filter(_ => docked is not PaneHost.Raster { Host.Docked.HasFocus: true })
               .Traverse(pane => Sent(new HostSignal.Received(pane, new InputEvent.Pressed(key) {
                   Modifiers = s_modifiers.Filter(row => keys.HasFlag(row.Held)).Fold(KeyModifiers.None, static (held, row) => held | row.Modifiers),
               }))).As()
           select unit;

    private IO<bool> Rewritten(HostSignal signal)
        => signal switch {
            HostSignal.Staged { Stage: var measured } => area.Map(held => held.Staged(measured)).IfNone(() => IO.pure(measured)).Bind(stage => Sent(new HostSignal.Staged(stage))),
            HostSignal.Appeared { Appearance: var platform } => RhinoAppearance.Over(platform, doc).Bind(appeared => Sent(new HostSignal.Appeared(appeared))),
            HostSignal.Received or HostSignal.Pointed or HostSignal.Ticked or HostSignal.Closed or HostSignal.Animating => Sent(signal),
        };

    // --- [CHANGES]

    internal HashMap<(Key Pane, Key Control), SKRect> Positions(Stage stage) {
        Routed routed = _routed.Value;
        return toHashMap(toSeq(routed.Controls.Values).Bind(placed => routed.Moves.Find(placed.Pane).ToSeq().Bind(moved =>
            (moved.Region.Bind(key => stage.Regions.Find(region => region.Key == key)) | stage.Regions.Head)
                .Map(static region => region.Frame).Filter(static frame => frame.Width > 0f && frame.Height > 0f).ToSeq().Bind(frame =>
                    toSeq(placed.Controls.AsIterable()).Map(control => {
                        SKRect box = SKRect.Intersect(control.Value.Frame, control.Value.Clip);
                        return ((placed.Pane, control.Key), SKRect.Create(
                            (moved.Frame.Left + box.Left - frame.Left) / frame.Width, (moved.Frame.Top + box.Top - frame.Top) / frame.Height,
                            box.Width / frame.Width, box.Height / frame.Height));
                    })))));
    }

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => from routed in _routed.SwapIO(held => changes.Fold(held with { Docked = [], Tagged = [] }, Route))
           from tagged in area.Traverse(held => held.Frames.Apply(routed.Tagged)).As()
           from passed in docked.Hosted.Apply(routed.Docked)
           select unit;

    public IO<Unit> Run(bool frames) => docked.Hosted.Run(frames) >> Refreshed;

    // --- [POINTER]

    private IO<Unit> Follow
        => doc.Bind(document => area.Map(covered => Pointer.Events.In(document).Within(mouse => mouse.Kind switch {
            MouseEventKind.Move or MouseEventKind.Enter or MouseEventKind.Hover =>
                (from sample in mouse.Sample
                 from region in covered.Region(sample.View)
                 select Moved(covered, region, mouse.Args, sample)).IfNone(Left),
            MouseEventKind.Leave => mouse.Sample.Exists(sample => _pointedView != Some(sample.View.RuntimeSerialNumber)) ? unitIO : Left(),
            MouseEventKind.EndMove or MouseEventKind.Down or MouseEventKind.EndDown or MouseEventKind.Up or MouseEventKind.EndUp or MouseEventKind.DoubleClick => unitIO,
        }))).IfNone(unitIO);

    private IO<Unit> Left() => _pointedView.IsNone ? unitIO
        : IO.lift(() => ignore(_pointedView = None)) >> Sent(new HostSignal.Pointed(None)).Map(unit);

    private IO<Unit> Moved(ViewportArea covered, StageRegion region, Rhino.UI.MouseCallbackEventArgs args,
        (Rhino.Display.RhinoView View, Guid Viewport, System.Drawing.Point Client) sample) {
        System.Drawing.Point client = sample.Client;
        SKPoint at = ViewportArea.At(sample.View, region, new Point2d(client.X, client.Y));
        Routed routed = _routed.Value;
        bool holds = routed.Touches.Exists((pane, touchable) => !routed.Framed(pane)
            && routed.Moves.Find(pane).Exists(moved => moved.Opacity > 0f && moved.Region.Bind(covered.Region).Bind(static other => other.Window) == region.Window
                && moved.Clip.Contains(at.X, at.Y) && touchable.Shapes.Exists(shape => shape.Holds(at - moved.Frame.Location))));
        Vector2 relative = region.Frame is { Width: > 0f, Height: > 0f } frame
            ? new Vector2((at.X - frame.Left) / frame.Width, (at.Y - frame.Top) / frame.Height)
            : Vector2.Zero;
        return from tracked in IO.lift(() => ignore(_pointedView = Some(sample.View.RuntimeSerialNumber)))
               from canceled in when(holds, IO.lift(() => ignore(args.Cancel = true))).As()
               from read in PointerDepth && sample.View.ClientRectangle.Contains(client)
                   ? use(() => sample.View.ActiveViewport).Bind(viewport => viewport.Id == sample.Viewport
                       ? DepthReading.AtClient(viewport, client) : IO.pure(Option<double>.None))
                       .Bracket().Catch(static _ => IO.pure(Option<double>.None))
                   : IO.pure(Option<double>.None)
               from pointed in Sent(new HostSignal.Pointed(Some(new Spot(new Vector2(at.X, at.Y), relative, region.Key, read))))
               select unit;
    }

    // --- [ROUTING]

    private static Routed Route(Routed held, PaneChange change)
        => change switch {
            PaneChange.Opened { Pane: var pane, Plane: var plane } => Sorted(held with { Opened = held.Opened.AddOrUpdate(pane, plane) }, pane, change),
            PaneChange.Moved moved => Sorted(held with { Moves = held.Moves.AddOrUpdate(moved.Pane, moved) }, moved.Pane, change),
            PaneChange.Touchable touchable => Sorted(held with { Touches = held.Touches.AddOrUpdate(touchable.Pane, touchable) }, touchable.Pane, change),
            PaneChange.Painted painted when held.Framed(painted.Pane) => Sorted(held with { Paints = held.Paints.AddOrUpdate(painted.Pane, painted) }, painted.Pane, change),
            PaneChange.Backed backed when held.Framed(backed.Pane) => Sorted(held with { Backs = held.Backs.AddOrUpdate(backed.Pane, backed) }, backed.Pane, change),
            PaneChange.Placed placed => Sorted(held with { Controls = held.Controls.AddOrUpdate(placed.Pane, placed) }, placed.Pane, change),
            PaneChange.Spoken { Pane: var pane } => Sorted(held, pane, change),
            PaneChange.Lifted { Pane: var pane } => Sorted(held, pane, change),
            PaneChange.Closed { Pane: var pane } => Sorted(held, pane, change) with {
                Opened = held.Opened.Remove(pane),
                Controls = held.Controls.Remove(pane),
                Moves = held.Moves.Remove(pane),
                Touches = held.Touches.Remove(pane),
                Paints = held.Paints.Remove(pane),
                Backs = held.Backs.Remove(pane),
                Entering = held.Entering.Filter(entering => entering != pane),
                Focused = held.Focused.Filter(focused => focused != pane),
            },
            PaneChange.Entering { Session: var session } => held.Editing(session.Map(static entered => entered.Pane).Filter(held.Framed), change),
            PaneChange.Focused { Pane: var pane } => held with { Focused = pane, Docked = held.Docked.Add(change) },
            PaneChange.Painted or PaneChange.Backed or PaneChange.Pointing or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing =>
                held with { Docked = held.Docked.Add(change) },
        };

    private static Routed Sorted(Routed held, Key pane, PaneChange change)
        => (held.Framed(pane), held.Entering.Exists(entering => entering == pane)) switch {
            (true, true) => held with { Tagged = held.Tagged.Add(change), Docked = held.Docked.Add(change) },
            (true, false) => held with { Tagged = held.Tagged.Add(change) },
            (false, _) => held with { Docked = held.Docked.Add(change) },
        };

    // --- [RELEASE]

    public void Dispose() {
        Refreshed = unitIO;
        _scope.Source.Cancel();
        _scope.Dispose();
    }
}
