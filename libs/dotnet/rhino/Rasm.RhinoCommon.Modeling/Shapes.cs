using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Shapes : IDisposable {
    private readonly StrongBox<int> _released = new();

    public abstract Seq<GeometryBase> Geometry { get; }

    public Seq<Finding> Findings { get; init; }

    public Seq<(Seq<int> At, Error Error)> Refused { get; init; }

    internal Fin<Unit> Complete => Refused.IsEmpty
        ? unit
        : Error.Many(Refused.Map(static row => row.At.Last.Fold(row.Error, static (error, at) => error.Indexed(at))).Strict());

    protected virtual IEnumerable<IDisposable> Owned => Geometry.AsEnumerable();

    internal static Fin<Seq<Seq<int>>> Owners(IEnumerable<int[]>? map, int count, [CallerArgumentExpression(nameof(map))] string expression = "")
        => from groups in Conversions.Required(map, expression: expression)
           from inputs in Calls.Each(toSeq(groups), static (owners, index) => Conversions.Required(owners, index).Map(static ids => toSeq(ids)))
           from paired in Fault.Unless(inputs.Count == count, RhinoReason.Mismatched, (Inputs: inputs.Count, Rows: count))
           select inputs;

    internal static Seq<Option<int>> Matched<T>(Seq<T> held, Seq<T> wanted) {
        static IEnumerable<((T Item, int Copy) Key, int Index)> Copies(Seq<T> items)
            => items.Index().GroupBy(static row => row.Item).SelectMany(static same => same.Select(static (row, copy) => ((row.Item, copy), row.Index)));

        FrozenDictionary<(T Item, int Copy), int> places = Copies(held).ToFrozenDictionary(static row => row.Key, static row => row.Index);
        return toSeq(Copies(wanted).OrderBy(static row => row.Index).Select(row => Conversions.Present(places.TryGetValue(row.Key, out int index), index))).Strict();
    }

    internal static IO<TState> Successive<TState, TStep>(TState initial, Seq<TStep> steps, Func<TState, TStep, IO<TState>> apply, Func<TState, IEnumerable<IDisposable>> replaced)
        => (from scope in IO.env
            let current = Ref(Option<Owned<TState>>.None)
            from result in steps.FoldM(initial, (prior, step) => Scopes.Replace(current, Scopes.Captured(apply(prior, step).Scoped(Some(scope)), replaced)))
            select result).BracketFail();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) => Claim(disposing).Iter(static owned => Calls.Disposed(owned));

    private protected Option<Seq<IDisposable>> Claim(bool disposing = true)
        => disposing && Interlocked.Exchange(ref _released.Value, 1) is 0 ? Some(toSeq(Owned)) : None;
}

public record Shapes<T>(params Seq<T> Values) : Shapes where T : GeometryBase {
    public Seq<Seq<int>> Sources { get; init; }

    public bool HasSources => Sources.Count == Values.Count;

    public override Seq<GeometryBase> Geometry => [.. Values];

    public IO<T> Only => IO.lift(() => Claim().Match<Fin<T>>(
        Some: owned => (Complete, Values) switch {
            (Fin<Unit>.Fail { Error: var error }, _) => Calls.Disposed(owned).Return(error),
            (_, [T only]) => Calls.Disposed(owned.Filter(piece => !ReferenceEquals(piece, only))).Return(only),
            _ => Calls.Disposed(owned).Return(Fault.Of(RhinoReason.Mismatched, Values.Count)),
        },
        None: static () => Fault.Of(RhinoReason.Unavailable, nameof(Only))));

