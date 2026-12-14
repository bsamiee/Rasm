using Rasm.UI.Input;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Hosting;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SceneHost : IDisposable {

    // --- [STATE]

    private sealed class Raster(SKSurface surface, SKImageInfo info, PaintCache cache, float scale, SKPoint origin) : IDisposable {
        private readonly SKRegion _damage = new(info.Rect);
        private readonly SKMatrix _device = SKMatrix.CreateScaleTranslation(scale, scale, -origin.X * scale, -origin.Y * scale);

        internal PaintCache Cache => cache;

        internal bool Fits(SKImageInfo wanted, float at, SKPoint from) => info == wanted && scale.Equals(at) && origin == from;

        internal void Damaged(Seq<SKRect> rects)
            => rects.Iter(rect => _damage.Op(SKRectI.Intersect(SKRectI.Ceiling(_device.MapRect(rect), outwards: true), info.Rect), SKRegionOperation.Union));

        internal Fin<SKSurface> Drawn(Mount mount, Option<Seq<Key>> popup, NodaTime.Duration now)
            => _damage.IsEmpty ? surface : Painter.Paint(surface.Canvas, SKMatrix.CreateScale(scale, scale), cache, mount, _damage, now, popup).Map(_ => {
                surface.Flush(submit: true);
                _damage.SetEmpty();
                return surface;
            });

        public void Dispose() {
            _damage.Dispose();
            cache.Dispose();
            surface.Dispose();
        }
    }

    private sealed record Session {
        internal Option<View> View { get; init; }
        internal Option<(Host Host, StyleSheet Sheet)> Hosting { get; init; }
        internal Option<Mount> Current { get; init; }
        internal Option<Func<bool, IO<Unit>>> Running { get; init; }
        internal Option<SynchronizationContext> Context { get; init; }

        internal (Session Next, Option<Fin<Mount>> Moved) Stepped(Option<Fin<Mount>> moved) => (this with { Current = moved.Bind(static held => held.ToOption()) || Current }, moved);
    }

    private readonly SceneBackend _backend;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly ITimer _timer;
    private readonly Shaping _shaping;
    private readonly Lock _gate = new();
    private Session _session = new();
    private HashMap<Option<Seq<Key>>, Raster> _rasters;

    public SceneHost(SceneBackend backend, TimeProvider clock, Seq<SKTypeface> embedded = default) {
        (_backend, _clock, _epoch) = (backend, clock, clock.GetTimestamp());
        _shaping = new Shaping(embedded);
        _timer = clock.CreateTimer(_ => TimerElapsed(), state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    public Option<Mount> Current => Volatile.Read(ref _session).Current;

    // --- [DERIVED]

    public IO<NodaTime.Duration> Now => IO.lift(() => _clock.GetElapsedTime(_epoch).ToDuration());

    public Option<SKSize> Preferred(SKSize offered) => Current.Map(held => held.Scene.Preferred(offered));

    private Seq<Seq<Key>> Animated => toSeq(_rasters.Values).Bind(static held => held.Cache.Animated).Distinct();

    // --- [SESSIONS]

    public IO<Unit> Show(View next)
        => Changed(held => held.View.Exists(prior => ReferenceEquals(prior, next)) ? None : Some(held with { View = Some(next) }), (current, now) => current.Show(next, now));

    public IO<Unit> Rehost(Host host, StyleSheet sheet)
        => Changed(held => held.Hosting == Some((Host: host, Sheet: sheet)) ? None : Some(held with { Hosting = Some((Host: host, Sheet: sheet)) }), (current, now) => current.Rehost(host, sheet, now));

    public IO<bool> Receive(InputEvent input, NodaTime.Duration at)
        => Applied(held => held.Stepped(held.Current.Map(current => (Fin<Mount>)current.Receive(input, at))));

    public IO<Unit> Released
        => from held in IO.lift(() => Stored(static held => (new Session(), held)))
           from cleared in IO.lift(() => Cleared(held))
           from stopped in held.Running.Traverse(static run => run(false)).As()
           select unit;

    private IO<Unit> Changed(Func<Session, Option<Session>> changed, Func<Mount, NodaTime.Duration, Fin<Mount>> step)
        => from now in Now
           from applied in Applied(held => changed(held).Match(
               Some: next => next.Stepped(next.Current.Map(current => step(current, now)) || (from placed in next.Hosting from view in next.View select Mount.Create(placed.Host, placed.Sheet, view, _shaping))),
               None: () => (held, Option<Fin<Mount>>.None)))
           select unit;

    // --- [OUTPUTS]

    private IO<bool> Applied(Func<Session, (Session Next, Option<Fin<Mount>> Moved)> step)
        => IO.lift(() => Stored(held => {
            (Session next, Option<Fin<Mount>> moved) = step(held);
            return (moved.Exists(static changed => changed.IsFail) ? held : next, (next.Running, Moved: moved));
        }))
            .Bind(stepped => stepped.Moved.Match(Some: moved => IO.lift(moved).Bind(mount => Emitted(stepped.Running, mount)), None: static () => IO.pure(value: false)));

    private IO<bool> Emitted(Option<Func<bool, IO<Unit>>> running, Mount mount)
        => from damaged in IO.lift(() => Damaged(mount))
           from invalidated in unless(mount.Output.Damage.IsEmpty, _backend.Invalidated(mount.Output.Damage.Map(static rect => SKRectI.Ceiling(rect, outwards: true)).Distinct())).As()
           from linked in Linked(running, mount)
           from context in IO.syncContext
           from now in Now
           from stored in IO.lift(() => Stored(held => (held with { Context = context }, unit)))
           from armed in IO.lift(() => _timer.Change(mount.Timers.Due.Map(at => NodaTime.Duration.Max(at - now, NodaTime.Duration.Zero).ToTimeSpan()).IfNone(Timeout.InfiniteTimeSpan), period: Timeout.InfiniteTimeSpan))
           from applied in _backend.Applied(mount)
           from answered in mount.Output.Effects.IfNone([]).Iter(static effect => effect).As()
           from lifted in (from held in mount.Output.Lifted from export in _backend.Lifted select held.Transfer.Bind(transfer => export(transfer, held.At))).IfNone(IO.pure(unit))
           select mount.Output.Effects.IsSome;

    private Unit Damaged(Mount mount) {
        _rasters.Filter((popup, _) => popup.Exists(path => !mount.Scene.Popups.Contains(path))).Iter(static (_, held) => held.Dispose());
        _rasters = _rasters.Filter((popup, _) => popup.ForAll(mount.Scene.Popups.Contains));
        return toSeq(_rasters.Values).Iter(held => held.Damaged(mount.Output.Damage));
    }

    private IO<Unit> Linked(Option<Func<bool, IO<Unit>>> held, Mount mount)
        => from animated in IO.lift(() => Animated)
           let animating = mount.Animating(animated)
           from running in held.Match(
               Some: static run => IO.pure(Some(run)),
               None: () => animating || mount.Timers.Due.IsSome
                   ? _backend.DisplayLinked(now => from animated in IO.lift(() => Animated)
                                                   from applied in Applied(held => held.Stepped(held.Current.Map(current => (Fin<Mount>)current.Tick(now, animated))))
                                                   select unit).Map(started => Stored(current => {
                                                       Option<Func<bool, IO<Unit>>> kept = current.Running || Some(started);
                                                       return (current with { Running = kept }, kept);
                                                   }))
                   : IO.pure(Option<Func<bool, IO<Unit>>>.None))
           from ran in running.Traverse(run => run(animating)).As()
           select unit;

    // --- [TIMER]

    private void TimerElapsed() {
        Session held = Volatile.Read(ref _session);
        using EnvIO environment = EnvIO.New(token: CancellationToken.None, syncContext: held.Context.ValueUnsafe());
        IO.lift(() => Volatile.Read(ref _session).Running).Bind(static running => running.Traverse(static run => run(true)).As()).Post().Run(environment);
    }

    // --- [DRAWING]

    public IO<Option<SKSurface>> Paint(float scale, Option<Seq<Key>> popup = default)
        => from held in IO.lift(() => Volatile.Read(ref _session))
           from now in Now
           from drawn in IO.lift((from current in held.Current
                                  from frame in popup.Match(
                                      Some: path => current.Hosted.Find(hosted => hosted.Path == path && hosted.MapPartially(@default: false, popup: true)).Map(static hosted => hosted.Frame),
                                      None: Some(SKRect.Create(current.Host.Size)))
                                  let info = Capture.Info(frame.Size, scale, current.Scene.Extended, _backend.Format)
                                  where info.Width > 0 && info.Height > 0
                                  select (Mount: current, Origin: frame.Location, Info: info))
               .Traverse(target => Rastered(popup, target.Info, scale, target.Origin).Bind(raster => raster.Drawn(target.Mount, popup, now))).As())
           from linked in held.Current.Traverse(current => Linked(held.Running, current)).As()
           select drawn;

    private Fin<Raster> Rastered(Option<Seq<Key>> popup, SKImageInfo info, float scale, SKPoint origin) {
        Option<Raster> prior = _rasters.Find(popup);
        return prior.Filter(held => held.Fits(info, scale, origin)).Match(Some: static held => held, None: () => {
            prior.Iter(static held => held.Dispose());
            Fin<Raster> made = _backend.Allocated(info).Map(surface => new Raster(surface, info, new PaintCache(info, surface.SurfaceProperties, _shaping, Optional(surface.Context)), scale, origin));
            _rasters = made.Map(held => _rasters.AddOrUpdate(popup, held)).IfFail(_rasters.Remove(popup));
            return made;
        });
    }

    // --- [RELEASE]

    private T Stored<T>(Func<Session, (Session Next, T Result)> change) {
        lock (_gate) {
            (Session next, T result) = change(_session);
            Volatile.Write(ref _session, next);
            return result;
        }
    }

    private Unit Cleared(Session held) {
        held.Current.Iter(mount => {
            _timer.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
            mount.Scene.Outlines.Dispose();
        });
        toSeq(_rasters.Values).Iter(static raster => raster.Dispose());
        _rasters = [];
        return unit;
    }

    public void Dispose() {
        using (_shaping)
        using (_timer)
            Released.Run();
    }
}
