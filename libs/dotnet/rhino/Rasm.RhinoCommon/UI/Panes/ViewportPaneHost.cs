using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Eto;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ViewportPaneHost(PaneHost docked, Option<RhinoDoc> doc, Option<ViewportArea> area) : IPaneHost {

    // --- [STATE]

    private sealed record Routed {
        internal HashMap<Key, (PanePlane Plane, Option<Key> Region)> Opened { get; init; }
        internal HashMap<Key, PaneChange.Moved> Moves { get; init; }
        internal HashMap<Key, PaneChange.Touchable> Touches { get; init; }
        internal HashMap<Key, PaneChange.Painted> Paints { get; init; }
        internal HashMap<Key, PaneChange.Backed> Backs { get; init; }
        internal Option<Key> Entering { get; init; }
        internal Option<Key> Focused { get; init; }
        internal Seq<PaneChange> Docked { get; init; }
        internal Seq<PaneChange> Tagged { get; init; }

        internal bool Framed(Key pane) => Opened.Find(pane).Exists(static opened => opened.Plane == PanePlane.Framed);

        internal Seq<PaneChange> Replayed(Key pane)
            => Seq<Option<PaneChange>>(
                    Some<PaneChange>(new PaneChange.Opened(pane, PanePlane.Above, Opened.Find(pane).Bind(static opened => opened.Region))),
                    Moves.Find(pane).Map(static held => (PaneChange)held),
                    Backs.Find(pane).Map(static held => (PaneChange)held),
                    Touches.Find(pane).Map(static held => (PaneChange)held),
                    Paints.Find(pane).Map(static held => (PaneChange)held))
                .Somes();
    }

    private static readonly Seq<(HeldKey Held, KeyModifiers Modifiers)> s_modifiers =
        [(HeldKey.Control, KeyModifiers.Primary), (HeldKey.Option, KeyModifiers.Option), (HeldKey.Shift, KeyModifiers.Shift)];

    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Atom<Routed> _routed = Atom(new Routed());
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);

    // --- [STAGE]

    public IO<Stage> Stage => docked.Hosted.Stage.Bind(measured => area.Map(held => held.Staged(measured)).IfNone(() => IO.pure(measured)));

    public IO<HostAppearance> Appearance => docked.Hosted.Appearance.Bind(platform => RhinoAppearance.Over(platform, doc));

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
        => from kept in IO.lift(() => ignore(_answer = answer))
           from registered in docked.Hosted.Listen(Rewritten)
           from followed in IO.lift(() => RhinoAppearance.Changed.Within(_ => Appearance.Bind(appeared => Sent(new HostSignal.Appeared(appeared))).Map(static _ => unit)).Run(_scope))
           from typed in when(OperatingSystem.IsWindows() && area.IsSome, IO.lift(() => HeldKeys.Pressed.Within(Pressed).Run(_scope))).As()
           select unit;

    internal IO<bool> Sent(HostSignal signal) => _answer(signal);

    private IO<Unit> Pressed(Rhino.UI.KeyboardKey key)
        => from keys in HeldKeys.Read
           let routed = _routed.Value
           from sent in (routed.Focused || toSeq(routed.Opened.Keys).Head)
               .Filter(_ => docked is not PaneHost.Raster { Host.Docked.HasFocus: true })
               .Traverse(pane => Sent(new HostSignal.Received(pane, new InputEvent.Pressed((ConsoleKey)(int)key) {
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

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => from routed in _routed.SwapIO(held => changes.Fold(held with { Docked = [], Tagged = [] }, Route))
           from tagged in routed.Tagged.MapM(change => Rebased(routed, change).Bind(rebased => area.Traverse(held => held.Frames.Apply(rebased)).As()))
           from passed in docked.Hosted.Apply(routed.Docked)
           select unit;

    public IO<Unit> Run(bool frames) => docked.Hosted.Run(frames);

    internal bool Holds(RhinoView view, System.Drawing.PointF client) {
        Routed routed = _routed.Value;
        return area.Bind(held => held.Of(view).Bind(held.Region))
            .Map(seat => ViewportArea.At(seat.View, seat.Region, new Point2d(client.X, client.Y)))
            .Exists(at => routed.Touches.Exists((pane, touchable) => !routed.Framed(pane)
                && routed.Moves.Find(pane).Exists(moved => touchable.Shapes.Exists(shape => shape.Holds(at - moved.Frame.Location)))));
    }

    private IO<PaneChange> Rebased(Routed routed, PaneChange change)
        => change switch {
            PaneChange.Moved moved => Stage.Map(stage => routed.Opened.Find(moved.Pane).Bind(static opened => opened.Region).Bind(stage.Targets.Find)
                .Map(target => (PaneChange)(moved with { Frame = SKRect.Create(moved.Frame.Left - target.X, moved.Frame.Top - target.Y, moved.Frame.Width, moved.Frame.Height) }))
                .IfNone(moved)),
            PaneChange.Opened or PaneChange.Backed or PaneChange.Touchable or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing
                or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing or PaneChange.Closed => IO.pure(change),
        };

    private static Routed Route(Routed held, PaneChange change)
        => change switch {
            PaneChange.Opened { Pane: var pane, Plane: var plane, Region: var region } => Sorted(held with { Opened = held.Opened.AddOrUpdate(pane, (plane, region)) }, pane, change),
            PaneChange.Moved moved => Sorted(held with { Moves = held.Moves.AddOrUpdate(moved.Pane, moved) }, moved.Pane, change),
            PaneChange.Touchable touchable => Sorted(held with { Touches = held.Touches.AddOrUpdate(touchable.Pane, touchable) }, touchable.Pane, change),
            PaneChange.Painted painted => Sorted(held with { Paints = held.Paints.AddOrUpdate(painted.Pane, painted) }, painted.Pane, change),
            PaneChange.Backed backed => Sorted(held with { Backs = held.Backs.AddOrUpdate(backed.Pane, backed) }, backed.Pane, change),
            PaneChange.Placed { Pane: var pane } => Sorted(held, pane, change),
            PaneChange.Spoken { Pane: var pane } => Sorted(held, pane, change),
            PaneChange.Lifted { Pane: var pane } => Sorted(held, pane, change),
            PaneChange.Closed { Pane: var pane } => Sorted(held, pane, change) with {
                Opened = held.Opened.Remove(pane),
                Moves = held.Moves.Remove(pane),
                Touches = held.Touches.Remove(pane),
                Paints = held.Paints.Remove(pane),
                Backs = held.Backs.Remove(pane),
                Entering = held.Entering.Filter(entering => entering != pane),
                Focused = held.Focused.Filter(focused => focused != pane),
            },
            PaneChange.Entering { Session: var session } => (session.Map(static entered => entered.Pane).Filter(held.Framed), held.Entering.Filter(held.Framed)) switch {
                ( { IsSome: true } entered, _) => held with { Entering = entered, Docked = held.Docked + entered.ToSeq().Bind(held.Replayed) + Seq(change) },
                (_, { IsSome: true } left) => held with { Entering = None, Docked = held.Docked + Seq(change) + left.ToSeq().Map(static pane => (PaneChange)new PaneChange.Closed(pane)) },
                _ => held with { Docked = held.Docked.Add(change) },
            },
            PaneChange.Focused { Pane: var pane } => held with { Focused = pane, Docked = held.Docked.Add(change) },
            PaneChange.Pointing or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => held with { Docked = held.Docked.Add(change) },
        };

    private static Routed Sorted(Routed held, Key pane, PaneChange change)
        => (held.Framed(pane), held.Entering.Exists(entering => entering == pane)) switch {
            (true, true) => held with { Tagged = held.Tagged.Add(change), Docked = held.Docked.Add(change) },
            (true, false) => held with { Tagged = held.Tagged.Add(change) },
            (false, _) => held with { Docked = held.Docked.Add(change) },
        };

    // --- [RELEASE]

    public void Dispose() => _scope.Dispose();
}
