using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.Eto;
using Rasm.Eto.Panes;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Depth;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rhino;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ViewportPaneHost(PaneHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area) : IPaneHost {

    // --- [STATE]

    private sealed record Pane(PanePlane Plane) {
        internal Option<PaneChange.Moved> Moved { get; init; }
        internal Option<PaneChange.Placed> Placed { get; init; }
        internal Option<PaneChange.Touchable> Touchable { get; init; }
        internal Option<PaneChange.Painted> Painted { get; init; }
        internal Option<PaneChange.Backed> Backed { get; init; }
        internal Option<PaneChange.Spoken> Spoken { get; init; }

        internal Seq<PaneChange> Replayed(Key key) => [
            new PaneChange.Opened(key, PanePlane.Above), .. Moved.ToSeq(), .. Backed.ToSeq(), .. Touchable.ToSeq(),
            .. Spoken.Map(static spoken => spoken with { Notices = [] }).ToSeq(), .. Placed.ToSeq(), .. Painted.ToSeq(),
        ];
    }

    private sealed record Routed {
        internal HashMap<Key, Pane> Panes { get; init; }
        internal Option<Key> Entering { get; init; }
        internal Option<Key> Focused { get; init; }
        internal Seq<PaneChange> Docked { get; init; }
        internal Seq<PaneChange> Tagged { get; init; }

        internal bool Framed(Key key) => Panes.Find(key).Exists(static pane => pane.Plane == PanePlane.Framed);

        internal Routed Editing(Option<Key> next, PaneChange change) {
            Seq<PaneChange> leaving = Entering.Filter(previous => next != Some(previous)).ToSeq().Map(static PaneChange (previous) => new PaneChange.Closed(previous));
            Seq<PaneChange> opening = next.Filter(current => Entering != Some(current)).ToSeq().Bind(key => Panes.Find(key).ToSeq().Bind(pane => pane.Replayed(key)));
            return this with { Entering = next, Docked = next.IsNone ? Docked.Add(change) + leaving : (Docked + leaving + opening).Add(change) };
        }
    }

    private static readonly Seq<(HeldKey Held, KeyModifiers Modifiers)> s_modifiers =
        [(HeldKey.Control, KeyModifiers.Primary), (HeldKey.Option, KeyModifiers.Option), (HeldKey.Shift, KeyModifiers.Shift)];

    private readonly ConditionalWeakTable<object, Task<Fin<Unit>>> _pending = [];
    private EnvIO? _scope = EnvIO.New(token: CancellationToken.None);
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
        => from scope in IO.lift(() => Conversions.Required(_scope, subject: this))
           from kept in IO.lift(() => ignore(_answer = answer))
           from registered in docked.Hosted.Listen(signal => IO.lift(() => Session.Run(Rewritten(signal))))
           from pointed in Follow.Scoped(Some(scope))
           from followed in RhinoAppearance.Changed.Within(_ => Appearance.Bind(appeared => Sent(new HostSignal.Appeared(appeared))).Map(unit)).Scoped(Some(scope))
           from typed in when(OperatingSystem.IsWindows() && area.IsSome, HeldKeys.Pressed.Within(Pressed).Scoped(Some(scope))).As()
           select unit;

    public IO<Unit> Dispatch(object owner, IO<Unit> actions)
        => IO.lift(() => {
            lock (_pending) {
                return Optional(_scope).Iter(scope => {
                    IO<Unit> wait = _pending.TryGetValue(owner, out Task<Fin<Unit>>? previous) && !previous.IsCompleted
                        ? Session.Waited<Fin<Unit>>(previous.WaitAsync).Map(unit)
                        : unitIO;
                    CancellationToken token = scope.Token;
                    IO<Unit> queued = wait >> IO.lift(token.ThrowIfCancellationRequested) >> actions.OnMainThread;
                    _pending.AddOrUpdate(owner, Session.StartAsync(queued, nameof(Dispatch)));
                });
            }
        });

    internal IO<bool> Sent(HostSignal signal) => _answer(signal);

    private IO<Unit> Pressed(ConsoleKey key)
        => from keys in HeldKeys.Read
           let routed = _routed.Value
           from sent in (routed.Focused || toSeq(routed.Panes.Keys).Head)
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

    internal HashMap<(Key Pane, Key Control), SKRect> Positions(Stage stage)
        => toHashMap(
            from pane in toSeq(_routed.Value.Panes.Values)
            from placed in pane.Placed.ToSeq()
            from moved in pane.Moved.ToSeq()
            from region in moved.Region.Match(key => stage.Regions.Find(region => region.Key == key), () => stage.Active).ToSeq()
            let frame = region.Frame
            where frame.Width > 0f && frame.Height > 0f
            from control in toSeq(placed.Controls.AsIterable())
            let box = SKRect.Intersect(control.Value.Frame, control.Value.Clip)
            select ((placed.Pane, control.Key), SKRect.Create(
                (moved.Frame.Left + box.Left - frame.Left) / frame.Width, (moved.Frame.Top + box.Top - frame.Top) / frame.Height,
                box.Width / frame.Width, box.Height / frame.Height)));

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
        bool holds = _routed.Value.Panes.Exists((_, pane) => pane.Plane != PanePlane.Framed
            && pane.Moved.Exists(moved => moved.Opacity > 0f && moved.Region.Bind(covered.Region).Bind(static other => other.Window) == region.Window
                && moved.Clip.Contains(at.X, at.Y) && pane.Touchable.Exists(hit => hit.Shapes.Exists(shape => shape.Holds(at - moved.Frame.Location)))));
        Vector2 relative = region.Frame is { Width: > 0f, Height: > 0f } frame
            ? new Vector2((at.X - frame.Left) / frame.Width, (at.Y - frame.Top) / frame.Height)
            : Vector2.Zero;
        return from tracked in IO.lift(() => ignore(_pointedView = Some(sample.View.RuntimeSerialNumber)))
               from canceled in when(holds, IO.lift(() => ignore(args.Cancel = true))).As()
               from read in PointerDepth && sample.View.ActiveViewportID == sample.Viewport && sample.View.ClientRectangle.Contains(client)
                   ? DepthReading.AtClient(sample.View.ActiveViewport, client).Bracket().Catch(static _ => IO.pure(Option<double>.None))
                   : IO.pure(Option<double>.None)
               from pointed in Sent(new HostSignal.Pointed(Some(new Spot(new Vector2(at.X, at.Y), relative, region.Key, read))))
               select unit;
    }

    // --- [ROUTING]

    private static Routed Route(Routed held, PaneChange change) {
        Routed Sent(Routed state, Key key) => state.Framed(key)
            ? state with { Tagged = state.Tagged.Add(change), Docked = state.Entering == Some(key) ? state.Docked.Add(change) : state.Docked }
            : state with { Docked = state.Docked.Add(change) };

        Routed Kept(Key key, Func<Pane, Pane> update) => Sent(held with { Panes = held.Panes.TrySetItem(key, update) }, key);

        return change switch {
            PaneChange.Opened opened => Sent(held with { Panes = held.Panes.AddOrUpdate(opened.Pane, new Pane(opened.Plane)) }, opened.Pane),
            PaneChange.Moved moved => Kept(moved.Pane, pane => pane with { Moved = moved }),
            PaneChange.Touchable hit => Kept(hit.Pane, pane => pane with { Touchable = hit }),
            PaneChange.Placed placed => Kept(placed.Pane, pane => pane with { Placed = placed }),
            PaneChange.Painted paint when held.Framed(paint.Pane) => Kept(paint.Pane, pane => pane with { Painted = paint }),
            PaneChange.Backed back when held.Framed(back.Pane) => Kept(back.Pane, pane => pane with { Backed = back }),
            PaneChange.Spoken spoken when held.Framed(spoken.Pane) => Kept(spoken.Pane, pane => pane with { Spoken = spoken }),
            PaneChange.Lifted lifted => Sent(held, lifted.Pane),
            PaneChange.Closed { Pane: var key } => Sent(held, key) with {
                Panes = held.Panes.Remove(key),
                Entering = held.Entering.Filter(entering => entering != key),
                Focused = held.Focused.Filter(focused => focused != key),
            },
            PaneChange.Entering entering => held.Editing(entering.Session.Map(static entered => entered.Pane).Filter(held.Framed), change),
            PaneChange.Focused focused => held with { Focused = focused.Pane, Docked = held.Docked.Add(change) },
            PaneChange.Painted or PaneChange.Backed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing =>
                held with { Docked = held.Docked.Add(change) },
        };
    }

    // --- [RELEASE]

    public void Dispose() {
        Refreshed = unitIO;
        EnvIO? scope;
        lock (_pending)
            scope = Interlocked.Exchange(ref _scope, value: null);

        scope?.Source.Cancel();
        scope?.Dispose();
    }
}
