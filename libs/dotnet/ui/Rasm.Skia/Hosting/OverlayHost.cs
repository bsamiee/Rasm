using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One pane in a view of its window system")]
public interface IPaneView {
    [Description("The pane as last shown")]
    public PresentedPane Pane { get; }

    [Description("Draws ahead of a frame, on the device this pane is drawn with")]
    public Option<PaneRenderer> Renderer { get; }

    [Description("Takes over what the pane shows and where it stands")]
    public void Show(PresentedPane pane);

    [Description("Places the controls, and tells assistive technology what changed")]
    public IO<Unit> Fill(Seq<AccessibilityNotice> notices);

    public void Invalidate();

    [Description("Hears that the picture below a pane that samples it is another one")]
    public void Underlaid();

    public IO<Unit> Closed { get; }
}

[Description("A host that also floats panes over views of the application, with what every window system does alike. It compares what it is given with what it shows, and forgets a pane that failed, so the next try opens it anew. A system opens its own views, measures them, and gives them the keyboard")]
public abstract class OverlayHost(HostThread thread) : IPaneHost {
    private readonly CancellationTokenSource _prefetching = new();
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HashMap<Key, Underlay> _underlays;
    private Option<Stage> _staged;
    private Seq<Action> _deferred;
    private int _changing;

    public Option<Action<Error>> Faulted { get; init; }

    public FontCollection Fonts { get; } = new();

    public Presentation Shown { get; private set; } = Presentation.Empty;

    protected HashMap<Key, IPaneView> Panes { get; private set; }

    [Description("The key codes held down, with the pane that took each")]
    protected HashMap<int, (Option<Key> Pane, KeyEquivalent Name)> HeldKeys { get; private set; }

    protected bool Disposed { get; private set; }