    [Description("Hands the pieces on as one kind, or refuses the first of another kind and releases them all")]
    public IO<Shapes<TPiece>> Cast<TPiece>() where TPiece : GeometryBase
        => IO.lift(() => Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Cast))).Bind(owned => Shapes<TPiece>.Typed([.. Values])
            .Map(pieces => Calls.Disposed(toSeq(owned.AsEnumerable().Except<IDisposable>(pieces.AsEnumerable(), ReferenceEqualityComparer.Instance)))
                .Return(new Shapes<TPiece>(pieces) { Sources = Sources, Findings = Findings, Refused = Refused }))
            .MapFail(error => Calls.Disposed(owned).Return(error))));

    internal Seq<Finding> Unused(int inputs)
        => !HasSources ? [] : toSeq(Enumerable.Range(0, inputs).Except(Sources.Flatten())).Strict() switch {
            [] => [],
            var unused => [new Finding.Unused(unused)],
        };

    internal static TShapes Sourced<TShapes>(Seq<Seq<T>> pieces, Func<Seq<T>, TShapes> shaped) where TShapes : Shapes<T>
        => shaped(pieces.Flatten().Strict()) with { Sources = pieces.Map(static (made, subject) => made.Map(_ => Seq(subject))).Flatten().Strict() };

    internal static Shapes<T> Corresponding(Seq<T> pieces) => new(pieces) { Sources = pieces.Map(static (_, index) => Seq(index)).Strict() };

    internal static IO<T> Computed(Func<CancellationToken, T?> call, [CallerArgumentExpression(nameof(call))] string expression = "")
        => (from token in cancelToken
            from made in Scopes.Captured(() => call(token), static value => [value])
            from complete in token.Active
            from valid in Calls.Of(() => made, expression)
            select valid).BracketFail();

    internal static IO<Shapes<T>> Converted<TSource>(
        Seq<TSource> sources, Func<TSource, T?> create, int minimum = 1, [CallerArgumentExpression(nameof(create))] string expression = "")
        => IO.lift(Fault.Unless(sources.Count >= minimum, RhinoReason.Missing, (sources.Count, minimum)))
            .Bind(_ => Scopes.Transfer(sources.Map((source, index) => Calls.Of(() => create(source), expression)
                | @catch(error => IO.fail<T>(error.Indexed(index)))))).Map(Corresponding);

    internal static IO<Shapes<T>> Mapped(Func<(T[]? Rows, IEnumerable<int[]>? Map)> call, int minimum = 0, [CallerArgumentExpression(nameof(call))] string expression = "")
        => (from answered in Scopes.Captured(call, static result => result.Rows ?? [])
            from rows in Calls.Many(() => answered.Rows, minimum, expression)
            from inputs in IO.lift(answered.Map is null ? Seq<Seq<int>>() : Owners(answered.Map, rows.Count, expression))
            select new Shapes<T>(rows) { Sources = inputs }).BracketFail();

    internal static IO<Shapes<T>> Mapped(int inputs, Func<(T[]? Rows, int[]? Keys)> call, int minimum = 0)
        => (from answered in Scopes.Captured(call, static result => result.Rows ?? [])
            from rows in Calls.Many(() => answered.Rows, minimum)
            from keys in IO.lift(Conversions.Required(answered.Keys))
            from paired in IO.lift(Fault.Unless(keys.Length == inputs || (rows.IsEmpty && keys.Length is 0), RhinoReason.Mismatched, (inputs, keys.Length)))
            let missing = System.Array.FindIndex(keys, key => key < -1 || key >= rows.Count)
            from matched in IO.lift(Fault.Unless(missing < 0, RhinoReason.OutOfRange, rows.Count, missing))
            let sources = keys.Index().ToLookup(static row => row.Item, static row => row.Index)
            select new Shapes<T>(rows) { Sources = rows.Map((_, output) => toSeq(sources[output]).Strict()).Strict() }).BracketFail();

    internal static IO<Seq<T>> Accepted(Func<(bool Accepted, Seq<T?> Pieces)> call, object subject, int minimum = 1, Option<int> index = default)
        => (from result in Scopes.Captured(call, static answer => answer.Pieces.AsEnumerable())
            from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, subject, index))
            from pieces in Calls.Many(() => result.Pieces, minimum)
            select pieces).BracketFail();

    internal static Fin<Seq<T>> Typed(Seq<GeometryBase> pieces)
        => Calls.Each(pieces, static (piece, index) => piece is T held ? Fin.Succ(held) : Fault.Of(RhinoReason.Mismatched, piece?.ObjectType, index));
}

public sealed record Batch<TShapes> : Shapes where TShapes : Shapes {
    public Seq<(int Source, TShapes Made)> Made { get; }

    public override Seq<GeometryBase> Geometry => Made.Bind(static row => row.Made.Geometry).Strict();

    protected override IEnumerable<IDisposable> Owned => Made.Select(static row => row.Made).AsEnumerable();

    public Batch(Seq<(int Source, TShapes Made)> made, Seq<(Seq<int> At, Error Error)> refused = default) {
        Made = made;
        Findings = made.Bind(static row => row.Made.Findings).Strict();
        Refused = refused + made.Bind(static row => row.Made.Refused.Map(refusal => (At: row.Source.Cons(refusal.At).Strict(), refusal.Error))).Strict();
    }
}

public closed record Finding {
    public sealed record Deviation(double Distance) : Finding {
        public Option<Line> Between { get; init; }
    }

    public sealed record Smoothness(Brep.VariationalPatchResult Result) : Finding;

    public sealed record RailFit(Seq<double> Deviations, Seq<double> FaceAngles, double BezierAngle, double BezierCurvature) : Finding;

    public sealed record Catenary(Point3d Apex, double Parameter, double Length) : Finding;

    public sealed record Strain(Seq<(Line Flat, Line Source)> Lengths, Seq<MeshFace> Areas) : Finding;

    public sealed record Located(DefectKind Kind, Seq<Point3d> At) : Finding;

    public sealed record Unused(Seq<int> Inputs) : Finding;

    public sealed record ToleranceRaised(double Tolerance, Seq<int> Inputs) : Finding;

    public sealed record FailedCutters(Seq<int> Inputs) : Finding;

    public sealed record Code(Enum Value) : Finding;

    public sealed record Log(string Text) : Finding;

    internal static Seq<Finding> Locations(params Seq<(DefectKind Kind, Seq<Point3d> At)> rows)
        => rows.Filter(static row => !row.At.IsEmpty).Map(static Finding (row) => new Located(row.Kind, row.At)).Strict();
}
