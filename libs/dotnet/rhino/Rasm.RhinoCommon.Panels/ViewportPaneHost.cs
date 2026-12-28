using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Styling;
using Rasm.Skia.AppKit;
using Rasm.Skia.Eto;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ViewportPaneHost : IPaneHost {
    private static readonly ConditionalWeakTable<Eto.Forms.Window, Atom<int>> s_receivers = [];
    private readonly ConditionalWeakTable<object, Task<Fin<Unit>>> _pending = [];
    private Option<Func<DataTransfer, EditPhase, IO<bool>>> _drop;
    private readonly OverlayHost _docked;
    private readonly Option<RhinoDoc> _doc;
    private readonly Option<ViewportArea> _area;
    private readonly bool _readsDepth;
    private EnvIO? _scope = EnvIO.New(token: CancellationToken.None);
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private Presentation _shown = Presentation.Empty;
    private Presentation _overlaid = Presentation.Empty;
    private Option<uint> _pointedView;

    private ViewportPaneHost(OverlayHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area, bool readsDepth)
        => (_docked, _doc, _area, _readsDepth) = (docked, doc, area, readsDepth);

    internal IO<Unit> Presented { private get; set; } = unitIO;

    // --- [LIFECYCLE]

    internal static IO<ViewportPaneHost> Open(OverlayHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area = default, bool readsDepth = false)
        => Scopes.Transfer(() => new ViewportPaneHost(docked, doc, area, readsDepth), static host => host.Watches.Scoped(Optional(host._scope)).Map(_ => host));

    private IO<Unit> Watches
        => from pointed in (from document in _doc
                            from covered in _area
                            select Pointer.Events.In(document).Within(mouse => mouse.Kind switch {
                                MouseEventKind.Move or MouseEventKind.Enter or MouseEventKind.Hover =>
                                    (from sample in mouse.Sample
                                     from region in covered.Region(sample.View)
                                     select Moved(covered, region, mouse.Args, sample)).IfNone(Left),
                                MouseEventKind.Leave => mouse.Sample.Exists(sample => _pointedView != Some(sample.View.RuntimeSerialNumber)) ? unitIO : Left(),
                                MouseEventKind.EndMove or MouseEventKind.Down or MouseEventKind.EndDown or MouseEventKind.Up or MouseEventKind.EndUp or MouseEventKind.DoubleClick => unitIO,
                            })).IfNone(unitIO)
           from styled in RhinoAppearance.Changed.Within(_ => Appearance.Bind(appeared => Sent(appeared)).Map(static _ => unit))
           from typed in when(OperatingSystem.IsWindows() && _area.IsSome, HeldKeys.Pressed.Within(Pressed)).As()
           select unit;

    // --- [KEYBOARD]

    internal static Func<NSEvent, Option<NSResponder>, bool>? InterceptsKey(RhinoDoc document) => OperatingSystem.IsMacOS() ? Allowed(document) : null;

    [SupportedOSPlatform("macos")]
    private static unsafe Func<NSEvent, Option<NSResponder>, bool> Allowed(RhinoDoc document) => (pressed, responder) => {
        NSEventModifierMask modifiers = pressed.ModifierFlags & (NSEventModifierMask.AlternateKeyMask | NSEventModifierMask.CommandKeyMask
            | NSEventModifierMask.ControlKeyMask | NSEventModifierMask.ShiftKeyMask);
        return AppKitPaneHost.OutsideText(pressed, responder) && pressed.CharactersIgnoringModifiers is [var key, ..]
            && Native.Value<rhino_input_state>(document, state => PanelNative.rhino_input_state_read(document.RuntimeSerialNumber, state))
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
            : HeldKeys.Read.Bind(keys => Sent(new InputEvent.Pressed(key) { Modifiers = keys.Modifiers })).Map(static _ => unit);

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
            Stage measured => Staged(measured).Bind(stage => Sent(stage)),
            HostAppearance platform => HostTheme.Over(platform, _doc).Bind(appeared => Sent(appeared)),
            InputEvent or NodaTime.Duration or Option<Spot> or null => Sent(signal),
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
        => IO.lift(() => request is HostRequest.Drag drag ? drag with {
            At = _shown.Find(drag.Pane).Filter(_ => _overlaid.Find(drag.Pane).IsNone).Map(pane => pane.Staged(drag.At)).IfNone(drag.At),
            Outside = drag.Outside || _drop.Map<Func<EditPhase, IO<bool>>>(receive => phase => receive(drag.Transfer, phase)),
        } : request).Bind(_docked.Request);

    internal IO<Unit> Receive(RhinoDoc doc, Func<DataTransfer, ViewportRef, Point2d, IO<Option<IO<Unit>>>> prepare) {
        IO<bool> Drop(DataTransfer transfer, EditPhase phase)
            => phase == EditPhase.Cancel ? IO.pure(value: false)
                : Pointer.Over(doc).Bind(hit => hit.Filter(held => _area.Bind(area => area.Region(held.Row.View)).IsSome)
                    .Traverse(held => prepare(transfer, held.Row, new Point2d(held.At.X, held.At.Y))).As())
                    .Bind(accepted => accepted.Flatten().Match(Some: apply => when(phase == EditPhase.Commit, apply).As().Map(static _ => true),
                        None: static () => IO.pure(value: false))).Bracket();

        IO<Unit> Offered(Eto.Forms.DragEventArgs args, EditPhase phase)
            => EtoTransfer.Read(args.Data).Match(
                Some: transfer => Drop(transfer, phase).Bind(taken => when(taken, IO.lift(() => ignore(args.Effects = args.AllowedEffects.HasFlag(Eto.Forms.DragEffects.Copy)
                    ? Eto.Forms.DragEffects.Copy : args.AllowedEffects))).As()),
                None: static () => unitIO);

        IO<Unit> Listening(Eto.Forms.Window window) {
            Atom<int> receivers = s_receivers.GetValue(window, static owner => Atom(owner.AllowDrop ? 1 : 0));
            HostEvent<Eto.Forms.DragEventArgs> moving = HostEvent.Of<Eto.Forms.DragEventArgs>(handler => window.DragEnter += handler, handler => window.DragEnter -= handler)
                + HostEvent.Of<Eto.Forms.DragEventArgs>(handler => window.DragOver += handler, handler => window.DragOver -= handler);
            return from listening in Scopes.Acquired(receivers.SwapIO(static count => count + 1).Bind(count => when(count is 1,
                       IO.lift(() => ignore(window.AllowDrop = true))).As()),
                       _ => receivers.SwapIO(static count => count - 1).Bind(count => when(count is 0, IO.lift(() => ignore(window.AllowDrop = false))).As()).OnMainThread)
                   from over in moving.Within(args => Offered(args, EditPhase.Step))
                   from dropped in HostEvent.Of<Eto.Forms.DragEventArgs>(handler => window.DragDrop += handler, handler => window.DragDrop -= handler)
                       .Within(args => Offered(args, EditPhase.Commit))
                   select unit;
        }

        return (from ready in IO.lift(() => ignore(_drop = Some<Func<DataTransfer, EditPhase, IO<bool>>>(Drop)))
                from host in IO.lift(() => Optional(Rhino.UI.RhinoEtoApp.MainWindowForDocument(doc)))
                from watched in host.Traverse(Listening).As()
                select unit).OnMainThread;
    }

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

    private IO<Unit> Left() => _pointedView.IsNone ? unitIO
        : IO.lift(() => ignore(_pointedView = None)) >> Sent(Option<Spot>.None).Map(static _ => unit);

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
               from pointed in Sent(Some(new Spot(new Vector2(at.X, at.Y), relative, region.Key, read)))
               select unit;
    }

    // --- [CLEANUP]

    public void Dispose() {
        Presented = unitIO;
        EnvIO? scope;
        lock (_pending)
            scope = Interlocked.Exchange(ref _scope, value: null);

        scope?.Source.Cancel();
        scope?.Dispose();
    }
}
