using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class WidgetPreparation : IDisposable {
    private closed record Request {
        internal sealed record Sample((Type Type, object Identity) Key) : Request;
        internal sealed record Shape(object Identity, Conditions Conditions) : Request;
    }

    private sealed record Entry {
        internal object Owner { get; } = new();
        internal Option<ForkIO<Unit>> Worker { get; init; }
        internal Option<Fin<object>> Result { get; init; }
        internal Option<object> Value => Result.Bind(static outcome => outcome.ToOption());
    }

    private sealed record Cache {
        internal HashMap<Request, Entry> Entries { get; init; }
        internal Seq<GeometryBase> Retired { get; init; }
        internal bool Closed { get; init; }

        internal bool Waiting(Request key) => !Closed && !Entries.ContainsKey(key);
    }

    private readonly Ref<Cache> _cache = Ref(new Cache());

    internal IO<Unit> Sweep
        => _cache.Exchange(static cache => cache with { Retired = [] })
            .Bind(cache => IO.lift(() => Dispose(cache.Retired, Geometry(cache.Entries)))).OnMainThread;

    internal IO<Widget> Prepare(Widget widget, Tolerances tolerances, IO<Unit> refreshed)
        => from cached in IO.lift(() => _cache.Value.Entries)
           let expanded = Expanded(widget, cached, [], [])
           let shapes = toSeq(expanded.Drawing.Parts.Bind(static part => part.Primitives).OfType<Primitive.Built>())
           let jobs = expanded.Samples.Map(static sample => (Key: (Request)new Request.Sample(sample.Key), sample.Work, Required: sample.RequiredForPresentation))
               + shapes.Map(built => Preparation(built, tolerances))
           let needed = toSeq(jobs.DistinctBy(static job => job.Key)).Strict()
           let wanted = toHashSet(needed.Map(static row => row.Key))
           from prior in _cache.Exchange(cache => cache.Closed ? cache : cache with {
               Entries = cache.Entries.Filter((key, _) => wanted.Contains(key)),
               Retired = cache.Retired + Geometry(cache.Entries.Filter((key, _) => !wanted.Contains(key))),
           })
           from cancelled in IO.lift(() => Retire(Workers(prior.Entries.Filter((key, _) => !wanted.Contains(key)))))
           from waiting in IO.lift(() => needed.Filter(row => _cache.Value.Waiting(row.Key)).Strict())
           from forked in waiting.IterM(row => Forked(row.Key, row.Work, refreshed))
           select expanded.Drawing with {
               AwaitingSamples = expanded.Drawing.AwaitingSamples || jobs.Exists(job => job.Required && !cached.Find(job.Key).Exists(static entry => entry.Result.IsSome)),
               Parts = expanded.Drawing.Parts.Map(part => part with {
                   Primitives = part.Primitives.Bind(primitive => primitive is Primitive.Built built
                       ? Geometry(cached.Find(Shape(built, tolerances)).Bind(static row => row.Value)).Choose(built.Project)
                       : Seq(primitive)),
               }).Strict(),
           };

    private IO<Unit> Forked(Request key, IO<object> work, IO<Unit> refreshed) {
        Entry entry = new();
        return (from prior in _cache.Exchange(cache => cache.Waiting(key) ? cache with { Entries = cache.Entries.Add(key, entry) } : cache)
                from forked in when(prior.Waiting(key), Scopes.Forked(IO.env.Bind(scope => work.Ensuring(outcome => Produced(key, entry, outcome, refreshed, scope.Token)))
                    .Try().runFin.As().Map(unit))
                    .Bind(worker => Updated(key, entry, row => row with { Worker = Some(worker) })
                        .Bind(registered => unless(registered, IO.lift(() => Retire([worker]))).As()))).As()
                select unit).Ensuring(outcome => when(outcome.IsFail, Updated(key, entry, static row => row.Result.IsSome ? Some(row) : None).Map(unit)).As());
    }

    private IO<bool> Updated(Request key, Entry owner, Func<Entry, Option<Entry>> change) {
        Option<Entry> Owned(Cache cache) => cache.Entries.Find(key).Filter(row => ReferenceEquals(row.Owner, owner.Owner));
        return _cache.Exchange(cache => Owned(cache).Map(row => cache with {
            Entries = change(row).Match(next => cache.Entries.SetItem(key, next), () => cache.Entries.Remove(key)),
        }).IfNone(cache)).Map(cache => Owned(cache).IsSome);
    }

    private IO<Unit> Produced(Request key, Entry owner, Fin<object> outcome, IO<Unit> refreshed, CancellationToken token)
        => (from cancelled in IO.lift(() => token.IsCancellationRequested || outcome.Match(Succ: static _ => false, Fail: static error => error.IsCancellation))
            from owned in Updated(key, owner, row => cancelled ? None : Some(row with { Result = Some(outcome) }))
            from published in owned && !cancelled
                ? IO.lift(() => outcome.Match(Succ: static _ => unit, Fail: static error => Session.Failed(error, nameof(Widget.Deferred)))) >> refreshed
                : when(key is Request.Shape, IO.lift(() => {
                    Cache current = _cache.Value;
                    Dispose(Geometry(outcome.ToOption()), Geometry(current.Entries) + current.Retired);
                }).OnMainThread).As()
            select unit).Uninterrupted;

    private static Seq<ForkIO<Unit>> Workers(HashMap<Request, Entry> entries) => toSeq(entries.Values).Choose(static row => row.Worker);

    private static Unit Retire(Seq<ForkIO<Unit>> workers)
        => workers.IsEmpty ? unit : ignore(Session.StartAsync(Calls.Each(workers.Map(static worker => worker.Cancel)), nameof(WidgetPreparation)));

    private static (Widget Drawing, Seq<Widget.Sample> Samples) Expanded(Widget widget, HashMap<Request, Entry> cached,
        HashSet<(Type, object)> path, HashMap<(Type, object), object> supplied) {
        Seq<Widget.Sample> siblings = widget.Samples.Filter(sample => !path.Contains(sample.Key)).Strict();
        HashMap<(Type, object), object> ready = siblings.Choose(sample => sample.Ready.Map(value => (sample.Key, value)))
            .Fold(supplied, static (known, row) => known.TryAdd(row.Key, row.value));
        return siblings.Fold((Drawing: widget with { Samples = [] }, Samples: Seq<Widget.Sample>()), (current, sample) => {
            Option<object> provided = sample.Ready | ready.Find(sample.Key);
            (Widget drawing, Seq<Widget.Sample> samples) = Expanded(sample.Project(provided | cached.Find(new Request.Sample(sample.Key)).Bind(static row => row.Value)),
                cached, path.Add(sample.Key), ready);
            return (current.Drawing + drawing, (provided.IsNone ? current.Samples.Add(sample) : current.Samples) + samples);
        });
    }

    private static Request.Shape Shape(Primitive.Built primitive, Tolerances tolerances)
        => new(primitive.Identity, new Conditions(tolerances) { Fidelity = primitive.Fidelity });

    private static (Request Key, IO<object> Work, bool Required) Preparation(Primitive.Built primitive, Tolerances tolerances) {
        Request.Shape request = Shape(primitive, tolerances);
        return (request, IO.lift(() => primitive.Make(request.Conditions)).Flatten().Map(static geometry => (object)geometry.Strict()), primitive.RequiredForPresentation);
    }

    private static Seq<GeometryBase> Geometry(HashMap<Request, Entry> cache)
        => toSeq(cache.AsIterable()).Filter(static row => row.Key is Request.Shape).Bind(static row => Geometry(row.Value.Value));

    private static Seq<GeometryBase> Geometry(Option<object> result)
        => result.Map(static held => held is Seq<GeometryBase> shapes ? shapes : Seq<GeometryBase>()).IfNone([]);

    private static void Dispose(Seq<GeometryBase> retired, Seq<GeometryBase> retained = default)
        => (retired.IsEmpty ? [] : toSeq(retired.Except<GeometryBase>(retained, System.Collections.Generic.ReferenceEqualityComparer.Instance))).Iter(static shape => shape.Dispose());

    public void Dispose() {
        Cache prior = atomic(() => (Held: _cache.Value, Closed: _cache.Swap(static _ => new Cache { Closed = true })).Held);
        Retire(Workers(prior.Entries));
        Dispose(Geometry(prior.Entries) + prior.Retired);
    }
}
