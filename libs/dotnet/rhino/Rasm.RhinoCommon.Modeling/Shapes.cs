using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Shapes : IDisposable {
    private int _released;

    public abstract Seq<GeometryBase> Geometry { get; }

    public Seq<Finding> Findings { get; init; }
    public virtual Seq<(int Source, Error Error)> Refusals => [];

    protected virtual IEnumerable<IDisposable> Owned => Geometry.AsEnumerable();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            _ = Release(null);
    }

    protected bool Release(GeometryBase? retained) {
        bool open = Interlocked.Exchange(ref _released, 1) is 0;
        if (open)
            Discard(Owned, retained);

        return open;
    }

    internal static IO<TResult> Captured<TResult>(Func<TResult> make, Func<TResult, IEnumerable<IDisposable?>> outputs)
        => Captured(IO.lift(make), outputs);

    internal static IO<TResult> Captured<TResult>(IO<TResult> make, Func<TResult, IEnumerable<IDisposable?>> outputs)
        => Scopes.Acquired(make, result => IO.lift(() => Discard(outputs(result))));

    internal static IO<TState> Successive<TState, TStep>(TState initial, Seq<TStep> steps, Func<TState, TStep, IO<TState>> apply, Func<TState, IEnumerable<IDisposable>> replaced)
        => (from scope in IO.env
            let current = Ref(Option<Owned<TState>>.None)
            from result in steps.FoldM(initial, (prior, step) => Scopes.Replace(current, Captured(apply(prior, step).Scoped(Some(scope)), replaced)))
            select result).BracketFail();

    private static void Discard(IEnumerable<IDisposable?> outputs, GeometryBase? retained = null)
        => toSeq(outputs.OfType<IDisposable>().Distinct<IDisposable>(ReferenceEqualityComparer.Instance))
            .Filter(piece => !ReferenceEquals(piece, retained) && piece is not CommonObject { Disposed: true } and not CommonObject { IsDocumentControlled: true })
            .Iter(static piece => piece.Dispose());
}

public record Shapes<T>(params Seq<T> Values) : Shapes where T : GeometryBase {
    public Seq<Seq<int>> Sources { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values];

    public IO<T> Only => IO.lift(Fin<T> () => {
        T? retained = Values is [var only] ? only : null;
        return (Release(retained), retained) switch {
            (false, _) => Fault.Of(RhinoReason.Unavailable, nameof(Only)),
            (true, null) => Fault.Of(RhinoReason.Mismatched, Values.Count),
            (true, T value) => value,
        };
    });

    internal Seq<Finding> Unused(int inputs)
        => toSeq(Enumerable.Range(0, inputs).Except(Sources.Flatten())).Strict() switch {
            [] => [],
            var unused => [new Finding.Unused(unused)],
        };

    internal static TShapes Sourced<TShapes>(Seq<Seq<T>> pieces, Func<Seq<T>, TShapes> shaped) where TShapes : Shapes<T>
        => shaped(pieces.Flatten().Strict()) with { Sources = pieces.Map(static (made, subject) => made.Map(_ => Seq(subject))).Flatten().Strict() };

    internal static Shapes<T> Corresponding(Seq<T> pieces) => new(pieces) { Sources = pieces.Map(static (_, index) => Seq(index)).Strict() };

