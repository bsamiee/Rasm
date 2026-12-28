using System.Threading.Channels;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record IterationInputs(Seq<object?> Values) {
    internal static IterationInputs Of(Solving at)
        => new((toSeq(Enumerable.Range(0, at.Access.CountIn)).Map<object?>(index => at.Access.AccessIn(index) switch {
            Access.Item => at.Access.GetIPear(index, out IPear pear) ? pear : null,
            Access.Twig => at.Access.GetITwig(index, out ITwig twig) ? twig : null,
            Access.Tree => null,
        }) + at.Ports.Pins.Map<object?>(pin => at.Access.GetItem(pin, out object value) ? value : null)).Strict());

    // --- [EQUALITY]

    public bool Equals(IterationInputs? other)
        => other is not null && Values.Count == other.Values.Count && Values.Zip(other.Values).ForAll(static pair => Same(pair.First, pair.Second));

    public override int GetHashCode() => Values.Fold(0, static (hash, value) => HashCode.Combine(hash, Hashed(value)));

    private static bool Same(object? held, object? read)
        => (held, read) switch {
            _ when Equals(held, read) => true,
            (IPear left, IPear right) => MetaData.Equals(left.Meta, right.Meta) && Same(left.Item, right.Item),
            (ITwig left, ITwig right) => left.LeafCount == right.LeafCount
                && Enumerable.Range(0, left.LeafCount).All(index => Same(left[index], right[index])),
            (ITree left, ITree right) => left.Paths == right.Paths
                && Enumerable.Range(0, left.PathCount).All(index => Same(left.Twigs[index], right.Twigs[index])),
            (GeometryBase left, GeometryBase right) => GeometryBase.GeometryEquals(left, right),
            (not null, not null) when held.GetType() == read.GetType() => TypeAssistantServer.FindByValue(held)?.Same(held, read) is true,
            _ => false,
        };

    private static int Hashed(object? value)
        => value switch {
            null => 0,
            IPear pear => Hashed(pear.Item),
            ITwig twig => twig.Pears.Aggregate(0, static (hash, pear) => HashCode.Combine(hash, Hashed(pear))),
            GeometryBase geometry => geometry.DataCRC(0u).GetHashCode(),
            _ => value.GetHashCode(),
        };
}

internal sealed class KeptIteration(IterationInputs inputs, IterationResult result) {
    private readonly Atom<(IterationResult Latest, IterationResult Written, int Steps)> _state = Atom((result, result, 0));

    internal IterationInputs Inputs { get; } = inputs;
    internal Option<IO<IterationResult>> Finer => _state.Value.Latest.Finer;
    internal bool IsNewer => _state.Value is var state && !ReferenceEquals(state.Latest, state.Written);
    internal int Steps => _state.Value.Steps;

    internal Unit Advance(Option<IterationResult> finer)
        => ignore(_state.Swap(held => held with { Latest = finer.IfNone(() => held.Latest with { Finer = None }), Steps = held.Steps + 1 }));

    internal Fin<IterationResult> Answer(Solving at)
        => (at.Finishes ? _state.Value.Latest.Finest.RunSafe(at.Environment).Map(finest => Advance(finest)) : unit)
            .Map(_ => _state.Swap(static held => held with { Written = held.Latest }).Latest);
}

internal sealed class KeptGeneration {
    private readonly KeptIterations _owner;
    private readonly IterationInputs _shared;
    private readonly ImmutableArray<KeptIteration?> _prior;
    private readonly KeptIteration?[] _entries;
    private readonly Lazy<ILookup<IterationInputs, KeptIteration>> _moved;

    internal KeptGeneration(KeptIterations owner, IterationInputs shared, ImmutableArray<KeptIteration?> prior, int count) {
        (_owner, _shared, _prior) = (owner, shared, prior);
        _entries = [.. Enumerable.Range(0, count).Select(index => prior.ElementAtOrDefault(index))];
        _moved = new(() => Conversions.Rows(prior).ToLookup(static entry => entry.Inputs));
    }

    internal KeptGeneration Next(int count, IterationInputs shared) => new(_owner, shared, _shared == shared ? [.. _entries] : [], count);

    // --- [LOOKUP]

    internal bool HasNewer => Conversions.Rows(_entries).Exists(static entry => entry.IsNewer);

    internal Option<(KeptIteration Entry, IO<IterationResult> Finer)> Pending
        => toSeq(Conversions.Rows(_entries).Choose(static entry => entry.Finer.Map(finer => (Entry: entry, Finer: finer)))
            .OrderBy(static row => row.Entry.Steps)).Head;

