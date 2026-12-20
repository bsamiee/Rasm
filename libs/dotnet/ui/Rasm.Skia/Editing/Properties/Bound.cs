using System.Globalization;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Bound(Key Key, string Name) {
    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    public static Bound<T> ReadOnly<T>(Key key, string name, T value) where T : notnull
        => Reading(key, name, Some(value));

    internal static Bound<T> Reading<T>(Key key, string name, Option<T> value) where T : notnull
        => new(key, name, value, _ => IO.fail<Unit>(Fault.Of(SkiaReason.Derived, key)));

    public static Bound<T> OnCommit<T>(Key key, string name, T value, Func<T, IO<Unit>> write) where T : notnull
        => new(key, name, Some(value), edit => when(edit.Phase == EditPhase.Commit, IO.lift(() => edit.Change(value)).Bind(write)).As()) {
            Settable = true,
        };

    public Option<string> Help { get; init; }
    public bool Settable { get; init; }
    public bool Mixed { get; init; }
    public Option<Error> Refused { get; init; }
    public QuantityFormat Format { get => Formatted(s_invariant); init => DisplayFormat = Some(value); }
    internal Option<QuantityFormat> DisplayFormat { get; init; }
    internal double CoordinateScale { get; init; } = 1d;

    internal QuantityFormat Formatted(QuantityFormat fallback) => DisplayFormat.IfNone(fallback).Rescaled(CoordinateScale);

    public abstract bool Changed { get; }

    internal abstract bool IsConfigured { get; }

    public abstract Option<string> Text { get; }

    public abstract IO<Unit> Reset { get; }

    public HashSet<StyleState> Marks
        => toHashSet(Seq((Holds: Changed, State: StyleState.Changed), (Holds: Mixed, State: StyleState.Mixed), (Holds: Refused.IsSome, State: StyleState.Refused))
            .Filter(static mark => mark.Holds)
            .Map(static mark => mark.State));

    public static View Blank { get; } = new View.Layers { Style = new(StyleRole.Checkmark) { States = [StyleState.Mixed] } };

    public abstract IO<Unit> Stepped(int steps, Gear gear);

    public abstract Bound Rescaled(double factor);

    public abstract TResult Read<TResult>(IShapeReader<TResult> reader);
}

public closed record FieldValue<T> where T : notnull {
    public sealed record Uniform(T Value) : FieldValue<T>;
    public sealed record Mixed(Seq<T> Samples, Option<T> Reference) : FieldValue<T> {
        public Option<(double Low, double High)> Range
            => Samples.Choose(Domain<T>.Number).Filter(double.IsFinite)
                .Fold((Low: double.PositiveInfinity, High: double.NegativeInfinity),
                    static (ends, value) => (double.Min(ends.Low, value), double.Max(ends.High, value))) switch {
                        (double.PositiveInfinity, _) => None,
                        var ends => Some(ends),
                    };
    }

    public sealed record Absent : FieldValue<T>;
}

public sealed record Bound<T>(Key Key, string Name, Option<T> Value, Func<Edit<T>, IO<Unit>> Edited) : Bound(Key, Name) where T : notnull {
    public Domain<T> Domain { get; init; } = new Domain<T>.Any();
    public Option<T> Default { get; init; }
    internal Option<T> Reference { get; init; }
    internal Seq<T> Samples { get; init; }
    internal Option<IO<Unit>> Restored { get; init; }

    public FieldValue<T> ValueState
        => Mixed ? new FieldValue<T>.Mixed(Samples, Reference)
            : Value.Match<FieldValue<T>>(Some: static value => new FieldValue<T>.Uniform(value), None: static () => new FieldValue<T>.Absent());

    public override bool Changed => Default.Exists(rest => Some(rest) != Value);

    internal override bool IsConfigured => Changed || Value.Exists(static value => value is IOptional { IsSome: true });

    public override Option<string> Text => Value.Map(value => Domain.Written(Format, value));

    public override IO<Unit> Reset => Restored.IfNone(() => Default.Map(rest => Write(EditPhase.Commit, rest)).IfNone(unitIO));

    public override IO<Unit> Stepped(int steps, Gear gear)
        => steps is 0 || !Settable || Domain is not Domain<T>.Measured
            ? unitIO
            : Edited(new Edit<T>(EditPhase.Step, value => Domain.Nudged(value, steps, gear).IfNone(() => value)));

    public IO<Unit> Write(EditPhase phase, T value) => Edited(Edit.To(phase, value));

    public Bound<TInner> Focused<TInner>(Func<T, Option<TInner>> read, Func<T, TInner, Fin<T>> write) where TInner : notnull
        => new(Key, Name, Value.Bind(read), edit => Edited(edit.In(read, write))) {
            Help = Help,
            Settable = Settable,
            Mixed = Mixed,
            Refused = Refused,
            DisplayFormat = DisplayFormat,
            CoordinateScale = CoordinateScale,
            Default = Default.Bind(read),
            Reference = Reference.Bind(read),
            Samples = Samples.Choose(read),
        };

    public Bound<T> Above(Bound<T> low) => Scaled(scale => low.Value.Bind(Domain<T>.Number).Map(end => scale.Above(end)).IfNone(scale));

    public Bound<T> Below(Bound<T> high) => Scaled(scale => high.Value.Bind(Domain<T>.Number).Map(end => scale.Below(end)).IfNone(scale));

    public Bound<T> Within(double low, double high) => Scaled(scale => scale.Within(low, high));

    private Bound<T> Scaled(Func<Scale, Scale> change)
        => this with {
            Domain = new Domain<T>.Measured(change(Domain switch {
                Domain<T>.Measured { Scale: var scale } => scale,
                Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File => Scale.Free,
            })),
        };

    public override Bound<T> Rescaled(double factor)
        => Domain.Times(factor).Map(times => Focused(value => Domain<T>.Multiplied(value, times).ToOption(), (_, value) => Domain<T>.Multiplied(value, 1d / times)) with {
            Domain = Domain.Rescaled(times),
            CoordinateScale = CoordinateScale * factor,
            Restored = Restored,
        }).IfNone(this);

    public Bound<T> InBaseCoordinates() => Rescaled(1d / CoordinateScale);

    public override TResult Read<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();

    public bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] Bound<T>? other)
        => other is not null && base.Equals(other) && Value == other.Value && Default == other.Default && Domain == other.Domain
            && Reference == other.Reference && Samples == other.Samples;

    public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Value, Default, Domain, Reference, Samples);
}
