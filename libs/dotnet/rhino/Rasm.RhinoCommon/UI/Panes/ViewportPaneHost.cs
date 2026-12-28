using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.AppKit;
using Rasm.Skia.Eto;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ViewportPaneHost : IPaneHost {
    private readonly ConditionalWeakTable<object, Task<Fin<Unit>>> _pending = [];
    private readonly IOverlayHost _docked;
    private readonly Option<RhinoDoc> _doc;
    private readonly Option<ViewportArea> _area;
    private readonly bool _readsDepth;
    private EnvIO? _scope = EnvIO.New(token: CancellationToken.None);
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private Presentation _shown = Presentation.Empty;
    private Presentation _overlaid = Presentation.Empty;
    private Option<uint> _pointedView;

    private ViewportPaneHost(IOverlayHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area, bool readsDepth)
        => (_docked, _doc, _area, _readsDepth) = (docked, doc, area, readsDepth);

    internal IO<Unit> Presented { private get; set; } = unitIO;

    // --- [LIFECYCLE]

    internal static IO<ViewportPaneHost> Open(IOverlayHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area = default, bool readsDepth = false)
        => Scopes.Transfer(() => new ViewportPaneHost(docked, doc, area, readsDepth), static host => host.Watches.Scoped(Optional(host._scope)).Map(_ => host));

    private IO<Unit> Watches
        => from pointed in Follow
           from styled in RhinoAppearance.Changed.Within(_ => Appearance.Bind(appeared => Sent(new HostSignal.Appeared(appeared))).Map(static _ => unit))
           from typed in when(OperatingSystem.IsWindows() && _area.IsSome, HeldKeys.Pressed.Within(Pressed)).As()
           select unit;

    public void Dispose() {
        Presented = unitIO;
        EnvIO? scope;
        lock (_pending)
            scope = Interlocked.Exchange(ref _scope, value: null);

        scope?.Source.Cancel();
        scope?.Dispose();
    }

    // --- [KEYBOARD]

    internal static Func<NSEvent, Option<NSResponder>, bool>? InterceptsKey(RhinoDoc document) => OperatingSystem.IsMacOS() ? Allowed(document) : null;

    [SupportedOSPlatform("macos")]
    private static unsafe Func<NSEvent, Option<NSResponder>, bool> Allowed(RhinoDoc document) => (pressed, responder) => {
        NSEventModifierMask modifiers = pressed.ModifierFlags & (NSEventModifierMask.AlternateKeyMask | NSEventModifierMask.CommandKeyMask
            | NSEventModifierMask.ControlKeyMask | NSEventModifierMask.ShiftKeyMask);
        return AppKitPaneHost.OutsideText(pressed, responder) && pressed.CharactersIgnoringModifiers is [var key, ..]
            && Native.Value<rhino_input_state>(document, state => HostNative.rhino_input_state_read(document.RuntimeSerialNumber, state))
                is Fin<rhino_input_state>.Succ({ flags: var flags }) && Accepts(flags, modifiers, key);
    };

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

    private IO<Unit> Pressed(ConsoleKey key)
        => _shown.Entering.IsSome || _docked is EtoPaneHost { Docked.HasFocus: true } ? unitIO
            : HeldKeys.Read.Bind(keys => Sent(new HostSignal.Received(new InputEvent.Pressed(key) { Modifiers = keys.Modifiers }))).Map(static _ => unit);

    // --- [STAGE]

    public IO<Stage> Stage => _docked.Stage.Bind(Staged);

    public IO<HostAppearance> Appearance => _docked.Appearance.Bind(platform => HostTheme.Over(platform, _doc));

    private IO<Stage> Staged(Stage measured) => _area.Map(held => held.Staged(measured)).IfNone(() => IO.pure(measured));

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
        => IO.lift(() => ignore(_answer = answer))
            >> _area.Traverse(held => held.Listen(answer)).As().Map(static _ => unit)
            >> _docked.Listen(signal => IO.lift(() => Session.Run(Rewritten(signal))));

    private IO<bool> Rewritten(HostSignal signal)
        => signal switch {
            HostSignal.Staged { Stage: var measured } => Staged(measured).Bind(stage => Sent(new HostSignal.Staged(stage))),
            HostSignal.Appeared { Appearance: var platform } => HostTheme.Over(platform, _doc).Bind(appeared => Sent(new HostSignal.Appeared(appeared))),
            HostSignal.Received or HostSignal.Pointed or HostSignal.Ticked or HostSignal.Closed => Sent(signal),
        };

    private IO<bool> Sent(HostSignal signal) => _answer(signal);

    // --- [WORK]

    public IO<T> Invoke<T>(IO<T> work) => work.OnMainThread;

    public IO<Unit> Dispatch(object owner, IO<Unit> actions)
        => IO.lift(() => {
            lock (_pending) {
                return Optional(_scope).Iter(scope => {
                    IO<Unit> wait = _pending.TryGetValue(owner, out Task<Fin<Unit>>? previous) && !previous.IsCompleted
                        ? Session.Waited(previous.WaitAsync).Map(unit)
                        : unitIO;
                    CancellationToken token = scope.Token;
                    IO<Unit> queued = wait >> IO.lift(token.ThrowIfCancellationRequested) >> actions.OnMainThread;
                    _pending.AddOrUpdate(owner, Session.StartAsync(queued, nameof(Dispatch)));
                });
            }
        });

    public IO<Unit> Request(HostRequest request)
        => IO.lift(() => request is HostRequest.Drag drag && _overlaid.Find(drag.Pane).IsNone
            ? _shown.Find(drag.Pane).Map<HostRequest>(pane => drag with { At = pane.Staged(drag.At) }).IfNone(request)
            : request).Bind(_docked.Request);

    // --- [PRESENTING]

    public IO<Unit> Present(Presentation next)
        => IO.lift(() => {
            Option<Key> raised = next.Entering.Map(static session => session.Pane).Filter(key => next.Find(key).Exists(static pane => pane.Plane == PanePlane.Framed));
            _shown = next;
            _overlaid = next with {
                Panes = next.Panes.Filter(pane => pane.Plane != PanePlane.Framed || raised == Some(pane.Key))
                    .Map(pane => pane.Plane == PanePlane.Framed ? pane with { Plane = PanePlane.Above, Region = _area.Bind(static held => held.Active) } : pane).Strict(),
            };
            return raised;
        }).Bind(raised => Seq(
            _area.Traverse(held => held.Frames.Present(next.Panes.Filter(static pane => pane.Plane == PanePlane.Framed).Strict(), raised)).As().Map(static _ => unit),
            _docked.Present(_overlaid),
            Presented).RunEvery());

    internal HashMap<(Key Pane, Key Control), SKRect> Positions(Stage stage)
        => toHashMap(
            from pane in _shown.Panes
            from region in (pane.Region.Bind(key => stage.Regions.Find(region => region.Key == key)) || stage.Active).ToSeq()
            let frame = region.Frame
            where frame is { Width: > 0f, Height: > 0f }
            from control in toSeq(pane.Controls.AsIterable())
            let box = SKRect.Intersect(control.Value.Frame, control.Value.Clip)
            select ((pane.Key, control.Key), SKRect.Create(
                (pane.Frame.Left + box.Left - frame.Left) / frame.Width, (pane.Frame.Top + box.Top - frame.Top) / frame.Height,
                box.Width / frame.Width, box.Height / frame.Height)));

    // --- [POINTER]

    private IO<Unit> Follow
        => (from document in _doc
            from covered in _area
            select Pointer.Events.In(document).Within(mouse => mouse.Kind switch {
                MouseEventKind.Move or MouseEventKind.Enter or MouseEventKind.Hover =>
                    (from sample in mouse.Sample
                     from region in covered.Region(sample.View)
                     select Moved(covered, region, mouse.Args, sample)).IfNone(Left),
                MouseEventKind.Leave => mouse.Sample.Exists(sample => _pointedView != Some(sample.View.RuntimeSerialNumber)) ? unitIO : Left(),
                MouseEventKind.EndMove or MouseEventKind.Down or MouseEventKind.EndDown or MouseEventKind.Up or MouseEventKind.EndUp or MouseEventKind.DoubleClick => unitIO,
            })).IfNone(unitIO);

    private IO<Unit> Left() => _pointedView.IsNone ? unitIO
        : IO.lift(() => ignore(_pointedView = None)) >> Sent(new HostSignal.Pointed(None)).Map(static _ => unit);

    private IO<Unit> Moved(ViewportArea covered, StageRegion region, Rhino.UI.MouseCallbackEventArgs args,
        (Rhino.Display.RhinoView View, Guid Viewport, System.Drawing.Point Client) sample) {
        System.Drawing.Point client = sample.Client;
        SKPoint at = ViewportArea.At(sample.View, region, new Point2d(client.X, client.Y));
        bool holds = _overlaid.Panes.Exists(pane => pane.Accepts(at, Touches.None) && covered.Window(pane.Region) == region.Window);
        Vector2 relative = region.Frame is { Width: > 0f, Height: > 0f } frame
            ? new Vector2((at.X - frame.Left) / frame.Width, (at.Y - frame.Top) / frame.Height)
            : Vector2.Zero;
        return from tracked in IO.lift(() => ignore(_pointedView = Some(sample.View.RuntimeSerialNumber)))
               from canceled in when(holds, IO.lift(() => ignore(args.Cancel = true))).As()
               from read in _readsDepth && sample.View.ActiveViewportID == sample.Viewport && sample.View.ClientRectangle.Contains(client)
                   ? DepthReading.Under(sample.View.ActiveViewport, client).Map(static hit => hit.Map(static found => found.Depth)).Bracket().Catch(static _ => IO.pure(Option<double>.None))
                   : IO.pure(Option<double>.None)
               from pointed in Sent(new HostSignal.Pointed(Some(new Spot(new Vector2(at.X, at.Y), relative, region.Key, read))))
               select unit;
    }
}
