using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Threading.Channels;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record IterationInputs(Seq<object?> Values) {
    private static readonly EqualityComparer<object?> s_equality = EqualityComparer<object?>.Create(Same, Hashed);

    internal static IterationInputs Of(IDataAccess access, Seq<Guid> pins)
        => new((toSeq(Enumerable.Range(0, access.CountIn)).Map(index => access.AccessIn(index) is Access.Tree ? null : Held(access, index))
            + pins.Map(pin => access.GetItem(pin, out object value) ? value : null)).Strict());

    internal static object? Held(IDataAccess access, int index)
        => access.AccessIn(index) switch {
            Access.Item => access.GetIPear(index, out IPear pear) ? pear : null,
            Access.Twig => access.GetITwig(index, out ITwig twig) ? twig : null,
            Access.Tree => access.GetITree(index, out ITree tree) ? tree : null,
        };

    public bool Equals([NotNullWhen(true)] IterationInputs? other)
        => other is not null && Values.AsSpan().SequenceEqual(other.Values.AsSpan(), s_equality);

    public override int GetHashCode() => Values.Fold(0, static (hash, value) => HashCode.Combine(hash, Hashed(value)));

    internal static bool Same(object? held, object? read)
        => (held, read) switch {
            _ when Equals(held, read) => true,
            (IPear left, IPear right) => MetaData.Equals(left.Meta, right.Meta) && Same(left.Item, right.Item),
            (ITwig left, ITwig right) => left.LeafCount == right.LeafCount && left.Pears.SequenceEqual(right.Pears, s_equality),
            (ITree left, ITree right) => left.Paths == right.Paths && left.AllTwigs.SequenceEqual(right.AllTwigs, s_equality),
            (GeometryBase left, GeometryBase right) => GeometryBase.GeometryEquals(left, right),
            (not null, not null) when held.GetType() == read.GetType() => TypeAssistantServer.FindByValue(held)?.Same(held, read) is true,
            _ => false,
        };

    private static int Hashed(object? value)
        => value switch {
            null => 0,
            IPear pear => Hashed(pear.Item),
            ITwig twig => twig.Pears.Aggregate(0, static (hash, pear) => HashCode.Combine(hash, Hashed(pear))),
            ITree tree => tree.AllTwigs.Aggregate(tree.Paths.GetHashCode(), static (hash, twig) => HashCode.Combine(hash, Hashed(twig))),
            GeometryBase geometry => geometry.DataCRC(0u).GetHashCode(),
            _ => TypeAssistantServer.FindByValue(value)?.Hash(value) ?? value.GetHashCode(),
        };
}

internal sealed class KeptCall(IterationResult result) {
    private readonly Atom<(IterationResult Latest, int Steps)> _state = Atom((result, 0));

    internal IterationResult Latest => _state.Value.Latest;

    internal (int Steps, Option<(KeptCall Call, IO<IterationResult> Finer)> Next) Pending
        => _state.Value switch { var (latest, steps) => (steps, latest.Finer.Map(finer => (this, finer))) };

    internal Unit Advance(Option<IterationResult> finer, IO<IterationResult>? step = null)
        => ignore(_state.Swap(held => step is null || held.Latest.Finer.Exists(next => ReferenceEquals(next, step))
            ? (finer.IfNone(() => held.Latest with { Finer = None }), held.Steps + 1) : held));

    internal Fin<Unit> Finish(EnvIO environment)
        => Latest is { Finer.IsSome: true } latest ? latest.Finest.RunSafe(environment).Map(finest => Advance(finest)) : unit;
}

internal sealed class KeptGeneration {
    private sealed record Entry(IterationInputs Inputs, KeptCall Call, int Place);

    private readonly KeptIterations _owner;
    private readonly IterationInputs _shared;
    private readonly Entry?[] _entries;
    private readonly IterationResult?[] _written;
    private readonly Lazy<ILookup<IterationInputs, Entry>> _moved;
    private KeptGeneration? _prior;

    internal KeptGeneration(KeptIterations owner, IterationInputs shared, KeptGeneration? prior, int count) {
        (_owner, _shared, _entries, _written) = (owner, shared, new Entry?[count], new IterationResult?[count]);
        _prior = prior?._shared == shared ? prior : null;
        _prior?._entries.AsSpan(..int.Min(count, _prior._entries.Length)).CopyTo(_entries);
        _moved = new(() => _entries.OfType<Entry>().ToLookup(static entry => entry.Inputs));
    }

    // --- [LOOKUP]

    internal bool HasNewer => _entries.Index().Any(row => !ReferenceEquals(_written[row.Index], row.Item?.Call.Latest));

    internal Option<(KeptCall Call, IO<IterationResult> Finer)> Pending
        => _entries.OfType<Entry>().Select(static entry => entry.Call.Pending)
            .Where(static row => row.Next.IsSome).DefaultIfEmpty().MinBy(static row => row.Steps).Next;

    internal bool Holds(KeptCall call) => System.Array.Exists(_entries, entry => ReferenceEquals(entry?.Call, call));

    private Entry? Find(int index, IterationInputs inputs)
        => _entries.ElementAtOrDefault(index) is { } entry && entry.Inputs == inputs ? entry : _moved.Value[inputs].FirstOrDefault();