    internal static IO<Shapes<T>> Framed(Plane frame, Func<IO<T>> make)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)).Bind(_ => make()).Map(static piece => new Shapes<T>(piece));

    internal static IO<Shapes<T>> Converted<TSource>(Seq<TSource> sources, Func<TSource, T?> create, int minimum = 1)
        => IO.lift(Fault.Unless(sources.Count >= minimum, RhinoReason.Missing, (sources.Count, minimum)))
            .Bind(_ => Scopes.Transfer(sources.Map((source, index) => Calls.Of(() => create(source))
                | @catch(error => IO.fail<T>(error is Fault<RhinoReason> fault ? fault.At(index) : error))))).Map(Corresponding);

    internal static IO<Shapes<T>> Mapped(Func<(T[]? Rows, IEnumerable<int[]>? Map)> call, int minimum = 0, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from answered in Captured(call, static result => result.Rows ?? [])
            from rows in Calls.Many(() => answered.Rows, minimum, member, line)
            from inputs in IO.lift(Owners(answered.Map, rows.Count, member, line))
            select new Shapes<T>(rows) { Sources = inputs }).BracketFail();

    internal static IO<Shapes<T>> Mapped(int inputs, Func<(T[]? Rows, int[]? Keys)> call, int minimum = 0)
        => (from answered in Captured(call, static result => result.Rows ?? [])
            from rows in Calls.Many(() => answered.Rows, minimum)
            from keys in IO.lift(Conversions.Required(answered.Keys))
            from paired in IO.lift(Fault.Unless(keys.Length == inputs || rows.IsEmpty && keys.Length is 0, RhinoReason.Mismatched, (inputs, keys.Length)))
            let missing = System.Array.FindIndex(keys, key => key < -1 || key >= rows.Count)
            from matched in IO.lift(Fault.Unless(missing < 0, RhinoReason.OutOfRange, rows.Count, missing))
            let sources = keys.Index().ToLookup(static row => row.Item, static row => row.Index)
            select new Shapes<T>(rows) { Sources = rows.Map((_, output) => toSeq(sources[output]).Strict()).Strict() }).BracketFail();

    internal static Fin<Seq<Seq<int>>> Owners(IEnumerable<int[]>? map, int count, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => from groups in Conversions.Required(map, member: member, line: line)
           from inputs in Calls.Each(toSeq(groups), static (owners, index) => Conversions.Required(owners, index).Map(static group => toSeq(group)))
           from paired in Fault.Unless(inputs.Count == count, RhinoReason.Mismatched, (Inputs: inputs.Count, Rows: count))
           select inputs;

    internal static IO<Seq<T>> Accepted(Func<(bool Accepted, Seq<T?> Pieces)> call, object subject, int minimum = 1, Option<int> index = default)
        => (from result in Captured(call, static answer => answer.Pieces.AsEnumerable())
            from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, subject, index))
            from pieces in Calls.Many(() => result.Pieces, minimum)
            select pieces).BracketFail();

    internal static IO<Seq<T>> Created<TResult>(Func<Fin<TResult>> call, Func<GeometryBase[]> read, int minimum = 1)
        => (from made in Captured(() => (Result: call(), Pieces: read()), static answer => answer.Pieces ?? [])
            from result in IO.lift(made.Result)
            from pieces in Calls.Many(() => made.Pieces, minimum)
            from typed in IO.lift(Typed(pieces))
            select typed).BracketFail();

    internal static Fin<Seq<T>> Typed(Seq<GeometryBase> pieces)
        => Calls.Each(pieces, static (piece, index) => piece is T held ? Fin.Succ(held) : Fault.Of(RhinoReason.Mismatched, piece?.ObjectType, index));
}

public sealed record Batch<TShapes>(Seq<(int Source, TShapes Made)> Made, Seq<(int Source, Error Error)> Refused) : Shapes where TShapes : Shapes {
    public override Seq<GeometryBase> Geometry => Made.Bind(static row => row.Made.Geometry).Strict();

    public override Seq<(int Source, Error Error)> Refusals => Refused;

    protected override IEnumerable<IDisposable> Owned => Made.Select(static row => row.Made).AsEnumerable();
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

    internal static Seq<Finding> Locations(params Seq<(DefectKind Kind, Seq<Point3d> At)> rows)
        => rows.Filter(static row => !row.At.IsEmpty).Map(static Finding (row) => new Located(row.Kind, row.At)).Strict();

    public sealed record Unused(Seq<int> Inputs) : Finding;

    public sealed record ToleranceRaised : Finding;

    public sealed record Code(Enum Value) : Finding;

    public sealed record Log(string Text) : Finding;
}
