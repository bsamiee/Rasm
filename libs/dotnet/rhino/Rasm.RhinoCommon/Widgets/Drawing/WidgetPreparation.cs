using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Widgets.Drawing;

internal sealed class WidgetPreparation : IDisposable {
    private sealed class Job(IO<object> work) {
        internal IO<object> Work { get; } = work;
        internal Option<ForkIO<Unit>> Fork { get; set; }
    }

    private sealed record Cache {
        internal HashMap<(Type Type, object Identity), Option<object>> Results { get; init; }
        internal HashMap<(Type Type, object Identity), Job> Running { get; init; }
        internal Seq<GeometryBase> Retired { get; init; }
        internal bool Closed { get; init; }

        internal bool Owns((Type Type, object Identity) key, Job job) => !Closed && Running.Find(key).Exists(active => ReferenceEquals(active, job));

        internal bool Waiting((Type Type, object Identity) key) => !Closed && !Results.ContainsKey(key) && !Running.ContainsKey(key);
    }

    private readonly Ref<Cache> _cache = Ref(new Cache());

    internal IO<Unit> Sweep
        => _cache.Exchange(static cache => cache with { Retired = [] })
            .Bind(cache => IO.lift(() => Dispose(cache.Retired, Geometry(cache.Results)))).OnMainThread;

    public void Dispose() {
        Cache prior = atomic(() => (Held: _cache.Value, Closed: _cache.Swap(static _ => new Cache { Closed = true })).Held);
        Dispose(Geometry(prior.Results) + prior.Retired);
    }

    internal IO<Widget> Prepare(Widget widget, Tolerances tolerances, IO<Unit> refreshed)
        => from cached in IO.lift(() => _cache.Value.Results)
           let expanded = Expanded(widget, cached, HashSet<(Type, object)>())
           let conditions = new Conditions(tolerances) { Fidelity = Fidelity.Draft }
           let shapes = toSeq(expanded.Drawing.Parts.Bind(static part => part.Primitives).OfType<Primitive.Built>())
           let jobs = expanded.Samples.Map(static sample => (Key: sample.Key, Work: sample.Work)) + shapes.Map(built => (
               Key: GeometryKey(built.Identity), Work: IO.lift(() => built.Make(conditions)).Flatten().Map(static geometry => (object)geometry.Strict())))
           let wanted = toSeq(jobs.DistinctBy(static job => job.Key)).Map(static job => (job.Key, Job: new Job(job.Work))).Strict()
           let identities = toHashSet(wanted.Map(static row => row.Key))
           let ready = toHashSet(expanded.Samples.Filter(static sample => sample.Ready.IsSome).Map(static sample => sample.Key))
           from prior in _cache.Exchange(cache => cache.Closed ? cache : cache with {
               Results = cache.Results.Filter((key, _) => identities.Contains(key)),
               Retired = cache.Retired + Geometry(cache.Results.Filter((key, _) => !identities.Contains(key))),
               Running = cache.Running.Filter((key, _) => identities.Contains(key) && !ready.Contains(key)),
           })
           from cancelled in toSeq(prior.Running.AsIterable()).Filter(row => !identities.Contains(row.Key) || ready.Contains(row.Key))
               .Choose(static row => row.Value.Fork).IterM(static fork => fork.Cancel)
           from forked in wanted.Filter(row => !ready.Contains(row.Key)).IterM(row => Forked(row.Key, row.Job, refreshed))
           select expanded.Drawing with {
               AwaitingSamples = expanded.Drawing.AwaitingSamples || wanted.Exists(job => !cached.ContainsKey(job.Key) && !ready.Contains(job.Key)),
               Parts = expanded.Drawing.Parts.Map(part => part with {
                   Primitives = part.Primitives.Bind(primitive => primitive is Primitive.Built built
                       ? Geometry(cached.Find(GeometryKey(built.Identity)).Bind(static filled => filled)).Map<Primitive>(static geometry => new Primitive.Geometry(geometry))
                       : Seq(primitive)),
               }).Strict(),
           };

    private IO<Unit> Forked((Type Type, object Identity) key, Job job, IO<Unit> refreshed)
        => from prior in _cache.Exchange(cache => cache.Waiting(key) ? cache with { Running = cache.Running.Add(key, job) } : cache)
           from forked in when(prior.Waiting(key), Scopes.Forked(IO.env.Bind(scope => job.Work.Ensuring(outcome => Produced(key, job, outcome, scope.Token, refreshed)))
               .Try().runFin.As().Map(unit))
               .Map(fork => ignore(job.Fork = Some(fork))).Ensuring(outcome => when(outcome.IsFail,
                   _cache.Exchange(cache => cache.Owns(key, job) ? cache with { Running = cache.Running.Remove(key) } : cache).Map(unit)).As())).As()
           select unit;

    private IO<Unit> Produced((Type Type, object Identity) key, Job job, Fin<object> outcome, CancellationToken token, IO<Unit> refreshed) {
        bool cancelled = outcome.Match(Succ: static _ => false, Fail: static error => error.IsCancellation);
        return from prior in _cache.Exchange(cache => !cache.Owns(key, job) ? cache : cache with {
            Running = cache.Running.Remove(key),
            Results = cancelled || token.IsCancellationRequested ? cache.Results : cache.Results.AddOrUpdate(key, outcome.ToOption()),
        })
               from published in prior.Owns(key, job) && !cancelled && !token.IsCancellationRequested
                   ? IO.lift(() => outcome.Match(Succ: static _ => unit, Fail: static error => Session.Failed(error, nameof(Widget.Deferred)))) >> refreshed
                   : when(key.Type == typeof(WidgetPreparation), IO.lift(() => {
                       Cache current = _cache.Value;
                       Dispose(Geometry(outcome.ToOption()), Geometry(current.Results) + current.Retired);
                   }).OnMainThread).As()
               select unit;
    }

    private static (Widget Drawing, Seq<Widget.Sample> Samples) Expanded(Widget widget, HashMap<(Type, object), Option<object>> cached, HashSet<(Type, object)> path)
        => widget.Samples.Filter(sample => !path.Contains(sample.Key)).Fold((Drawing: widget with { Samples = [] }, Samples: Seq<Widget.Sample>()),
            (current, sample) => {
                (Widget drawing, Seq<Widget.Sample> samples) = Expanded(sample.Project(cached.Find(sample.Key).Bind(static held => held) | sample.Ready),
                    cached, path.Add(sample.Key));
                return (current.Drawing + drawing, current.Samples.Add(sample) + samples);
            });

    private static (Type Type, object Identity) GeometryKey(object identity) => (typeof(WidgetPreparation), identity);

    private static Seq<GeometryBase> Geometry(HashMap<(Type Type, object Identity), Option<object>> cache)
        => toSeq(cache.AsIterable()).Filter(static row => row.Key.Type == typeof(WidgetPreparation)).Bind(static row => Geometry(row.Value));

    private static Seq<GeometryBase> Geometry(Option<object> result)
        => result.Map(static held => held is Seq<GeometryBase> shapes ? shapes : Seq<GeometryBase>()).IfNone([]);

    private static void Dispose(Seq<GeometryBase> retired, Seq<GeometryBase> retained = default)
        => (retired.IsEmpty ? [] : toSeq(retired.Except<GeometryBase>(retained, ReferenceEqualityComparer.Instance))).Iter(static shape => shape.Dispose());
}
