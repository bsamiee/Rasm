using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPaneView {
    public PresentedPane Pane { get; }
    public Option<PaneRenderer> Renderer { get; }
    public IO<Unit> Closed { get; }

    public void Show(PresentedPane pane);
    public IO<Unit> Fill(Seq<AccessibilityNotice> notices);
    public void Invalidate();
    public void Underlaid();
}

public abstract class OverlayHost(HostThread thread) : IPaneHost {
    private readonly CancellationTokenSource _prefetching = new();
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HashMap<Key, Underlay> _underlays;
    private Option<Stage> _staged;
    private Seq<Action> _deferred;
    private int _changing;

    public Option<Action<Error>> Faulted { get; init; }
    public FontCatalog Fonts { get; } = new();
    public Presentation Shown { get; private set; } = Presentation.Empty;

    protected HashMap<Key, IPaneView> Panes { get; private set; }
    protected HashMap<int, (Option<Key> Pane, KeyEquivalent Name)> HeldKeys { get; private set; }
    protected bool Disposed { get; private set; }

    public IO<Stage> Stage => IO.lift(() => thread.Run(Measured));
    public abstract IO<HostAppearance> Appearance { get; }

    protected abstract float Scale { get; }
    protected abstract Seq<IO<Unit>> Ended { get; }

    protected Unit Observed(Fin<Unit> result, [CallerMemberName] string operation = "") => HostFaults.Observed(result, operation, Faulted);