    internal bool Holds(KeptIteration entry) => System.Array.Exists(_entries, held => ReferenceEquals(held, entry));

    // --- [SOLVING]

    internal Fin<IterationResult> Result(Solving at, Func<Fin<IterationResult>> solve) {
        IterationInputs inputs = IterationInputs.Of(at);
        Option<KeptIteration> known = Optional(_prior.ElementAtOrDefault(at.Index)).Filter(entry => entry.Inputs == inputs)
            || Optional(_moved.Value[inputs].FirstOrDefault());
        _entries[at.Index] = known.ValueUnsafe();
        return known.Match(
                Some: static entry => Fin.Succ(entry),
                None: () => {
                    _ = _owner.Superseded();
                    Fin<KeptIteration> solved = solve().Map(result => new KeptIteration(inputs, result));
                    _entries[at.Index] = solved.ToOption().ValueUnsafe();
                    return solved;
                })
            .Bind(entry => entry.Answer(at));
    }
}

internal sealed class KeptIterations {
    private readonly Component _component;
    private readonly Channel<Unit> _due = Channel.CreateBounded<Unit>(1);
    private readonly Ref<Option<(KeptIteration Entry, IO<Unit> Cancel)>> _step = Ref(Option<(KeptIteration Entry, IO<Unit> Cancel)>.None);
    private readonly Atom<(KeptGeneration Latest, bool Accepted)> _state;

    internal KeptIterations(Component component)
        => (_component, _state) = (component, Atom((new KeptGeneration(this, new([]), [], 0), false)));

    // --- [SOLVES]

    internal KeptGeneration Started(int count, IterationInputs shared) {
        KeptGeneration next = _state.Swap(held => (held.Latest.Next(count, shared), false)).Latest;
        return Superseded().Return(next);
    }

    internal Unit Accepted(Option<KeptGeneration> solved) {
        _ = _state.Swap(held => (solved.IfNone(() => held.Latest.Next(0, new([]))), true));
        _ = Superseded();
        return Signalled();
    }

    internal Unit Superseded() {
        bool Outdated((KeptIteration Entry, IO<Unit> Cancel) step) => !_state.Value.Latest.Holds(step.Entry);
        return _step.Value.Exists(Outdated)
            ? ignore(Session.StartAsync(_step.Exchange(held => held.Filter(step => !Outdated(step)))
                .Bind(prior => prior.Filter(Outdated).Traverse(static step => step.Cancel).As().Map(static _ => unit))))
            : unit;
    }

    private Unit Signalled() => ignore(_due.Writer.TryWrite(unit));

    // --- [REFINEMENT]

    internal IO<Unit> Refining
        => from document in IO.lift(() => Conversions.Required(_component.Document, subject: _component.Nomen.Name))
           from worker in Scopes.Forked(_due.Reader.ReadAllAsync().FoldWhileM(unit,
               (_, _) => Turn(document).Map(Next.Loop<Unit, Unit>), static done => done))
           from stopped in DocumentSolutions.Stopped(document).Subscribe(_ => Signalled())
           select unit;

    private IO<Unit> Turn(Document document)
        => IO.lift(() => {
            (KeptGeneration latest, bool accepted) = _state.Value;
            ServerState server = document.Solution.State;
            bool idle = server is { CurrentlyRunning: null, Phase: SolutionPhase.Completed };
            bool open = accepted && _component.Activity is ObjectActivity.Enabled && (idle || server.CurrentlyRunning is not null);
            _ = open && idle && latest.HasNewer ? fun(() => DocumentSolutions.Schedule(_component))() : unit;
            return open ? latest.Pending : None;
        })
            .Bind(pending => pending.Traverse(row => Step(row.Entry, row.Finer)).As()).Map(static _ => unit)
            | @catch(static error => !SolveNotice.Cancels(error), static error => IO.lift(() => Session.Failed(error)));

    private IO<Unit> Step(KeptIteration entry, IO<IterationResult> finer)
        => (from step in Scopes.Forked(finer)
            from begun in _step.Exchange(_ => Some((entry, step.Cancel)))
            from superseded in IO.lift(Superseded)
            from outcome in step.Await.Try().runFin.As()
            from live in _step.Exchange(static _ => None)
            from advanced in when(live.IsSome, IO.lift(() => entry.Advance(outcome.ToOption()))).As()
            from signalled in IO.lift(Signalled)
            select unit).Bracket();
}
