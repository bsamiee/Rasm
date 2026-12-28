using System.Numerics;
using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Eto.Accessibility;
using Rasm.Eto.Input;
using Rasm.Eto.Rendering;
using Rasm.Eto.Styling;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Eto.Panes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class RasterPaneHost : IPaneHost {
    private sealed record FrameHold(Painting Painting, ResourceLease Lease) : IDisposable {
        public void Dispose() => Lease.Dispose();
    }

    private sealed record NativeSlot(Panel Clip, PixelLayout Inner, Control Control);

    private sealed record PendingDrag(PaneTicket Ticket, Transfer Transfer, Option<Bitmap> Preview, PointF Offset) : IDisposable {
        public void Dispose() => Preview.Iter(static image => image.Dispose());
    }

    private sealed record Owned(FloatingForm Form, Drawable Surface, PixelLayout Layout, RasterSurface Backing, EtoTextInput TextInput) : IDisposable {
        public void Dispose() => PaneChanges.Releasing([
            IO.lift(TextInput.Dispose),
            IO.lift(Form.Close),
            IO.lift(() => ignore(Form.Content = null)),
            IO.lift(() => ignore(Surface.Content = null)),
            IO.lift(Layout.Dispose),
            IO.lift(Surface.Dispose),
            IO.lift(Form.Dispose),
            IO.lift(Backing.Dispose),
        ]).Run();
    }

    private sealed record Pane(PaneSeat Seat, PlacedControls<NativeSlot> Controls) {
        internal Option<FrameHold> Held { get; init; }
        internal bool Live { get; init; }
        internal Seq<BackdropShape> Backdrops { get; init; }
        internal Option<AccessibilityTree> Spoken { get; init; }
        internal Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> PublishAccessibility, Action Released)> Provider { get; init; }
        internal Option<Owned> Window { get; init; }
    }

    private static readonly Seq<(MouseButtons Held, PointerButton Button)> s_buttons = [
        (MouseButtons.Primary, PointerButton.Primary),
        (MouseButtons.Alternate, PointerButton.Secondary),
        (MouseButtons.Middle, PointerButton.Auxiliary),
    ];

    private readonly TimeProvider _clock;
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly CancellationTokenSource _prefetching = new();
    private readonly RasterSurface _backing;
    private readonly Painter _painter;
    private readonly PixelLayout _layout = new();
    private readonly EventHandler _rendered;
    private readonly EtoTextInput _dockedTextInput;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private readonly PaneChanges _changes = new();
    private HashMap<Key, Pane> _panes;
    private Option<(Window Main, HashMap<Key, (Window Owner, RectangleF Frame)> Regions, SKRect Bounds)> _covered;
    private Option<Window> _window;
    private Option<PendingDrag> _pendingDrag;
    private Option<(Option<Key> Window, PaneTicket Ticket, SKPoint At, Transfer Transfer)> _drop;
    private HashMap<Keys, (PaneTicket Ticket, KeyEquivalent Name)> _down;
    private Option<Key> _hovered;
    private Option<Key> _pressed;
    private Option<(Option<Key> Window, PointF At)> _pointed;
    private Option<Stage> _lastStage;
    private (SKPoint Origin, SKPoint Shift) _placedAt;
    private int _clicks = 1;
    private int _applyingDepth;
    private bool _deferredStage;
    private bool _frames;
    private bool _renderingSubscribed;
    private bool _nonWpfTickQueued;
    private bool _disposed;

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Option<Action<Error>> Faulted { get; init; }

    public Drawable Docked { get; }

    public FontCollection Fonts { get; } = new();

    public RasterPaneHost(TimeProvider clock) {
        _clock = clock;
        using (Bitmap probe = new(1, 1, PixelFormat.Format32bppRgba))
        using (BitmapData data = probe.Lock())
            _painter = new Painter(new PaintDevice.Raster(), RasterSurface.Format(data), new SKSurfaceProperties(SKPixelGeometry.Unknown));
        _backing = new RasterSurface();
        _rendered = (_, _) => Ticked();
        Docked = Wired(new Drawable { Content = _layout, CanFocus = true }, None, _backing);
        _dockedTextInput = AttachTextInput(Docked, None);
        EventHandler<EventArgs> staged = (_, _) => Staged();
        Docked.LoadComplete += (_, _) => {
            _window = Optional(Docked.ParentWindow);
            _window.Iter(window => {
                window.LogicalPixelSizeChanged += staged;
                window.LocationChanged += staged;
            });
            _ = SyncRendering();
            _ = Staged();
        };
        Docked.UnLoad += (_, _) => {
            _window.Iter(window => {
                window.LogicalPixelSizeChanged -= staged;
                window.LocationChanged -= staged;
            });
            _window = None;
            _ = SyncRendering();
            _ = Staged();
        };
        Docked.Shown += (_, _) => {
            _ = SyncRendering();
            _ = Staged();
        };
        ignore(use(
                () => {
                    Application.Instance.IsActiveChanged += staged;
                    return staged;
                },
                static held => Application.Instance.IsActiveChanged -= held)
            .Bind(_ => use(EtoAppearance.Watch(
                Docked,
                Appearance.Bind(read => IO.lift(() => {
                    Floated.Iter(held => ignore(PaneHost.Observed(Changed(held.Pane.Seat.Ticket.Pane, StyledBackdrop, (_, next) =>
                        Invalidated(next, [SKRect.Create(next.Seat.Frame.Size)])).RunSafe(), nameof(Appearance), Some(ReportFailure))));
                    return ignore(Sent(new HostSignal.Appeared(read)));
                })),
                Some(ReportFailure))))
            .Run(_scope));
        Keyboard.ModifiersChanged += ModifiersChanged;
    }

    private bool ShownForFrames => !_disposed && ((Docked.Loaded && Docked.Visible) || Floated.Exists(static held => held.Window.Form.Visible));

    private void ReportFailure(Error error) => Faulted.Iter(log => log(error));

    private EtoTextInput AttachTextInput(Drawable surface, Option<Key> window)
        => new(surface, () => Editing(window),
            () => _changes.Ledger.Entering.IsNone ? KeyboardPane(window) : None,
            (pane, input) => Sent(new HostSignal.Received(pane, input)),
            session => _panes.Find(session.Pane).Map(pane => {
                (int start, int end) = session.Selection.Marked.IfNone(session.Selection.Range);
                SKRect at = session.FirstLine(start, end);
                SKPoint local = Seated(pane).Local;
                return new RectangleF(at.Left + local.X, at.Top + local.Y, at.Width, at.Height);
            }).ToNullable());

    private Option<TextSession> Editing(Option<Key> window, HostLedger? next = null)
        => (next ?? _changes.Ledger).Entering.Filter(session => _panes.Find(session.Pane).Exists(pane => pane.Window.IsSome ? window == Some(session.Pane) : window.IsNone));

    private Unit SyncTextInputs(HostLedger next) {
        _ = _dockedTextInput.Followed(Editing(None, next));
        return Floated.Iter(held => ignore(held.Window.TextInput.Followed(Editing(held.Pane.Seat.Ticket.Pane, next))));
    }

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(() => PaneHost.OnUi(Measured));

    public IO<HostAppearance> Appearance => EtoAppearance.Read(Docked, Fonts);

    public IO<Unit> Cover(Window main, HashMap<Key, (Window Owner, RectangleF Frame)> regions)
        => IO.lift(() => PaneHost.OnUi(() => {
            if (_disposed) return unit;
            _covered = regions switch {
                { IsEmpty: true } => None,
                _ => Some((main, regions, PaneHost.RegionUnion(toSeq(regions.Values).Filter(region => region.Owner.NativeHandle == main.NativeHandle).Map(static region => region.Frame) switch {
                    { IsEmpty: true } => toSeq(regions.Values).Map(static region => region.Frame),
                    var owned => owned,
                }, SKPoint.Empty))),
            };
            Floated.Iter(held => ignore(Framed(held.Pane, held.Window)));
            return Staged();
        }));

    private Option<Window> Owner(Option<Key> region)
        => region.Bind(key => _covered.Bind(held => held.Regions.Find(key))).Map(static held => held.Owner)
            || _covered.Map(static held => held.Main) || Optional(Docked.ParentWindow);

    private Seq<(Pane Pane, Owned Window)> Floated => toSeq(_panes.Values).Choose(static pane => pane.Window.Map(window => (pane, window)));

    private SKPoint Screened => Docked.Loaded switch { true => At(Docked.PointToScreen(PointF.Empty), SKPoint.Empty), false => SKPoint.Empty };

    private SKPoint Origin => _covered.Map(static held => held.Bounds.Location).IfNone(() => Screened);

    private SKPoint Shift => Origin - Screened;

    private float CurrentScale => Owner(None).Map(static window => window.LogicalPixelSize).IfNone(static () => Screen.PrimaryScreen.LogicalPixelSize);

    private Stage Measured() {
        SKRect docked = SKRect.Create(Screened, new SKSize(Docked.Width, Docked.Height));
        Option<Window> owner = Owner(None);
        HashMap<nint, SKRect> bounds = _covered.Map(static covered =>
            toHashMap(covered.Regions.Values.Where(region => region.Owner.NativeHandle != covered.Main.NativeHandle)
                .GroupBy(static region => region.Owner.NativeHandle)
                .Select(group => (group.Key, PaneHost.RegionUnion(toSeq(group.Select(static region => region.Frame)), covered.Bounds.Location))))).IfNone([]);
        return new Stage(
            _covered.Map(static held => SKRect.Create(held.Bounds.Size)).IfNone(SKRect.Create(docked.Size)),
            CurrentScale) {
            Panel = Some(docked).Filter(frame => Docked.Loaded && Docked.Visible && !frame.IsEmpty)
                .Bind(frame => _covered.Match(
                    Some: held => Skia.Layout.Stage.Edged(held.Bounds, frame),
                    None: () => Some((UnitPoint.Center, SKRect.Create(frame.Size))))),
            Regions = _covered.ToSeq().Bind(held => toSeq(held.Regions.AsIterable()).Map(region =>
                new StageRegion(region.Key, PaneHost.RegionUnion([region.Value.Frame], held.Bounds.Location)) {
                    Window = bounds.Find(region.Value.Owner.NativeHandle),
                })).Strict(),
            Window = Docked.Parent is Window,
            Activity = (
                _covered.IsSome || (Docked.Loaded && Docked.Visible),
                Application.Instance.IsActive && ((owner.ToSeq() + _covered.ToSeq()
                    .Bind(static held => toSeq(held.Regions.Values).Map(static region => region.Owner))).Exists(static window => window.HasFocus)
                    || Floated.Exists(static held => held.Window.Form.HasFocus))) switch {
                        (false, _) => Activity.Hidden,
                        (true, false) => Activity.Inactive,
                        (true, true) => Activity.Active,
                    },
        };
    }

    private (Drawable Surface, PixelLayout Layout, SKPoint Local) Seated(Pane pane)
        => pane.Window.Match(
            Some: static window => (window.Surface, window.Layout, SKPoint.Empty),
            None: () => (Docked, _layout, pane.Seat.Frame.Location + Shift));

    private Unit Framed(Pane pane, Owned window) {
        SKPoint origin = Origin;
        Owner(pane.Seat.Region).Filter(owner => Optional(window.Form.Owner).ForAll(held => held.NativeHandle != owner.NativeHandle)).Iter(owner => window.Form.Owner = owner);
        SKRect frame = pane.Seat.Frame;
        window.Form.Bounds = Rectangle.Round(new RectangleF(origin.X + frame.Left, origin.Y + frame.Top, frame.Width, frame.Height));
        window.Form.Opacity = pane.Seat.Placement.Map(static moved => moved.Opacity).IfNone(1f);
        return unit;
    }

    private Unit Staged() {
        if (_disposed) return unit;
        if (_applyingDepth > 0) {
            _deferredStage = true;
            return unit;
        }

        (SKPoint origin, SKPoint shift) = (Origin, Shift);
        if (_placedAt.Origin != origin) {
            Floated.Iter(held => ignore(Framed(held.Pane, held.Window)));
            _placedAt.Origin = origin;
        }

        if (_placedAt.Shift != shift) {
            Seq<IO<Unit>> moves = toSeq(_panes.Values).Filter(static pane => pane.Window.IsNone).Map(pane => Placed(pane));
            _ = PaneHost.Observed(PaneChanges.Releasing(moves).RunSafe().Map(_ => ignore(_placedAt.Shift = shift)), nameof(Staged), Some(ReportFailure));
            Docked.Invalidate(invalidateChildren: false);
        }

        Stage next = Measured();
        if (_lastStage == Some(next)) return unit;
        _lastStage = Some(next);
        return ignore(Sent(new HostSignal.Staged(next)));
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => PaneHost.OnUi(() => ignore(_answer = answer)));

    private bool Sent(HostSignal signal)
        => !_disposed && _changes.Admits(signal) && PaneHost.Observed(_answer(signal).RunSafe(), nameof(Sent), Some(ReportFailure)).IfFail(alternative: false);

    // --- [PACING]

    public IO<Unit> Run(bool frames)
        => IO.lift(() => PaneHost.OnUi(() => {
            if (_disposed) return unit;
            _frames = frames;
            return SyncRendering();
        }));

    private Unit SyncRendering() {
        if (EtoAppearance.Wpf(Docked)) return Rendered(_frames && ShownForFrames);
        if (_frames && ShownForFrames) Kicked();
        return unit;
    }

    [SupportedOSPlatform("windows")]
    private Unit Rendered(bool active) {
        if (active && !_renderingSubscribed) {
            System.Windows.Media.CompositionTarget.Rendering += _rendered;
            _renderingSubscribed = true;
        } else if (!active && _renderingSubscribed) {
            System.Windows.Media.CompositionTarget.Rendering -= _rendered;
            _renderingSubscribed = false;
        }

        return unit;
    }

    private void Kicked() => Docked.Invalidate(new Rectangle(Point.Empty, new Size(1, 1)), invalidateChildren: false);

    private Unit Ticked()
        => _frames && ShownForFrames
            ? ignore(Sent(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L)))))
            : SyncRendering();

    // --- [CHANGES]

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => IO.lift(() => PaneHost.OnUi(() => {
            if (_disposed) return unit;
            _applyingDepth++;
            try {
                return _changes.Apply(this, changes, Projected,
                    error => ignore(PaneHost.Recorded(nameof(Apply), error, Some(ReportFailure)))).RunSafe();
            } finally {
                _applyingDepth--;
                if (_applyingDepth is 0 && _deferredStage) {
                    _deferredStage = false;
                    _ = Staged();
                }
            }
        }));

    private Fin<Pane> Found(Key key) => _panes.Find(key).ToFin(Fault.Of(SkiaReason.Missing, key));

    private IO<Unit> Projected(PaneChange change, HostLedger nextLedger, Option<PaneTicket> ticket) {
        return change switch {
            PaneChange.Opened opened => IO.lift(() => nextLedger.Panes[opened.Pane]).Bind(seat =>
                seat.Plane == PanePlane.Docked ? IO.lift(() => Kept(seat, None)) : Windowed(seat)),
            PaneChange.Moved moved => IO.lift(() => Found(moved.Pane).Map(pane => (Prior: pane, Seat: nextLedger.Panes[moved.Pane])))
                .Bind(held => Changed(moved.Pane, pane => StyledBackdrop(pane with { Seat = held.Seat }),
                    (previous, next) => next.Window.Match(
                        Some: window => Framed(next, window),
                        None: () => Seq(previous, next).Iter(pane => ignore(Invalidated(pane, [SKRect.Create(pane.Seat.Frame.Size)])))))
                    .Bind(_ => IO.lift(() => Found(moved.Pane))).Bind(pane => Placed(pane))
                    .Bind(_ => when(held.Prior.Seat.Visible != held.Seat.Visible && nextLedger.KeyboardOwner == Some(moved.Pane),
                        IO.lift(() => Focusing(nextLedger.KeyboardOwner, nextLedger.Entering.IsSome))).As())),
            PaneChange.Painted painted => IO.lift(() => Found(painted.Pane).Map(prior => {
                FrameHold frame = new(painted.Painting, painted.Painting.Retain());
                Pane next = prior with { Held = Some(frame) };
                _panes = _panes.SetItem(painted.Pane, next);
                prior.Held.Iter(static held => held.Dispose());
                StartPrefetch(next.Seat.Ticket, painted.Painting);
                return Invalidated(next, painted.Damage.IsEmpty ? [painted.Painting.Bounds] : painted.Damage);
            })),
            PaneChange.Backed backed => Changed(
                backed.Pane,
                pane => StyledBackdrop(pane with { Backdrops = backed.Shapes }),
                (_, next) => Invalidated(next, [SKRect.Create(next.Seat.Frame.Size)])),
            PaneChange.Touchable => unitIO,
            PaneChange.Spoken spoken => Changed(spoken.Pane, pane => pane with { Spoken = spoken.Tree }, static (_, _) => unit).Bind(_ => PublishAccessibility(spoken.Pane, spoken.Notices)),
            PaneChange.Placed placed => IO.lift(() => Found(placed.Pane)).Bind(pane => Placed(pane, placed)),
            PaneChange.Pointing pointing => IO.lift(() => Floated.Map(static held => held.Window.Surface).Add(Docked).Iter(surface => surface.Cursor = Pointer(pointing.Cursor))),
            PaneChange.Entering => IO.lift(() => {
                _ = SyncTextInputs(nextLedger);
                return Focusing(nextLedger.KeyboardOwner, nextLedger.Entering.IsSome);
            }),
            PaneChange.Lifted lifted => ForTicket(held => IO.lift(() => Found(held.Pane).Bind(pane => Lifted(pane, lifted)))),
            PaneChange.Focused => IO.lift(() => Focusing(nextLedger.KeyboardOwner, nextLedger.Entering.IsSome)),
            PaneChange.Closed closed => IO.lift(() => Found(closed.Pane).Map(pane => {
                _panes = _panes.Remove(closed.Pane);
                _down = _down.Filter((_, key) => key.Ticket != pane.Seat.Ticket);
                _drop = _drop.Filter(held => held.Ticket != pane.Seat.Ticket);
                _hovered = _hovered.Filter(key => key != closed.Pane);
                Option<Window> returnTo = pane.Window.Filter(static owned => owned.Form.HasFocus)
                    .Bind(_ => Owner(pane.Seat.Region)).Filter(_ => nextLedger.KeyboardOwner.IsNone);
                return PaneChanges.Releasing([
                    IO.lift(() => _pendingDrag.Filter(drag => drag.Ticket == pane.Seat.Ticket).Iter(_ => RetirePendingDrag())),
                    IO.lift(() => _pressed.Filter(key => key == closed.Pane).Iter(_ => Released(Seated(pane).Surface))),
                    IO.lift(() => SyncTextInputs(nextLedger)),
                    IO.lift(() => Focusing(nextLedger.KeyboardOwner, nextLedger.Entering.IsSome)),
                    Released(pane),
                    IO.lift(() => returnTo.Iter(static owner => owner.Focus())),
                    IO.lift(SyncRendering),
                    IO.lift(() => pane.Window.IsSome ? unit : Invalidated(pane, [SKRect.Create(pane.Seat.Frame.Size)])),
                ]);
            })).Flatten(),
            PaneChange.Copied copied => IO.lift(() => EtoTransfer.Copy(copied.Transfer)),
            PaneChange.Pasting pasting => ForTicket(held => Requested(held, () => EtoTransfer.Read(Clipboard.Instance)
                .Map(InputEvent (transfer) => new InputEvent.Pasted(transfer, pasting.Request)))),
            PaneChange.Browsing browsing => ForTicket(held => Requested(held,
                () => new InputEvent.Picked(browsing.Field, Browse(Seated(_panes[held.Pane]).Surface, browsing.Rules, browsing.Current)))),
        };

        IO<Unit> ForTicket(Func<PaneTicket, IO<Unit>> run) => ticket.Traverse(run).As().Map(static _ => unit);
    }

    private static Pane StyledBackdrop(Pane pane)
        => pane with {
            Live = pane.Window.Exists(window => EtoAppearance.Wpf(window.Form) && WpfBackdrop.Apply(window.Form, pane.Seat.Frame.Size, pane.Backdrops)),
        };

    private IO<Unit> Requested(PaneTicket ticket, Func<Option<InputEvent>> read)
        => IO.lift(() => PaneHost.PostUi(() => ignore(_changes.Responded(ticket, read, Sent, ReportFailure))));

    private IO<Unit> PublishAccessibility(Key key, Seq<AccessibilityNotice> notices)
        => IO.lift(() => {
            Option<Unit> published =
                from pane in _panes.Find(key)
                from provider in pane.Provider
                from tree in pane.Spoken
                let placed = toHashMap(pane.Controls.Controls.AsIterable().Select(static entry => (entry.Key, entry.Value.Control.Control)))
                select provider.PublishAccessibility(SKRect.Create(Seated(pane).Local, pane.Seat.Frame.Size), tree, notices, placed);
            return published.IfNone(unit);
        });

    private IO<Unit> Changed(Key key, Func<Pane, Pane> change, Func<Pane, Pane, Unit> shown)
        => IO.lift(() => Found(key).Map(prior => {
            Pane next = change(prior);
            _panes = _panes.SetItem(key, next);
            return shown(prior, next);
        }));

    private Unit Kept(PaneSeat seat, Option<Owned> window) {
        Key key = seat.Ticket.Pane;
        _panes = _panes.Add(key, new Pane(seat, Placing(seat.Ticket)) {
            Window = window,
            Provider = EtoAppearance.Wpf(Docked)
                ? WpfAccessibility.Provided(window.Map(static held => held.Layout).IfNone(_layout),
                    input => _changes.Ledger.Owns(seat.Ticket) && Sent(new HostSignal.Received(key, input)),
                    () => _changes.Ledger.Owns(seat.Ticket) ? Focusing(Some(key)) : unit,
                    () => _changes.Ledger.Find(seat.Ticket).Bind(_ => _changes.Ledger.Entering.Filter(session => session.Pane == key)))
                : None,
        });
        return unit;
    }

    private IO<Unit> Windowed(PaneSeat seat) {
        Key key = seat.Ticket.Pane;
        return IO.lift(() => Owner(None).ToFin(Fault.Of(SkiaReason.Refused, key)))
            .Bind(owner => IO.lift(static () => new RasterSurface()).Transferring(
                backing => Arranged(owner, backing), static backing => IO.lift(backing.Dispose)));

        IO<Unit> Arranged(Window owner, RasterSurface backing)
            => IO.lift(static () => new PixelLayout()).Transferring(layout =>
                IO.lift(static () => new Drawable()).Transferring(surface => Embedded(owner, backing, layout, surface),
                    static surface => IO.lift(() => ignore(surface.Content = null)).Ensuring(IO.lift(surface.Dispose))),
                static layout => IO.lift(layout.Dispose));

        IO<Unit> Embedded(Window owner, RasterSurface backing, PixelLayout layout, Drawable surface)
            => IO.lift(() => {
                surface.Content = layout;
                surface.CanFocus = true;
                _ = Wired(surface, key, backing);
            }).Bind(_ => IO.lift(() => AttachTextInput(surface, key)).Transferring(
                input => IO.lift(static () => new FloatingForm()).Transferring(
                    form => Show(form, owner, new Owned(form, surface, layout, backing, input)),
                    static form => IO.lift(form.Close).Ensuring(IO.lift(() => ignore(form.Content = null))).Ensuring(IO.lift(form.Dispose))),
                static input => IO.lift(input.Dispose)));

        IO<Unit> Show(FloatingForm form, Window owner, Owned window)
            => IO.lift(() => {
                form.Owner = owner;
                form.WindowStyle = WindowStyle.None;
                form.ShowInTaskbar = false;
                form.ShowActivated = false;
                form.Content = window.Surface;
                form.Closed += (_, _) => {
                    if (!_disposed && _changes.Ledger.Owns(seat.Ticket)) _ = Sent(new HostSignal.Closed(key));
                };
                _ = Kept(seat, Some(window));
                form.Show();
                return SyncRendering();
            }).Ensuring(outcome => outcome.IsSucc ? unitIO : IO.lift(() => {
                Option<Pane> installed = _panes.Find(key).Filter(pane => pane.Seat.Ticket == seat.Ticket);
                _panes = _panes.Remove(key);
                return installed;
            }).Bind(installed => installed.Traverse(pane => IO.lift(() => pane.Provider.Iter(static provider => provider.Released())))
                .As().Map(static _ => unit)));
    }

    private Unit Focusing(Option<Key> pane, bool editing = false)
        => pane.Bind(_panes.Find).Filter(static held => held.Seat.Visible).Match(
            Some: held => {
                Drawable surface = Seated(held).Surface;
                if (surface.HasFocus || (!editing && PlacedFocus(held))) return unit;
                held.Window.Iter(static window => {
                    if (!window.Form.HasFocus) window.Form.Focus();
                });
                surface.Focus();
                return unit;
            },
            None: () => Floated.Find(static held => held.Window.Form.HasFocus).Bind(held => Owner(held.Pane.Seat.Region)).Iter(static owner => owner.Focus()));

    private static bool PlacedFocus(Pane pane)
        => pane.Controls.Controls.Values.Any(static slot => slot.Control.Control.HasFocus
            || (EtoAppearance.Wpf(slot.Control.Clip) && KeyboardWithin(slot.Control.Clip)));

    [SupportedOSPlatform("windows")]
    private static bool KeyboardWithin(Control control)
        => control.ControlObject is System.Windows.UIElement { IsKeyboardFocusWithin: true };

    // --- [CONTROLS]

    private IO<Unit> Placed(Pane pane, PaneChange.Placed? change = null) {
        PaneTicket ticket = pane.Seat.Ticket;
        PlacedControls<NativeSlot> prior = pane.Controls;
        SKPoint origin = Seated(pane).Local;
        Option<SKRect> clip = Some(pane.Seat.Placement.Filter(_ => pane.Seat.Visible)
            .Map(moved => SKRect.Create(moved.Clip.Location + origin - moved.Frame.Location, moved.Clip.Size)).IfNone(SKRect.Empty));
        IO<(PlacedControls<NativeSlot> Next, Option<Error> Cleanup)> placement = change is { } pieces
            ? prior.Settled(pieces, _changes.Speech(ticket) || pane.Spoken, Adopted)
            : prior.Repositioned(origin, clip, Adopted);
        return placement.Bind(settled => IO.lift(() => _panes.Find(ticket.Pane)
                .Filter(current => current.Seat.Ticket == ticket && ReferenceEquals(current.Controls, settled.Next))
                .Iter(current => {
                    toSeq(current.Controls.Controls.Values).Iter(held => Styled(current, held.Control));
                    if (EtoAppearance.Wpf(Docked) && current.Window.IsNone) StackedControls();
                }))
            .Bind(_ => PublishAccessibility(ticket.Pane, []))
            .Ensuring(IO.lift(() => settled.Cleanup.Iter(ReportFailure))));

        IO<Unit> Adopted(PlacedControls<NativeSlot> next)
            => IO.lift(() => _panes.Find(ticket.Pane)
                .Filter(current => _changes.Ledger.Owns(ticket) && ReferenceEquals(current.Controls, prior))
                .ToFin(Fault.Of(SkiaReason.Refused, ticket))
                .Map(current => ignore(_panes = _panes.SetItem(ticket.Pane, current with { Controls = next }))));
    }

    [SupportedOSPlatform("windows")]
    private void StackedControls()
        => toSeq(_panes.Values.Where(static pane => pane.Window.IsNone).OrderBy(static pane => pane.Seat.StackOrder).Index())
            .Iter(held => toSeq(held.Item.Controls.Controls.Values).Iter(slot => {
                if (slot.Control.Clip.ControlObject is System.Windows.UIElement element)
                    System.Windows.Controls.Panel.SetZIndex(element, held.Index);
            }));

    private PlacedControls<NativeSlot> Placing(PaneTicket ticket)
        => new(
            (key, at, node) => Native(key, node).Bind(control => IO.lift(() => _panes.Find(ticket.Pane)
                .Filter(held => _changes.Ledger.Owns(ticket) && held.Seat.Ticket == ticket).ToFin(Fault.Of(SkiaReason.Refused, ticket)))
                .Bind(held => IO.lift(() => new NativeSlot(new Panel(), new PixelLayout(), control))
                    .Transferring(placed => IO.lift(() => Mounted(held, placed, at)), Detached))),
            (placed, at) => IO.lift(() => _panes.Find(ticket.Pane)
                .Filter(held => held.Seat.Ticket == ticket)
                .Fold(placed, (control, held) => Slotted(held, control, at))),
            Detached);

    private NativeSlot Mounted(Pane pane, NativeSlot placed, (SKRect Frame, SKRect Clip) at) {
        (_, PixelLayout layout, _) = Seated(pane);
        placed.Clip.Content = placed.Inner;
        if (EtoAppearance.Wpf(placed.Clip)) ClipToBounds(placed.Clip);
        if (OperatingSystem.IsMacOS() && placed.Clip.ControlObject is AppKit.NSView native) native.ClipsToBounds = true;
        placed.Inner.Add(placed.Control, 0, 0);
        layout.Add(placed.Clip, 0, 0);
        return Slotted(pane, placed, at);
    }

    [SupportedOSPlatform("windows")]
    private static void ClipToBounds(Panel clip) {
        if (clip.ControlObject is System.Windows.FrameworkElement native) native.ClipToBounds = true;
    }

    private static IO<Unit> Detached(NativeSlot placed)
        => IO.lift(placed.Control.Detach)
            .Ensuring(IO.lift(placed.Clip.Detach))
            .Ensuring(IO.lift(() => ignore(placed.Clip.Content = null)))
            .Ensuring(IO.lift(placed.Inner.Dispose))
            .Ensuring(IO.lift(placed.Clip.Dispose));

    private NativeSlot Slotted(Pane pane, NativeSlot placed, (SKRect Frame, SKRect Clip) at) {
        (_, PixelLayout layout, _) = Seated(pane);
        SKRectI clip = SKRectI.Ceiling(at.Clip, outwards: true);
        SKRectI control = SKRectI.Round(SKRect.Create(at.Frame.Location - new SKPoint(clip.Left, clip.Top), at.Frame.Size));
        placed.Clip.Visible = !clip.IsEmpty;
        layout.Move(placed.Clip, clip.Left, clip.Top);
        placed.Inner.Move(placed.Control, control.Left, control.Top);
        placed.Clip.Size = new Size(clip.Width, clip.Height);
        placed.Control.Size = new Size(control.Width, control.Height);
        Styled(pane, placed);
        return placed;
    }

    private static void Styled(Pane pane, NativeSlot placed) {
        float opacity = pane.Seat.Placement.Filter(_ => pane.Seat.Visible).Map(static moved => float.Min(moved.Opacity, 1f)).IfNone(0f);
        if (EtoAppearance.Wpf(placed.Clip)) SetOpacity(placed.Clip, opacity);
        else if (OperatingSystem.IsMacOS() && placed.Clip.ControlObject is AppKit.NSView native) native.AlphaValue = opacity;
    }

    [SupportedOSPlatform("windows")]
    private static void SetOpacity(Panel clip, float opacity) {
        if (clip.ControlObject is System.Windows.UIElement native) native.Opacity = opacity;
    }

    // --- [DRAWING]

    private Unit Invalidated(Pane pane, Seq<SKRect> areas) {
        (Drawable surface, _, SKPoint local) = Seated(pane);
        return areas.Iter(area => surface.Invalidate(Rectangle.Ceiling(new RectangleF(area.Left
            + local.X, area.Top + local.Y, area.Width, area.Height)), invalidateChildren: false));
    }

    private void Painted(SKCanvas canvas, Seq<(Pane Pane, SKPoint Local)> panes) {
        canvas.Clear(SKColors.Transparent);
        panes.Iter(held => (from frame in held.Pane.Held from place in held.Pane.Seat.Placement select (Frame: frame, Place: place)).Iter(drawn => {
            using SKAutoCanvasRestore restored = new(canvas);
            canvas.Translate(held.Local);
            bool floated = held.Pane.Window.IsSome;
            canvas.ClipRect(floated ? SKRect.Create(drawn.Place.Frame.Size) : SKRect.Create(drawn.Place.Clip.Location - drawn.Place.Frame.Location, drawn.Place.Clip.Size));
            _ = PaneHost.Observed(
                _painter.Composite(canvas, drawn.Frame.Painting, floated ? 1f : drawn.Place.Opacity, held.Pane.Live).RunSafe(),
                nameof(Painted),
                Some(ReportFailure));
        }));
    }

    private void StartPrefetch(PaneTicket ticket, Painting painting) {
        if (_disposed) return;
        float scale = CurrentScale;
        Action invalidate = () => ignore(PaneHost.PostUi(() => {
            if (_disposed || !_changes.Ledger.Owns(ticket)) return;
            _panes.Find(ticket.Pane).Iter(held => ignore(Invalidated(held, [SKRect.Create(held.Seat.Frame.Size)])));
        }));
        _painter.Prefetch(painting, scale, invalidate, error => ignore(PaneHost.Recorded(nameof(Painter.Prefetch), error, Some(ReportFailure))), _prefetching.Token);
    }

    // --- [TRANSFER]

    private Fin<Unit> Lifted(Pane pane, PaneChange.Lifted lifted) {
        Drawable surface = Seated(pane).Surface;
        return lifted.Preview.Traverse(preview => {
            using ResourceLease snapshotLease = preview.Retain();
            Size size = Size.Ceiling(new SizeF(preview.Bounds.Width, preview.Bounds.Height));
            Bitmap made = new(Size.Max(new Size(1, 1), size), PixelFormat.Format32bppRgba);
            return RasterSurface.Paint(made, SKRectI.Create(made.Width, made.Height), 1f, canvas => {
                canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
                _ = PaneHost.Observed(
                    _painter.Draw(canvas, preview, []).RunSafe(),
                    nameof(Lifted),
                    Some(ReportFailure));
            }).MapFail(error => fun(made.Dispose)().Return(error)).Map(_ => made);
        }).As().Map(image => {
            PointF offset = lifted.Preview.Map(preview => new PointF(lifted.At.X - preview.Bounds.Left, lifted.At.Y - preview.Bounds.Top)).IfNone(PointF.Empty);
            PendingDrag request = new(pane.Seat.Ticket, lifted.Transfer, image, offset);
            RetirePendingDrag();
            _pendingDrag = request;
            return OperatingSystem.IsMacOS() && surface.Platform.IsMac
                ? Begun(request)
                : PaneHost.PostUi(() => ignore(Begun(request)));

            Unit Begun(PendingDrag drag)
                => _pendingDrag.Filter(held => ReferenceEquals(held, drag)).Iter(held => {
                    _pendingDrag = None;
                    _ = DragAsync(held);
                });

            async Task DragAsync(PendingDrag held) {
                Fin<Unit> outcome = await IO.liftVAsync(async () => {
                    if (_disposed || !_changes.Ledger.Owns(held.Ticket)) return unit;
                    Released(surface);
                    await EtoTransfer.DragAsync(surface, held.Transfer, DragEffects.All, held.Preview.ValueUnsafe(), held.Offset).ConfigureAwait(true);
                    return unit;
                }).Ensuring(IO.lift(() => PaneHost.OnUi(held.Dispose))).RunSafeAsync().ConfigureAwait(true);
                _ = PaneHost.Observed(outcome, nameof(Lifted), Some(ReportFailure));
            }
        });
    }

    private void RetirePendingDrag() {
        Option<PendingDrag> pending = _pendingDrag;
        _pendingDrag = None;
        pending.Iter(static held => held.Dispose());
    }

    public static Option<string> Browse(Control owner, FileRules rules, Option<string> current)
        => rules.Choice.Switch((Owner: owner, Rules: rules, Current: current),
            open: static state => Filed(state.Owner, new OpenFileDialog(), state.Rules, state.Current),
            save: static state => Filed(state.Owner, new SaveFileDialog(), state.Rules, state.Current),
            folder: static state => Foldered(state.Owner, state.Current));

    private static Option<string> Filed(Control owner, FileDialog dialog, FileRules rules, Option<string> current) {
        using FileDialog shown = dialog;
        rules.Kinds.Iter(kind => shown.Filters.Add(new FileFilter(kind.Name, [.. kind.Extensions.Map(static extension => $".{extension}")])));
        current.Iter(path => shown.FileName = path);
        return shown.ShowDialog(owner) switch {
            DialogResult.Ok => Some(shown.FileName),
            _ => None,
        };
    }

    private static Option<string> Foldered(Control owner, Option<string> current) {
        using SelectFolderDialog shown = new();
        current.Iter(path => shown.Directory = path);
        return shown.ShowDialog(owner) switch {
            DialogResult.Ok => Some(shown.Directory),
            _ => None,
        };
    }

    // --- [INPUT]

    internal static SKPoint At(PointF location, SKPoint origin) => new(location.X + origin.X, location.Y + origin.Y);

    public static KeyModifiers Modifiers(Keys keys) {
        Application application = Application.Instance;
        Keys primary = application.CommonModifier;
        Keys alternate = application.AlternateModifier;
        return Seq(
                (Mask: primary, Flag: KeyModifiers.Primary),
                (Mask: alternate, Flag: KeyModifiers.Option),
                (Mask: Keys.Shift, Flag: KeyModifiers.Shift),
                (Mask: Keys.Control & ~(primary | alternate), Flag: KeyModifiers.Control))
            .Filter(row => (keys & row.Mask) is not Keys.None)
            .Fold(KeyModifiers.None, static (held, row) => held | row.Flag);
    }

    public static Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Keyed(KeyEventArgs args)
        => (args.Key switch {
            >= Keys.A and <= Keys.Z => Some<KeyEquivalent>((char)('a' + (args.Key - Keys.A))),
            >= Keys.D0 and <= Keys.D9 => Some<KeyEquivalent>((char)('0' + (args.Key - Keys.D0))),
            >= Keys.Keypad0 and <= Keys.Keypad9 => Some<KeyEquivalent>(ConsoleKey.NumPad0 + (args.Key - Keys.Keypad0)),
            >= Keys.F1 and <= Keys.F12 => Some<KeyEquivalent>(ConsoleKey.F1 + (args.Key - Keys.F1)),
            >= Keys.F13 and <= Keys.F24 => Some<KeyEquivalent>(ConsoleKey.F13 + (args.Key - Keys.F13)),
            Keys.ContextMenu => Some<KeyEquivalent>(ConsoleKey.Applications),
            Keys.Tab => Some<KeyEquivalent>(ConsoleKey.Tab),
            Keys.Enter => Some<KeyEquivalent>(ConsoleKey.Enter),
            Keys.Escape => Some<KeyEquivalent>(ConsoleKey.Escape),
            Keys.Space => Some<KeyEquivalent>(ConsoleKey.Spacebar),
            Keys.Backspace => Some<KeyEquivalent>(ConsoleKey.Backspace),
            Keys.Delete => Some<KeyEquivalent>(ConsoleKey.Delete),
            Keys.Insert => Some<KeyEquivalent>(ConsoleKey.Insert),
            Keys.Home => Some<KeyEquivalent>(ConsoleKey.Home),
            Keys.End => Some<KeyEquivalent>(ConsoleKey.End),
            Keys.PageUp => Some<KeyEquivalent>(ConsoleKey.PageUp),
            Keys.PageDown => Some<KeyEquivalent>(ConsoleKey.PageDown),
            Keys.Left => Some<KeyEquivalent>(ConsoleKey.LeftArrow),
            Keys.Right => Some<KeyEquivalent>(ConsoleKey.RightArrow),
            Keys.Up => Some<KeyEquivalent>(ConsoleKey.UpArrow),
            Keys.Down => Some<KeyEquivalent>(ConsoleKey.DownArrow),
            Keys.Minus => Some<KeyEquivalent>('-'),
            Keys.Subtract => Some<KeyEquivalent>(ConsoleKey.Subtract),
            Keys.Add => Some<KeyEquivalent>(ConsoleKey.Add),
            Keys.Multiply => Some<KeyEquivalent>(ConsoleKey.Multiply),
            Keys.Equal => Some<KeyEquivalent>('='),
            Keys.Comma => Some<KeyEquivalent>(','),
            Keys.Period => Some<KeyEquivalent>('.'),
            Keys.Decimal => Some<KeyEquivalent>(ConsoleKey.Decimal),
            Keys.Semicolon => Some<KeyEquivalent>(';'),
            Keys.Slash => Some<KeyEquivalent>('/'),
            Keys.Divide => Some<KeyEquivalent>(ConsoleKey.Divide),
            Keys.Grave => Some<KeyEquivalent>('`'),
            Keys.LeftBracket => Some<KeyEquivalent>('['),
            Keys.Backslash => Some<KeyEquivalent>('\\'),
            Keys.RightBracket => Some<KeyEquivalent>(']'),
            Keys.Quote => Some<KeyEquivalent>('\''),
            _ => None,
        }).Map(key => (key, Modifiers(args.Modifiers)));

    public static Option<PointerButton> Button(MouseButtons buttons) => s_buttons.Find(row => buttons.HasFlag(row.Held)).Map(static row => row.Button);

    public static Cursor Pointer(CursorShape shape)
        => Cursors.Cached(shape.Map(
            @default: CursorType.Default, pointer: CursorType.Pointer, text: CursorType.IBeam, crosshair: CursorType.Crosshair, move: CursorType.SizeAll,
            grab: CursorType.Move, grabbing: CursorType.Move, columnResize: CursorType.VerticalSplit, rowResize: CursorType.HorizontalSplit, notAllowed: CursorType.NotAllowed));

    [SupportedOSPlatform("windows")]
    private static Option<Stylus> WpfStylus(MouseEventArgs args)
        => System.Windows.Input.Stylus.CurrentStylusDevice is { } stylus
            ? Some(new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, stylus.Inverted))
            : None;

    private Option<Key> KeyboardPane(Option<Key> window) => window || _changes.Ledger.KeyboardOwner || _hovered;

    private bool Keyed(Option<Key> window, KeyEventArgs args) {
        Option<(PaneTicket Ticket, KeyEquivalent Name)> prior = _down.Find(args.Key);
        Option<PaneTicket> owner = prior.Map(static held => held.Ticket)
            || KeyboardPane(window).Bind(_changes.Ledger.Panes.Find).Map(static held => held.Ticket);
        return (from ticket in owner.Filter(_changes.Ledger.Owns)
                from keyed in Keyed(args)
                where Sent(new HostSignal.Received(ticket.Pane, new InputEvent.Pressed(keyed.Key) { Modifiers = keyed.Modifiers, Repeated = prior.IsSome }))
                select (Ticket: ticket, Name: keyed.Key)).Exists(held => {
                    if (_changes.Ledger.Owns(held.Ticket)) _down = _down.AddOrUpdate(args.Key, held);
                    return true;
                });
    }

    private bool Released(KeyEventArgs args) {
        Option<(PaneTicket Ticket, KeyEquivalent Name)> chord = _down.Find(args.Key);
        _down = _down.Remove(args.Key);
        return chord.Filter(held => _changes.Ledger.Owns(held.Ticket)).Exists(held =>
            Sent(new HostSignal.Received(held.Ticket.Pane, new InputEvent.Released(held.Name) { Modifiers = Modifiers(args.Modifiers) })));
    }

    private void ModifiersChanged(object? sender, EventArgs args)
        => _pointed.Bind(at => TargetAt(at.Window, at.At, Touches.None, capture: true))
            .Iter(held => ignore(Sent(new HostSignal.Received(held.Pane, new InputEvent.Hover(held.At) {
                Modifiers = Modifiers(Keyboard.Modifiers),
            }))));

    private void Released(Drawable surface) {
        _pressed = None;
        if (surface.IsMouseCaptured) surface.ReleaseMouseCapture();
    }

    private void Cancelled(Drawable surface)
        => (from key in _pressed
            from pane in _panes.Find(key)
            let seat = Seated(pane)
            where ReferenceEquals(seat.Surface, surface)
            select (Key: key, At: _pointed.Map(held => At(held.At, SKPoint.Empty - seat.Local)).IfNone(SKPoint.Empty)))
            .Iter(press => {
                Released(surface);
                ignore(Sent(new HostSignal.Received(press.Key, new InputEvent.Pointer(EditPhase.Cancel, press.At, PointerButton.Primary, 0))));
            });

    private Option<(Key Pane, SKPoint At)> TargetAt(Option<Key> window, PointF location, Touches takes, bool capture = false) {
        SKPoint stage = At(location, window.Bind(_changes.Ledger.Panes.Find).Map(static seat => seat.Frame.Location).IfNone(() => SKPoint.Empty - Shift));
        Option<(Key Pane, SKPoint At)> captured = capture
            ? _pressed.Bind(_changes.Ledger.Panes.Find).Filter(AtWindow).Map(pane => (pane.Ticket.Pane, At: pane.ToLocal(stage))) : None;
        Option<(Key Pane, SKPoint At)> hit = _changes.Ledger.Hit(stage, takes, AtWindow).Map(static aim => (aim.Pane.Ticket.Pane, aim.Local));
        return captured || hit;

        bool AtWindow(PaneSeat pane) => window.Match(Some: key => pane.Ticket.Pane == key, None: () => pane.Plane == PanePlane.Docked);
    }

    private Option<Key> Pointed(Option<Key> window, EditPhase phase, int clicks, MouseEventArgs args)
        => Button(args.Buttons).Match(
            Some: button => TargetAt(window, args.Location, button.Takes, capture: true)
                .Filter(aim => Sent(new HostSignal.Received(aim.Pane, new InputEvent.Pointer(phase, aim.At, button, clicks) {
                    Stylus = EtoAppearance.Wpf(Docked) ? WpfStylus(args) : None,
                    Modifiers = Modifiers(args.Modifiers),
                })))
                .Map(static aim => aim.Pane),
            None: () => Hovered(TargetAt(window, args.Location, Touches.None), Modifiers(args.Modifiers)));

    private Option<Key> Hovered(Option<(Key Pane, SKPoint At)> aim, KeyModifiers modifiers) {
        Option<Key> left = _hovered.Filter(prior => aim.ForAll(held => held.Pane != prior));
        _hovered = aim.Map(static held => held.Pane);
        left.Iter(prior => ignore(Sent(new HostSignal.Received(prior, new InputEvent.Hover(None) { Modifiers = modifiers }))));
        return aim.Filter(held => Sent(new HostSignal.Received(held.Pane, new InputEvent.Hover(held.At) { Modifiers = modifiers }))).Map(static held => held.Pane);
    }

    private DragEffects Dropped(Option<Key> window, EditPhase phase, DragEventArgs args) {
        KeyModifiers modifiers = Modifiers(args.Modifiers);
        Option<(Option<Key> Window, PaneTicket Ticket, SKPoint At, Transfer Transfer)> prior = _drop
            .Filter(held => phase != EditPhase.Cancel || held.Window == window);
        Option<(Option<Key> Window, PaneTicket Ticket, SKPoint At, Transfer Transfer)> next = phase == EditPhase.Cancel
            ? None
            : from aim in TargetAt(window, args.Location, Touches.Press)
              from pane in _changes.Ledger.Panes.Find(aim.Pane)
              from transfer in EtoTransfer.Read(args.Data)
              select (window, pane.Ticket, aim.At, transfer);
        _drop = phase == EditPhase.Cancel && prior.IsNone ? _drop : phase == EditPhase.Commit ? None : next;
        prior.Filter(old => next.ForAll(now => now.Ticket != old.Ticket)).Iter(old => ignore(Send(old.Ticket, EditPhase.Cancel, old.At, old.Transfer)));
        return next.Exists(held => Send(held.Ticket,
            phase == EditPhase.Step && prior.ForAll(old => old.Ticket != held.Ticket) ? EditPhase.Begin : phase, held.At, held.Transfer))
            ? args.AllowedEffects : DragEffects.None;

        bool Send(PaneTicket ticket, EditPhase action, SKPoint at, Transfer transfer)
            => _changes.Ledger.Owns(ticket) && Sent(new HostSignal.Received(ticket.Pane, new InputEvent.Drop(action, at, transfer) { Modifiers = modifiers }));
    }

    private Drawable Wired(Drawable surface, Option<Key> window, RasterSurface backing) {
        MagnificationGesture magnified = new();
        RotationGesture rotated = new();
        surface.AllowDrop = true;
        surface.Gestures.Add(magnified);
        surface.Gestures.Add(rotated);
        surface.Paint += (_, args) => {
            if (_disposed) return;
            Seq<(Pane Pane, SKPoint Local)> panes = window.Match(
                Some: key => _panes.Find(key).ToSeq().Map(static pane => (Pane: pane, Local: SKPoint.Empty)),
                None: () => toSeq(_panes.Values.Where(static pane => pane.Window.IsNone).OrderBy(static pane => pane.Seat.StackOrder))
                    .Map(pane => (Pane: pane, Local: pane.Seat.Frame.Location + Shift))).Strict();
            Optional(surface.ParentWindow).Iter(parent => ignore(PaneHost.Observed(
                backing.Drawn(args.Graphics, canvas => Painted(canvas, panes), args.ClipRectangle, surface.Size, parent.LogicalPixelSize),
                nameof(RasterSurface.Drawn),
                Some(ReportFailure))));
            if (_frames && window.IsNone && !EtoAppearance.Wpf(surface) && !_nonWpfTickQueued) {
                _nonWpfTickQueued = true;
                _ = PaneHost.PostUi(() => {
                    _nonWpfTickQueued = false;
                    if (_disposed || !_frames || !ShownForFrames) return;
                    _ = Ticked();
                    if (_frames && ShownForFrames) Kicked();
                });
            }
        };
        surface.SizeChanged += (_, _) => ignore(Staged());
        surface.GotFocus += (_, _) => {
            if (window.IsNone && EtoAppearance.Wpf(surface)) Entered(surface);
            _ = Staged();
        };
        surface.LostFocus += (_, _) => {
            Option<EtoTextInput> input = window.Match(
                Some: key => _panes.Find(key).Bind(static pane => pane.Window).Map(static owned => owned.TextInput),
                None: () => Some(_dockedTextInput));
            input.Iter(static held => held.Cancelled());

            HashMap<Keys, (PaneTicket Ticket, KeyEquivalent Name)> down = _down.Filter((_, held) => _panes.Find(held.Ticket.Pane)
                .Exists(pane => pane.Seat.Ticket == held.Ticket && ReferenceEquals(Seated(pane).Surface, surface)));
            Option<PaneTicket> focused = KeyboardPane(window).Bind(_changes.Ledger.Panes.Find).Map(static seat => seat.Ticket);
            _down = _down.RemoveRange(down.Keys);
            Cancelled(surface);
            _ = PaneHost.PostUi(() => {
                down.Iter((_, held) => {
                    if (_changes.Ledger.Owns(held.Ticket)) ignore(Sent(new HostSignal.Received(held.Ticket.Pane, new InputEvent.Released(held.Name))));
                });
                focused.Filter(ticket => _changes.Ledger.Owns(ticket) && _changes.Ledger.KeyboardOwner == Some(ticket.Pane) && !surface.HasFocus)
                    .Bind(ticket => _panes.Find(ticket.Pane)).Filter(static pane => !PlacedFocus(pane))
                    .Iter(pane => ignore(Sent(new HostSignal.Received(pane.Seat.Ticket.Pane, new InputEvent.Unfocused()))));
            });
            _ = Staged();
        };
        void Pressed(MouseEventArgs args, int clicks) {
            _pointed = (window, args.Location);
            Option<Key> taken = Pointed(window, EditPhase.Begin, clicks, args);
            args.Handled = taken.IsSome;
            taken.Filter(pane => args.Buttons.HasFlag(MouseButtons.Primary) && _panes.ContainsKey(pane)).Iter(pane => {
                _pressed = pane;
                if (!surface.CaptureMouse()) Cancelled(surface);
            });
        }

        if (EtoAppearance.Wpf(surface)) ObservePointer(surface);
        surface.MouseDown += (_, args) => Pressed(args, _clicks);
        surface.MouseDoubleClick += (_, args) => Pressed(args, 2);
        surface.MouseMove += (_, args) => {
            _pointed = (window, args.Location);
            args.Handled = Pointed(window, EditPhase.Step, 0, args).IsSome;
        };
        surface.MouseUp += (_, args) => {
            args.Handled = Pointed(window, EditPhase.Commit, 0, args).IsSome;
            if (args.Buttons.HasFlag(MouseButtons.Primary)) Released(surface);
        };
        surface.MouseLeave += (_, args) => args.Handled = Hovered(None, Modifiers(args.Modifiers)).IsSome;
        surface.MouseWheel += (_, args) => args.Handled = TargetAt(window, args.Location, Touches.Scroll).Exists(aim => Sent(new HostSignal.Received(aim.Pane,
            new InputEvent.Scroll(EditPhase.Step, aim.At, new Vector2(-args.Delta.Width, -args.Delta.Height)
                * (EtoAppearance.Wpf(surface) ? Notched(surface.Height) : SystemFonts.Default().LineHeight)) { Modifiers = Modifiers(args.Modifiers), IsDirectionInvertedFromDevice = args.IsDirectionInverted })));
        magnified.Activated += (_, _) => _pointed.Filter(held => held.Window == window).Bind(held => TargetAt(window, held.At, Touches.Magnify))
            .Iter(aim => ignore(Sent(new HostSignal.Received(aim.Pane, new InputEvent.Magnify(EditPhase.Step, aim.At, magnified.Magnification) {
                Modifiers = Modifiers(Keyboard.Modifiers),
            }))));
        rotated.Activated += (_, _) => _pointed.Filter(held => held.Window == window).Bind(held => TargetAt(window, held.At, Touches.Magnify))
            .Iter(aim => ignore(Sent(new HostSignal.Received(aim.Pane, new InputEvent.Rotate(EditPhase.Step, aim.At, float.DegreesToRadians(rotated.Rotation)) {
                Modifiers = Modifiers(Keyboard.Modifiers),
            }))));
        surface.KeyDown += (_, args) => args.Handled = Keyed(window, args);
        surface.KeyUp += (_, args) => args.Handled = Released(args);
        surface.DragEnter += (_, args) => args.Effects = Dropped(window, EditPhase.Begin, args);
        surface.DragOver += (_, args) => args.Effects = Dropped(window, EditPhase.Step, args);
        surface.DragLeave += (_, args) => args.Effects = Dropped(window, EditPhase.Cancel, args);
        surface.DragDrop += (_, args) => args.Effects = Dropped(window, EditPhase.Commit, args);
        return surface;
    }

    [SupportedOSPlatform("windows")]
    private void ObservePointer(Drawable surface) {
        if (surface.ControlObject is not System.Windows.UIElement native) return;
        native.LostMouseCapture += (_, _) => Cancelled(surface);
        native.PreviewMouseDown += (_, args) => _clicks = args.ClickCount;
    }

    [SupportedOSPlatform("windows")]
    private static float Notched(float page)
        => System.Windows.SystemParameters.WheelScrollLines switch {
            < 0 => page,
            var lines => lines * SystemFonts.Default().LineHeight,
        };

    [SupportedOSPlatform("windows")]
    private void Entered(Drawable surface) {
        if (!System.Windows.Input.Keyboard.IsKeyDown(System.Windows.Input.Key.Tab) || surface.ControlObject is not System.Windows.UIElement native) return;
        KeyModifiers shift = Modifiers(Keyboard.Modifiers) & KeyModifiers.Shift;
        _ = PaneHost.PostUi(() => {
            if (_disposed || _changes.Ledger.KeyboardOwner.IsSome || !native.IsKeyboardFocused) return;
            bool taken = toSeq(_panes.Values).Find(static pane => pane.Window.IsNone && pane.Seat.Visible)
                .Exists(pane => Sent(new HostSignal.Received(pane.Seat.Ticket.Pane, new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shift })));
            if (!taken)
                _ = native.MoveFocus(new System.Windows.Input.TraversalRequest(shift is KeyModifiers.None
                    ? System.Windows.Input.FocusNavigationDirection.Next : System.Windows.Input.FocusNavigationDirection.Previous));
        });
    }

    // --- [CLEANUP]

    private static IO<Unit> Released(Pane pane)
        => PaneChanges.Releasing([
            pane.Controls.Released,
            IO.lift(() => pane.Held.Iter(static hold => hold.Dispose())),
            IO.lift(() => pane.Provider.Iter(static provider => provider.Released())),
            IO.lift(() => pane.Window.Iter(static window => window.Dispose())),
        ]);

    public void Dispose()
        => ignore(PaneHost.OnUi(() => {
            if (_disposed) return unit;
            _disposed = true;
            Keyboard.ModifiersChanged -= ModifiersChanged;
            _frames = false;
            _answer = static _ => IO.pure(value: false);
            Seq<Pane> retiring = toSeq(_panes.Values).Strict();
            _panes = [];
            _changes.Clear();
            _down = [];
            (_hovered, _pressed, _drop, _lastStage) = (None, None, None, None);

            return PaneHost.Observed(PaneChanges.Releasing(Seq(
                IO.lift(_prefetching.Cancel),
                IO.lift(_prefetching.Dispose),
                IO.lift(SyncRendering),
                IO.lift(RetirePendingDrag),
                IO.lift(_dockedTextInput.Dispose),
                IO.lift(() => Released(Docked)))
                + retiring.Map(Released)
                + Seq(
                    IO.lift(_scope.Dispose),
                    IO.lift(_backing.Dispose),
                    IO.lift(_painter.Dispose),
                    IO.lift(Fonts.Dispose),
                    IO.lift(() => ignore(Docked.Content = null)),
                    IO.lift(_layout.Dispose),
                    IO.lift(Docked.Dispose))).RunSafe(), nameof(Dispose), Some(ReportFailure));
        }));
}
