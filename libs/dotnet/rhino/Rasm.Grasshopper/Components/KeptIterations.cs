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
    internal static IterationInputs Of(IDataAccess access, Seq<Guid> pins)
        => new((toSeq(Enumerable.Range(0, access.CountIn)).Map(index => access.AccessIn(index) is Access.Tree ? null : Held(access, index))
            + pins.Map<object?>(pin => access.GetItem(pin, out object value) ? value : null)).Strict());

    internal static object? Held(IDataAccess access, int index)
        => access.AccessIn(index) switch {
            Access.Item => access.GetIPear(index, out IPear pear) ? pear : null,
            Access.Twig => access.GetITwig(index, out ITwig twig) ? twig : null,
            Access.Tree => access.GetITree(index, out ITree tree) ? tree : null,
        };

    // --- [EQUALITY]

    public bool Equals([NotNullWhen(true)] IterationInputs? other)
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

internal sealed class KeptCall(IterationResult result) {
    private readonly Atom<(IterationResult Latest, int Steps)> _state = Atom((result, 0));

    internal IterationResult Latest => _state.Value.Latest;
    internal (int Steps, Option<(KeptCall Call, IO<IterationResult> Finer)> Next) Pending
        => _state.Value switch { var (latest, steps) => (steps, latest.Finer.Map(finer => (this, finer))) };

    internal Unit Advance(Option<IterationResult> finer) => ignore(_state.Swap(held => (finer.IfNone(() => held.Latest with { Finer = None }), held.Steps + 1)));

    internal Fin<Unit> Finish(EnvIO environment) => Latest.Finest.RunSafe(environment).Map(finest => Advance(finest));
}

internal sealed class KeptIteration(IterationInputs inputs, KeptCall call, int place) {
    private IterationResult? _written;

    internal IterationInputs Inputs { get; } = inputs;
    internal KeptCall Call { get; } = call;
    internal bool IsNewer => !ReferenceEquals(_written, Call.Latest);

    internal Fin<Unit> Write(Solving at)
        => (at.Finishes ? Call.Finish(at.Environment) : unit).Bind(_ => (_written = Call.Latest).Row(place)).Bind(result => result.Write(at));
}

internal sealed class KeptGeneration {
    private readonly KeptIterations _owner;
    private readonly IterationInputs _shared;
    private readonly ImmutableArray<KeptIteration?> _prior;
    private readonly KeptIteration?[] _entries;
    private readonly bool[] _answered;
    private readonly Lazy<ILookup<IterationInputs, KeptIteration>> _moved;

    internal KeptGeneration(KeptIterations owner, IterationInputs shared, ImmutableArray<KeptIteration?> prior, int count) {
        (_owner, _shared, _prior, _answered) = (owner, shared, prior, new bool[count]);
        _entries = new KeptIteration?[count];
        prior.AsSpan(0, int.Min(count, prior.Length)).CopyTo(_entries);
        _moved = new(() => prior.OfType<KeptIteration>().ToLookup(static entry => entry.Inputs));
    }

    internal KeptGeneration Next(int count, IterationInputs shared) => new(_owner, shared, _shared == shared ? [.. _entries] : [], count);

    // --- [LOOKUP]

    internal bool HasNewer => System.Array.Exists(_entries, static entry => entry is { IsNewer: true });

    internal Option<(KeptCall Call, IO<IterationResult> Finer)> Pending
        => _entries.OfType<KeptIteration>().Select(static entry => entry.Call.Pending)
            .Where(static row => row.Next.IsSome).DefaultIfEmpty().MinBy(static row => row.Steps).Next;

    internal bool Holds(KeptCall call) => System.Array.Exists(_entries, held => ReferenceEquals(held?.Call, call));

    // --- [SOLVING]

    private Unit Hold(int index, KeptIteration? entry) => ignore((_entries[index], _answered[index]) = (entry, true));

    internal KeptGeneration Accepted()
        => toSeq(_answered.Index()).Filter(static row => !row.Item).Iter(row => _entries[row.Index] = null).Return(this);