    // --- [SOLVES]

    internal KeptGeneration Accepted() {
        _prior = null;
        _ = toSeq(_written.Index()).Filter(static row => row.Item is null).Iter(row => _entries[row.Index] = null);
        return this;
    }

    internal Unit Answer(Seq<Solving> rows, Func<Seq<int>, Fin<IterationResult>> solve) {
        Seq<(Solving At, IterationInputs Inputs)> read = rows.Map(static at => (at, IterationInputs.Of(at.Access, at.Ports.Pins))).Strict();
        Seq<int> changed = read.Choose((place, row) => {
            row.At.Token.ThrowIfCancellationRequested();
            return Conversions.Present((_entries[row.At.Index] = _prior?.Find(row.At.Index, row.Inputs)) is null, place);
        }).Strict();
        _ = changed.IsEmpty ? unit : _owner.Superseded().Return(solve(changed)).Match(
            Succ: result => Added(new KeptCall(result)),
            Fail: error => Solving.Rejected(changed.Map(place => rows[place]).Strict(), error));
        return rows.Iter(at => Optional(_entries[at.Index]).Iter(entry => ignore(at.Finished(() =>
            from ready in at.Finishes ? entry.Call.Finish(at.Environment) : unit
            let latest = entry.Call.Latest
            from result in latest.Row(entry.Place)
            from written in result.Write(at)
            select ignore(_written[at.Index] = latest)))));

        Unit Added(KeptCall call)
            => changed.AsIterable().Iter((place, order) => _entries[read[place].At.Index] = new(read[place].Inputs, call, order));
    }
}

internal sealed class KeptIterations(Component component) {
    private readonly Channel<Unit> _due = Channel.CreateBounded<Unit>(1);
    private readonly Ref<Option<(KeptCall Call, IO<Unit> Cancel)>> _step = Ref(Option<(KeptCall Call, IO<Unit> Cancel)>.None);
    private readonly Lock _solving = new();
    private (KeptGeneration? Running, KeptGeneration? Accepted) _state;

    private (KeptGeneration? Running, KeptGeneration? Accepted) State {
        get { lock (_solving) return _state; }
    }

    // --- [SOLVES]

    internal KeptGeneration Started(int count, IterationInputs shared) {
        KeptGeneration next;
        lock (_solving) {
            next = new(this, shared, _state.Accepted, count);
            _state.Running = next;
        }

        return Superseded().Return(next);
    }

    internal Unit Settled(Option<KeptGeneration> solved, bool accepted) {
        lock (_solving) {
            if (!ReferenceEquals(_state.Running, solved.ValueUnsafe()))
                return unit;
            _state = (null, accepted ? _state.Running?.Accepted() : _state.Accepted);
        }

        _ = Superseded();
        return Signalled();
    }

    internal Unit Superseded() {
        bool Outdated((KeptCall Call, IO<Unit> Cancel) step)
            => State switch { var (running, accepted) => (running ?? accepted)?.Holds(step.Call) is not true };
        return _step.Value.Exists(Outdated)
            ? ignore(Session.StartAsync(_step.Exchange(held => held.Filter(step => !Outdated(step)))
                .Bind(prior => prior.Filter(Outdated).Traverse(static step => step.Cancel).As().Map(static _ => unit))))
            : unit;
    }

    private Unit Signalled() => ignore(_due.Writer.TryWrite(unit));

    // --- [REFINEMENT]

    internal IO<Unit> Refining
        => from document in IO.lift(() => Conversions.Required(component.Document, subject: component.Nomen.Name))
           from worker in Scopes.Forked(IO.env.Bind(env => _due.Reader.ReadAllAsync(env.Token).FoldWhileM(unit,
               (_, _) => Turn(document).Map(Next.Loop<Unit, Unit>), static done => done)))
           from stopped in DocumentSolutions.Stopped(document).Subscribe(_ => Signalled())
           select unit;

    private IO<Unit> Turn(Document document)
        => IO.lift(() => {
            ServerState server = document.Solution.State;
            bool idle = server is { CurrentlyRunning: null, Phase: SolutionPhase.Completed };
            return State is (null, { } latest) && component.Activity is ObjectActivity.Enabled && (idle || server.CurrentlyRunning is not null)
                ? (idle && latest.HasNewer ? fun(() => DocumentSolutions.Schedule(component))() : unit).Return(latest.Pending)
                : Option<(KeptCall Call, IO<IterationResult> Finer)>.None;
        })
            .Bind(pending => pending.Traverse(row => Step(row.Call, row.Finer)).As()).Map(static _ => unit)
            | @catch(static error => !SolveNotice.Cancels(error), static error => IO.lift(() => Session.Failed(error)));

    private IO<Unit> Step(KeptCall call, IO<IterationResult> finer)
        => (from step in Scopes.Forked(finer)
            from begun in _step.Exchange(_ => Some((call, step.Cancel)))
            from superseded in IO.lift(Superseded)
            from outcome in step.Await.Try().runFin.As()
            from live in _step.Exchange(static _ => None)
            from advanced in when(live.IsSome, IO.lift(() => call.Advance(outcome.ToOption(), finer))).As()
            from signalled in IO.lift(Signalled)
            select unit).Bracket();
}
