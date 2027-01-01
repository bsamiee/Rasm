using Rasm.RhinoCommon.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class WidgetPreparation(EnvIO workers) {
    private closed record Request {
        internal sealed record Sample((Type Type, object Identity) Key) : Request;
        internal sealed record Shape(object Identity, Conditions Conditions) : Request;
    }

    private sealed record Entry(Request Key, long Order) {
        internal Option<ForkIO<Unit>> Worker { get; init; }
        internal Option<Fin<object>> Result { get; init; }
        internal bool Drawn { get; init; }

        internal Option<object> Value => Result.Bind(static outcome => outcome.ToOption());
        internal Seq<GeometryBase> Geometry => Key is Request.Shape ? Shapes(Value) : [];
    }

    private sealed record Cache {
        internal HashMap<Request, Entry> Entries { get; init; }
        internal HashMap<object, Entry> Presented { get; init; }
        internal HashMap<Action<Seq<GeometryBase>>, Seq<GeometryBase>> Observers { get; init; }
        internal Seq<Entry> Retired { get; init; }
        internal object? Pending { get; init; }
        internal bool Closed { get; init; }

        internal bool Waiting(Request key, object pending) => ReferenceEquals(Pending, pending) && !Entries.ContainsKey(key);

        internal Option<Entry> Exact(Request.Shape key) => Entries.Find(key).Filter(static entry => entry.Value.IsSome);

        internal IO<Unit> Notify(HashMap<Action<Seq<GeometryBase>>, Seq<GeometryBase>> next)
            => toSeq(Observers.Keys.Union(next.Keys)).Filter(notify => Observers.Find(notify) != next.Find(notify))
                .Map(notify => IO.lift(() => notify(next.Find(notify).IfNone([])))).RunEvery();
    }

    private readonly Ref<Cache> _cache = Ref(new Cache());
    private IO<Unit> _retiring = unitIO;
    private long _order;

    internal IO<Unit> Sweep
        => atomicIO(() => {
            Cache cache = _cache.Value;
            (Seq<Entry> kept, Seq<Entry> released) = cache.Retired.Partition(entry => cache.Pending is not null
                || cache.Presented.Values.Any(shown => shown.Order == entry.Order));
            _ = _cache.Swap(current => current with { Retired = kept });
            return (Released: released, Kept: toSeq(cache.Entries.Values) + kept);
        }).Bind(rows => IO.lift(() => {
            _ = Retire(rows.Released);
            return Dispose(rows.Released.Bind(static entry => entry.Geometry), rows.Kept);
        })).OnMainThread;

    internal IO<(Widget Drawing, Func<bool, IO<Unit>> Adopt)> Prepare(Widget widget, Tolerances tolerances, IO<Unit> refreshed)
        => from pending in IO.lift(static () => new object())
           from cached in _cache.Exchange(cache => cache.Closed ? cache : cache with { Pending = pending })
           let expanded = Expanded(widget, cached.Entries, [], [])
           let shapes = toSeq(expanded.Drawing.Parts.Bind(static part => part.Primitives).OfType<Primitive.Built>()).Strict()
           let retained = toHashMap(toSeq(shapes.Choose(built => built.Retain.Map(slot => (Slot: slot, Key: Shape(built, tolerances))))
               .Distinct().GroupBy(static row => row.Slot)).Choose(slots => SuperLinq.SuperEnumerable.TrySingle(slots.Select(static row => Some(row)))
                   .Bind(only => (cached.Exact(only.Key) || cached.Presented.Find(only.Slot)).Map(entry => (only.Slot, entry)))))
           let jobs = expanded.Samples.Map(static row => (Key: (Request)new Request.Sample(row.Sample.Key), row.Sample.Work, Required: row.Sample.RequiredForPresentation))
               + shapes.Map(built => Preparation(built, tolerances))
           let drawn = toHashSet(expanded.Samples.Filter(static row => row.Drawn).Map<Request>(static row => new Request.Sample(row.Sample.Key)))
           let needed = toSeq(jobs.DistinctBy(static job => job.Key)).Strict()
           let wanted = toHashSet(needed.Map(static row => row.Key))
           from changes in atomicIO(() => {
               Cache cache = _cache.Value;
               (Seq<Entry> kept, Seq<Entry> cancelled) = toSeq(cache.Entries.Values).Filter(entry => !wanted.Contains(entry.Key))
                   .Partition(static entry => entry.Drawn || !entry.Geometry.IsEmpty);
               Cache next = _cache.Swap(current => ReferenceEquals(current.Pending, pending) ? current with {
                   Retired = current.Retired + kept,
                   Entries = current.Entries.Filter((key, _) => wanted.Contains(key)).Map(entry => drawn.Contains(entry.Key) ? entry with { Drawn = true } : entry),
               } : current);
               return (Cache: next, Cancelled: cancelled);
           })
           from retired in ReferenceEquals(changes.Cache.Pending, pending)
               ? IO.lift(() => Retire(changes.Cancelled))
               : IO.fail<Unit>(changes.Cache.Closed ? Errors.Closed : Errors.Cancelled)
           from forked in needed.Filter(row => changes.Cache.Waiting(row.Key, pending)).IterM(row =>
               Forked(new Entry(row.Key, Interlocked.Increment(ref _order)), row.Work, refreshed, pending))
           let resolved = fun((Primitive.Built built) => (cached.Exact(Shape(built, tolerances)) || built.Retain.Bind(retained.Find))
               .Map(static entry => entry.Geometry).IfNone([]))
           let notifications = toHashMap(toSeq(shapes.Choose(built => built.Presented.Map(notify => (Notify: notify, Shapes: resolved(built))))
               .GroupBy(static row => row.Notify)).Map(static rows => (rows.Key, toSeq(rows.SelectMany(static row => row.Shapes)
                   .Distinct<GeometryBase>(System.Collections.Generic.ReferenceEqualityComparer.Instance)).Strict())))
           select (expanded.Drawing with {
               AwaitingSamples = expanded.Drawing.AwaitingSamples || jobs.Exists(job => job.Required && !cached.Entries.Find(job.Key).Exists(static entry => entry.Result.IsSome)),
               Parts = expanded.Drawing.Parts.Map(part => part with {
                   Primitives = part.Primitives.Bind(primitive => primitive is Primitive.Built built ? resolved(built).Choose(built.Project) : Seq(primitive)).Strict(),
               }).Strict(),
           }, Adoption(pending, retained, notifications));

    private Func<bool, IO<Unit>> Adoption(object pending, HashMap<object, Entry> retained, HashMap<Action<Seq<GeometryBase>>, Seq<GeometryBase>> notifications)
        => visible => _cache.Exchange(cache => ReferenceEquals(cache.Pending, pending)
            ? cache with { Presented = visible ? retained : default, Pending = null, Observers = visible ? notifications : default } : cache)
            .Bind(cache => ReferenceEquals(cache.Pending, pending) ? cache.Notify(visible ? notifications : default) : unitIO)
            .Catch(static error => IO.lift(() => Session.Failed(error, nameof(Primitive.Built.Presented)))).As();

    private IO<Unit> Forked(Entry entry, IO<object> work, IO<Unit> refreshed, object pending)
        => _cache.Exchange(cache => cache.Waiting(entry.Key, pending) ? cache with { Entries = cache.Entries.Add(entry.Key, entry) } : cache)
            .Bind(prior => when(prior.Waiting(entry.Key, pending), Scopes.Forked(IO.env.Bind(scope => work.Ensuring(outcome => Produced(entry, outcome, refreshed, scope.Token)))
                .Try().runFin.As().Map(unit)).Scoped(Some(workers)).Bind(worker => Updated(entry, row => row with { Worker = Some(worker) })
                    .Bind(registered => unless(registered, worker.Cancel).As()))).As())
            .Ensuring(outcome => when(outcome.IsFail, Updated(entry, static row => row.Result.IsSome ? Some(row) : None).Map(unit)).As());

    private IO<bool> Updated(Entry owner, Func<Entry, Option<Entry>> change) {
        Option<Entry> Owned(Cache cache) => cache.Entries.Find(owner.Key).Filter(row => row.Order == owner.Order);
        return _cache.Exchange(cache => Owned(cache).Map(row => cache with {
            Entries = change(row).Match(next => cache.Entries.SetItem(owner.Key, next), () => cache.Entries.Remove(owner.Key)),
        }).IfNone(cache)).Map(cache => Owned(cache).IsSome);
    }

    private IO<Unit> Produced(Entry owner, Fin<object> outcome, IO<Unit> refreshed, CancellationToken token)
        => (from cancelled in IO.lift(() => token.IsCancellationRequested || outcome.Match(Succ: static _ => false, Fail: static error => error.IsCancellation))
            from owned in Updated(owner, row => cancelled ? None : Some(row with { Result = Some(outcome) }))
            from published in owned && !cancelled
                ? IO.lift(() => outcome.Match(Succ: static _ => unit, Fail: static error => Session.Failed(error, nameof(Widget.Deferred)))) >> refreshed
                : when(owner.Key is Request.Shape, IO.lift(() => {
                    Cache current = _cache.Value;
                    Dispose(Shapes(outcome.ToOption()), toSeq(current.Entries.Values) + current.Retired);
                }).OnMainThread).As()
            select unit).Uninterrupted;

    private Unit Retire(Seq<Entry> entries) {
        Seq<IO<Unit>> releases = toSeq(entries.OrderByDescending(static entry => entry.Order)).Choose(static entry => entry.Worker.Map(static worker => worker.Cancel));
        return releases.IsEmpty ? unit : ignore(_retiring = Session.StartJoined(releases.RunEvery(), _retiring, nameof(WidgetPreparation)));
    }

    private static (Widget Drawing, Seq<(Widget.Sample Sample, bool Drawn)> Samples) Expanded(Widget widget, HashMap<Request, Entry> cached,
        HashSet<(Type, object)> path, HashMap<(Type, object), object> supplied) {
        Seq<Widget.Sample> siblings = widget.Samples.Filter(sample => !path.Contains(sample.Key)).Strict();
        HashMap<(Type, object), object> ready = supplied.TryAddRange(siblings.Choose(sample => sample.Ready.Map(value => (sample.Key, value))));
        return siblings.Fold((Drawing: widget with { Samples = [] }, Samples: Seq<(Widget.Sample, bool)>()), (current, sample) => {
            Option<object> provided = sample.Ready | ready.Find(sample.Key);
            Option<object> value = provided | cached.Find(new Request.Sample(sample.Key)).Bind(static row => row.Value);
            (Widget drawing, Seq<(Widget.Sample, bool)> samples) = Expanded(sample.Project(value), cached, path.Add(sample.Key), ready);
            return (current.Drawing + drawing, (provided.IsNone ? current.Samples.Add((sample, value.IsSome && !drawing.Parts.IsEmpty)) : current.Samples) + samples);
        });
    }

    private static Request.Shape Shape(Primitive.Built primitive, Tolerances tolerances)
        => new(primitive.Identity, new Conditions(tolerances) { Quality = primitive.Quality });

    private static (Request Key, IO<object> Work, bool Required) Preparation(Primitive.Built primitive, Tolerances tolerances) {
        Request.Shape request = Shape(primitive, tolerances);
        return (request, IO.lift(() => primitive.Make(request.Conditions)).Flatten().Map(static geometry => (object)geometry.Strict()), primitive.RequiredForPresentation);
    }

    private static Seq<GeometryBase> Shapes(Option<object> result)
        => result.Map(static held => held is Seq<GeometryBase> shapes ? shapes : Seq<GeometryBase>()).IfNone([]);

    private static Unit Dispose(Seq<GeometryBase> retired, Seq<Entry> retained = default)
        => retired.IsEmpty ? unit : Calls.Disposed(toSeq(retired.Except<GeometryBase>(retained.Bind(static entry => entry.Geometry), System.Collections.Generic.ReferenceEqualityComparer.Instance)));

    internal IO<Unit> Close
        => _cache.Exchange(static _ => new Cache { Closed = true }).Bind(prior => {
            Seq<Entry> active = toSeq(prior.Entries.Values) + prior.Retired;
            return prior.Notify(default).Ensuring(IO.lift(() => Retire(active)).Bind(_ => _retiring))
                .Ensuring(IO.lift(workers.Dispose)).Ensuring(IO.lift(() => Dispose(active.Bind(static entry => entry.Geometry))).OnMainThread);
        }).OnMainThread.Uninterrupted;
}