    protected Unit Observed(Fin<Unit> result, [CallerMemberName] string operation = "") => HostFaults.Observed(result, operation, Faulted);

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => thread.Run(() => ignore(_answer = answer)));

    public IO<T> Invoke<T>(IO<T> work) => IO.liftVAsync(environment => thread.RunAsync(() => work.RunAsync(environment)));

    protected bool Sent(HostSignal signal) => !Disposed && HostFaults.Observed(_answer(signal).RunSafe(), nameof(Sent), Faulted).IfFail(alternative: false);

    // --- [CHANGES]

    private IO<Unit> Acting(Func<Fin<Unit>> work) => IO.lift(() => thread.Run(Fin<Unit> () => Disposed ? unit : work()));

    [Description("Makes changes to several views one change, and then runs what was deferred meanwhile")]
    protected virtual T Changing<T>(Func<T> change) {
        _changing++;
        try {
            return change();
        } finally {
            if (--_changing is 0) {
                Seq<Action> deferred = _deferred;
                _deferred = [];
                deferred.Iter(work => ignore(Deferred(work)));
            }
        }
    }

    [Description("Runs work now, or once after the change under way")]
    protected Unit Deferred(Action work) {
        if (Disposed) return unit;
        if (_changing is 0) work();
        else _deferred = _deferred.Exists(work.Equals) ? _deferred : _deferred.Add(work);
        return unit;
    }

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(() => thread.Run(Measured));

    public abstract IO<HostAppearance> Appearance { get; }

    protected abstract float Scale { get; }

    protected abstract Stage Measured();

    [Description("Hears that something the stage is measured from has changed, and calls Staged now or soon")]
    protected abstract Unit Restaged();

    protected Unit Staged() {
        Stage next = Measured();
        if (_staged == Some(next)) return unit;
        _staged = Some(next);
        return ignore(Sent(next));
    }

    [Description("Reads how the system looks, and tells of it")]
    protected Unit Restyled() => Observed(Appearance.Bind(read => IO.lift(() => ignore(Sent(read)))).RunSafe());

    // --- [COVERED_VIEWS]

    public IO<Unit> Cover(Seq<CoveredView> views)
        => Acting(() => Changing(() => Covered(views)).Map(_ => {
            HashMap<Key, Underlay> uncovered = _underlays.Filter((key, _) => !views.Exists(view => view.Key == key));
            _underlays = _underlays.RemoveRange(uncovered.Keys);
            return uncovered.Iter(static (_, held) => held.Dispose());
        }));

    protected abstract Fin<Unit> Covered(Seq<CoveredView> views);

    [Description("Where the top left corner of a covered view stands on the stage")]
    protected abstract Option<SKPoint> Origin(Key region);

    [Description("Takes the picture over, and disposes it once another stands in its place")]
    public IO<Unit> Beneath(Key view, Underlay underlay)
        => IO.lift(() => thread.Run(() => {
            if (Disposed) return fun(underlay.Dispose)();
            Option<Underlay> prior = _underlays.Find(view);
            _underlays = _underlays.AddOrUpdate(view, underlay);
            prior.Iter(static held => held.Dispose());
            _ = Changing(() => Panes.Filter(held => held.Pane.Region == Some(view) && held.Pane.Samples).Iter(static (_, held) => held.Underlaid()));
            return prior.Bind(static held => held.Tones) == underlay.Tones ? unit : Restaged();
        }));

    protected bool Pictured(PresentedPane pane) => pane.Region.Bind(_underlays.Find).Exists(static held => held.Pictured);

    protected Option<ToneField> Tones(Key region) => _underlays.Find(region).Bind(held => Origin(region).Bind(held.TonesFrom));

    [Description("The picture that glass and blur of a pane sample")]
    protected Option<(SKImage Picture, SKRect Frame)> Behind(PresentedPane pane, PaintDevice device)
        => from key in pane.Region
           from held in _underlays.Find(key)
           from origin in Origin(key)
           from picture in held.Behind(pane, origin, device)
           select picture;

    // --- [PRESENTING]

    public IO<Unit> Present(Presentation next) => Acting(() => Changing(() => Presented(next).RunSafe()));

    private IO<Unit> Presented(Presentation next)
        => IO.lift(() => {
            Presentation prior = Shown;
            Shown = next;
            Seq<IPaneView> gone = toSeq(Panes.Values).Filter(held => !next.Find(held.Pane.Key).Exists(pane => pane.Plane == held.Pane.Plane)).Strict();
            Panes = Panes.RemoveRange(gone.Map(static held => held.Pane.Key));
            HashSet<Key> kept = toHashSet(Panes.Keys);
            bool asked = Typing(prior) != Typing(next) || next.KeyboardOwner.Exists(key => next.Find(key).IsSome && !kept.Contains(key));
            return (next.Panes.Map(pane => Forgetting(pane.Key, Updated(pane)))
                + Seq(IO.lift(Stacked))
                + next.Panes.Map(pane => Forgetting(pane.Key, IO.lift(() => Panes.Find(pane.Key)).Bind(found => found
                    .Map(held => held.Fill(next.Notices(kept.Contains(pane.Key) ? prior : Presentation.Empty, pane.Key))).IfNone(unitIO))))
                + Seq(IO.lift(() => Focused(asked)))
                + gone.Map(static held => held.Closed)
                + Seq(when(prior.Cursor != next.Cursor, IO.lift(Pointed)).As(), IO.lift(Paced))).RunEvery();
        }).Flatten();

    private static (Option<Key> Owner, bool Visible, Option<Key> Field) Typing(Presentation shown)
        => (shown.KeyboardOwner, shown.KeyboardOwner.Bind(shown.Find).Exists(static pane => pane.Visible), shown.Entering.Map(static session => session.Field));

    private IO<Unit> Updated(PresentedPane pane)
        => from _ in IO.lift(() => Fault.Unless(pane.Plane != PanePlane.Framed, SkiaReason.Refused, pane.Key))
           let prior = Panes.Find(pane.Key)
           let drawn = prior.Map(static held => held.Pane.Painting)
           from view in prior.Match(Some: static held => IO.pure(held), None: () => Opened(pane))
           from shown in IO.lift(() => {
               Panes = Panes.AddOrUpdate(pane.Key, view);
               view.Show(pane);
               if (!drawn.Exists(painting => ReferenceEquals(painting, pane.Painting))) Prefetch(view);
           })
           select unit;

    private IO<Unit> Forgetting(Key pane, IO<Unit> step)
        => step.Catch(error => IO.lift(() => {
            Option<IPaneView> failed = Panes.Find(pane);
            Panes = Panes.Remove(pane);
            return failed.Map(static held => held.Closed).IfNone(unitIO);
        }).Flatten().Bind(_ => IO.fail<Unit>(error))).As();

    private void Prefetch(IPaneView view) {
        PresentedPane pane = view.Pane;
        view.Renderer.Iter(renderer => renderer.Prefetch(pane.Painting, Scale, () => thread.Post(() => {
            if (!Disposed && Panes.Find(pane.Key).Exists(held => ReferenceEquals(held, view))) view.Invalidate();
        }), error => ignore(HostFaults.Recorded(nameof(Prefetch), error, Faulted)), _prefetching.Token));
    }

    protected abstract IO<IPaneView> Opened(PresentedPane pane);

    [Description("Puts the views in the order Shown has them")]
    protected virtual void Stacked() { }

    [Description("Gives the keyboard to its owner in Shown, or back to the application. Asked tells that the panes want it anew, where it otherwise stays with whoever took it since")]
    protected abstract void Focused(bool asked);

    protected abstract void Pointed();

    [Description("Starts or ends the frames of a display, as Shown and what is drawn need")]
    protected abstract void Paced();

    // --- [REQUESTS]

    public IO<Unit> Request(HostRequest request) => Acting(() => Requested(request));

    protected abstract Fin<Unit> Requested(HostRequest request);

    // --- [KEYS]

    [Description("The pane that took a key as it went down")]
    protected Option<Key> Holder(int code) => HeldKeys.Find(code).Bind(static held => held.Pane).Filter(Known);

    private bool Known(Key pane) => Panes.ContainsKey(pane) || Shown.KeyboardOwner == Some(pane);

    [Description("Sends a press. Without a code the system tells of no release, so none is waited for")]
    protected bool Struck(Option<int> code, Option<Key> pane, (KeyEquivalent Key, KeyModifiers Modifiers) stroke, bool repeated) {
        bool taken = Sent(new InputEvent.Pressed(stroke.Key) { Modifiers = stroke.Modifiers, Repeated = repeated, Pane = pane });
        code.Filter(_ => taken).Iter(held => HeldKeys = HeldKeys.AddOrUpdate(held, (pane, stroke.Key)));
        return taken;
    }

    [Description("Lets go of one key, or without a code of all, and answers whether a pane had taken any")]
    protected bool Released(KeyModifiers modifiers, Option<int> code = default) {
        HashMap<int, (Option<Key> Pane, KeyEquivalent Name)> released = HeldKeys.Filter((key, _) => code.ForAll(held => held == key));
        HeldKeys = HeldKeys.RemoveRange(released.Keys);
        _ = released.Iter((_, held) => ignore(Sent(new InputEvent.Released(held.Name) { Modifiers = modifiers, Pane = held.Pane.Filter(Known) })));
        return !released.IsEmpty;
    }

    // --- [CLEANUP]

    [Description("Lets go of what the system holds beside its panes")]
    protected abstract Seq<IO<Unit>> Ended { get; }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing)
        => ignore(thread.Run(() => {
            if (Disposed || !disposing) return unit;
            Disposed = true;
            (Seq<IPaneView> panes, Seq<Underlay> underlays) = (toSeq(Panes.Values).Strict(), toSeq(_underlays.Values).Strict());
            _answer = static _ => IO.pure(value: false);
            (Shown, Panes, HeldKeys, _underlays) = (Presentation.Empty, [], [], []);
            return Observed((Seq(IO.lift(_prefetching.Cancel), IO.lift(_prefetching.Dispose), IO.lift(() => Focused(asked: false)))
                + panes.Map(static held => held.Closed)
                + underlays.Map(static held => IO.lift(held.Dispose))
                + Ended
                + Seq(IO.lift(Fonts.Dispose))).RunEvery().RunSafe());
        }));
}