    internal Unit Answer(Seq<Solving> rows, Func<Seq<int>, Fin<IterationResult>> solve) {
        Seq<(Solving At, IterationInputs Inputs)> read = rows.Map(static at => (at, IterationInputs.Of(at.Access, at.Ports.Pins))).Strict();
        Seq<int> changed = read.Choose((place, row) => {
            Option<KeptIteration> known = Optional(_prior.ElementAtOrDefault(row.At.Index)).Filter(entry => entry.Inputs == row.Inputs) || Optional(_moved.Value[row.Inputs].FirstOrDefault());
            return Hold(row.At.Index, known.ValueUnsafe()).Return(Conversions.Present(known.IsNone, place));
        }).Strict();
        _ = changed.IsEmpty ? unit : _owner.Superseded().Return(solve(changed)).Match(
            Succ: result => Added(new KeptCall(result)),
            Fail: error => Solving.Rejected(changed.Map(place => rows[place]).Strict(), error));
        return rows.Iter(at => Optional(_entries[at.Index]).Iter(entry => ignore(at.Finished(() => entry.Write(at).MapFail(error => Hold(at.Index, entry: null).Return(error))))));

        Unit Added(KeptCall call)
            => changed.Map((place, order) => (read[place].At.Index, Entry: new KeptIteration(read[place].Inputs, call, order))).Iter(row => ignore(Hold(row.Index, row.Entry)));
    }
}

internal sealed class KeptIterations {
    private readonly Component _component;
    private readonly Channel<Unit> _due = Channel.CreateBounded<Unit>(1);
    private readonly Ref<Option<(KeptCall Call, IO<Unit> Cancel)>> _step = Ref(Option<(KeptCall Call, IO<Unit> Cancel)>.None);
    private readonly Lock _solving = new();
    private (KeptGeneration Latest, bool Accepted) _state;

    internal KeptIterations(Component component)
        => (_component, _state) = (component, (new KeptGeneration(this, new([]), [], 0), false));

    private (KeptGeneration Latest, bool Accepted) State {
        get { lock (_solving) return _state; }
    }

    // --- [SOLVES]

    internal KeptGeneration Started(int count, IterationInputs shared) {
        KeptGeneration next;
        lock (_solving) {
            next = _state.Latest.Next(count, shared);
            _state = (next, false);
        }
        return Superseded().Return(next);
    }

    internal Unit Accepted(Option<KeptGeneration> solved) {
        Option<KeptGeneration> settled = solved.Map(static generation => generation.Accepted());
        lock (_solving) _state = (settled.IfNone(() => _state.Latest.Next(0, new([]))), true);
        _ = Superseded();
        return Signalled();
    }

    internal Unit Superseded() {
        bool Outdated((KeptCall Call, IO<Unit> Cancel) step) => !State.Latest.Holds(step.Call);
        return _step.Value.Exists(Outdated)
            ? ignore(Session.StartAsync(_step.Exchange(held => held.Filter(step => !Outdated(step)))
                .Bind(prior => prior.Filter(Outdated).Traverse(static step => step.Cancel).As().Map(static _ => unit))))
            : unit;
    }

    private Unit Signalled() => ignore(_due.Writer.TryWrite(unit));

    // --- [REFINEMENT]

    internal IO<Unit> Refining
        => from document in IO.lift(() => Conversions.Required(_component.Document, subject: _component.Nomen.Name))
           from worker in Scopes.Forked(IO.env.Bind(env => _due.Reader.ReadAllAsync(env.Token).FoldWhileM(unit,
               (_, _) => Turn(document).Map(Next.Loop<Unit, Unit>), static done => done)))
           from stopped in DocumentSolutions.Stopped(document).Subscribe(_ => Signalled())
           select unit;

    private IO<Unit> Turn(Document document)
        => IO.lift(() => {
            (KeptGeneration latest, bool accepted) = State;
            ServerState server = document.Solution.State;
            bool idle = server is { CurrentlyRunning: null, Phase: SolutionPhase.Completed };
            bool open = accepted && _component.Activity is ObjectActivity.Enabled && (idle || server.CurrentlyRunning is not null);
            _ = open && idle && latest.HasNewer ? fun(() => DocumentSolutions.Schedule(_component))() : unit;
            return open ? latest.Pending : None;
        })
            .Bind(pending => pending.Traverse(row => Step(row.Call, row.Finer)).As()).Map(static _ => unit)
            | @catch(static error => !SolveNotice.Cancels(error), static error => IO.lift(() => Session.Failed(error)));

    private IO<Unit> Step(KeptCall call, IO<IterationResult> finer)
        => (from step in Scopes.Forked(finer)
            from begun in _step.Exchange(_ => Some((call, step.Cancel)))
            from superseded in IO.lift(Superseded)
            from outcome in step.Await.Try().runFin.As()
            from live in _step.Exchange(static _ => None)
            from advanced in when(live.IsSome, IO.lift(() => call.Advance(outcome.ToOption()))).As()
            from signalled in IO.lift(Signalled)
            select unit).Bracket();
}