    private IO<Unit> Acting(Func<Fin<Unit>> work) => IO.lift(() => thread.Run(Fin<Unit> () => Disposed ? unit : work()));

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => thread.Run(() => ignore(_answer = answer)));
    public IO<T> Invoke<T>(IO<T> work) => IO.liftVAsync(environment => thread.RunAsync(() => work.RunAsync(environment)));

    protected bool Sent(HostSignal signal) => !Disposed && HostFaults.Observed(_answer(signal).RunSafe(), nameof(Sent), Faulted).IfFail(alternative: false);

    // --- [CHANGES]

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

    protected Unit Deferred(Action work) {
        if (Disposed) return unit;
        if (_changing is 0) work();
        else _deferred = _deferred.Exists(work.Equals) ? _deferred : _deferred.Add(work);
        return unit;
    }

    // --- [STAGE]

    protected abstract Stage Measured();
    protected abstract Unit Restaged();

    protected Unit Staged() {
        Stage next = Measured();
        if (_staged == Some(next)) return unit;
        _staged = Some(next);
        return ignore(Sent(next));
    }

    protected Unit Restyled() => Observed(Appearance.Bind(read => IO.lift(() => ignore(Sent(read)))).RunSafe());

    // --- [COVERED_VIEWS]

    public IO<Unit> Cover(Seq<CoveredView> views)
        => Acting(() => Changing(() => Covered(views)).Map(_ => {
            HashSet<Key> covered = toHashSet(views.Map(static view => view.Key));
            HashMap<Key, Underlay> uncovered = _underlays.Filter((key, _) => !covered.Contains(key));
            _underlays = _underlays.RemoveRange(uncovered.Keys);
            Disposables.DisposeAll(toSeq(uncovered.Values).Map<Action>(static held => held.Dispose));
            return unit;
        }));

    public IO<Unit> Beneath(Key view, Underlay underlay)
        => IO.lift(() => thread.Run(() => {
            if (Disposed) return fun(underlay.Dispose)();
            Option<Underlay> prior = _underlays.Find(view);
            if (prior == Some(underlay)) return unit;
            _underlays = _underlays.AddOrUpdate(view, underlay);
            try {
                prior.Iter(static held => held.Dispose());
                _ = Changing(() => Panes.Filter(held => held.Pane.Region == Some(view) && held.Pane.Samples).Iter(static (_, held) => held.Underlaid()));
                return prior.Bind(static held => held.Tones) == underlay.Tones ? unit : Restaged();
            } catch {
                if (_underlays.Find(view) == Some(underlay)) _underlays = _underlays.Remove(view);
                throw;
            }
        }));

    protected abstract Fin<Unit> Covered(Seq<CoveredView> views);
    protected abstract Option<SKPoint> Origin(Key region);

    protected bool Pictured(PresentedPane pane) => pane.Region.Bind(_underlays.Find).Exists(static held => held.Pictured);
    protected Option<ToneField> Tones(Key region) => _underlays.Find(region).Bind(held => Origin(region).Bind(held.TonesFrom));

    protected Option<(ImageSource Source, SKRect Frame)> Behind(PresentedPane pane)
        => from key in pane.Region
           from held in _underlays.Find(key)
           from origin in Origin(key)
           from picture in held.Behind(pane, origin)
           select picture;

    // --- [PRESENTING]

    public IO<Unit> Present(Presentation next)
        => Acting(() => Changing(() => IO.lift(() => {
            Presentation prior = Shown;
            Shown = next;
            Seq<IPaneView> gone = toSeq(Panes.Values).Filter(held => !next.Find(held.Pane.Key).Exists(pane => pane.Plane == held.Pane.Plane)).Strict();
            Panes = Panes.RemoveRange(gone.Map(static held => held.Pane.Key));
            HashMap<Key, IPaneView> kept = Panes;
            bool asked = Typing(prior) != Typing(next) || next.KeyboardOwner.Exists(key => next.Find(key).IsSome && !kept.ContainsKey(key));
            return (next.Panes.Map(pane => Forgetting(pane.Key, Updated(pane)))
                + Seq(IO.lift(Stacked))
                + next.Panes.Map(pane => Forgetting(pane.Key, IO.lift(() => Panes.Find(pane.Key)).Bind(found => found
                    .Map(held => held.Fill(next.Notices(kept.ContainsKey(pane.Key) ? prior : Presentation.Empty, pane.Key))).IfNone(unitIO))))
                + Seq(IO.lift(() => Focused(asked)))
                + gone.Map(static held => held.Closed)
                + Seq(when(prior.Cursor != next.Cursor, IO.lift(Pointed)).As(), IO.lift(Paced))).RunEvery();
        }).Flatten().RunSafe()));

    protected abstract IO<IPaneView> Opened(PresentedPane pane);
    protected virtual void Stacked() { }
    protected abstract void Focused(bool asked);
    protected abstract void Pointed();
    protected abstract void Paced();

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
        => step.Ensuring(outcome => {
            if (outcome.IsSucc) return unitIO;
            Option<IPaneView> failed = Panes.Find(pane);
            Panes = Panes.Remove(pane);
            return failed.Map(static held => held.Closed).IfNone(unitIO);
        });

    private void Prefetch(IPaneView view) {
        PresentedPane pane = view.Pane;
        view.Renderer.Iter(renderer => renderer.Prefetch(pane.Painting, Scale, () => thread.Post(() => {
            if (!Disposed && Panes.Find(pane.Key).Exists(held => ReferenceEquals(held, view))) view.Invalidate();
        }), error => ignore(HostFaults.Recorded(nameof(Prefetch), error, Faulted)), _prefetching.Token));
    }

    private static (Option<Key> Owner, bool Visible, Option<Key> Field) Typing(Presentation shown)
        => (shown.KeyboardOwner, shown.KeyboardOwner.Bind(shown.Find).Exists(static pane => pane.Visible), shown.Entering.Map(static session => session.Field));

    // --- [REQUESTS]

    public IO<Unit> Request(HostRequest request) => Acting(() => Requested(request));

    protected abstract Fin<Unit> Requested(HostRequest request);

    // --- [KEYS]

    protected Option<Key> Holder(int code) => HeldKeys.Find(code).Bind(static held => held.Pane).Filter(Known);

    protected bool Struck(Option<int> code, Option<Key> pane, (KeyEquivalent Key, KeyModifiers Modifiers) stroke, bool repeated) {
        bool taken = Sent(new InputEvent.Pressed(stroke.Key) { Modifiers = stroke.Modifiers, Repeated = repeated, Pane = pane });
        code.Filter(_ => taken).Iter(held => HeldKeys = HeldKeys.AddOrUpdate(held, (pane, stroke.Key)));
        return taken;
    }

    protected bool Released(KeyModifiers modifiers, Option<int> code = default) {
        HashMap<int, (Option<Key> Pane, KeyEquivalent Name)> released = HeldKeys.Filter((key, _) => code.ForAll(held => held == key));
        HeldKeys = HeldKeys.RemoveRange(released.Keys);
        _ = released.Iter((_, held) => ignore(Sent(new InputEvent.Released(held.Name) { Modifiers = modifiers, Pane = held.Pane.Filter(Known) })));
        return !released.IsEmpty;
    }

    private bool Known(Key pane) => Panes.ContainsKey(pane) || Shown.KeyboardOwner == Some(pane);

    // --- [CLEANUP]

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
