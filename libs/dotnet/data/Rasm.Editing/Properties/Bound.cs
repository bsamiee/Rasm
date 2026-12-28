using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Bound(Key Key, string Name) {
    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    public Option<string> Help { get; init; }
    public bool Settable { get; init; }
    public bool Mixed { get; init; }
    public Option<Error> Refused { get; init; }
    public QuantityFormat Format { get => Formatted(s_invariant); init => DisplayFormat = Some(value); }
    internal Option<QuantityFormat> DisplayFormat { get; init; }
    internal double CoordinateScale { get; init; } = 1d;

    public QuantityFormat Formatted(QuantityFormat fallback) => DisplayFormat.IfNone(fallback).Rescaled(CoordinateScale);

    public abstract bool Changed { get; }

    public abstract bool IsConfigured { get; }

    public abstract Option<string> Text { get; }

    public abstract IO<Unit> Reset { get; }

    public abstract Seq<Command<Unit>> Commands { get; }

    public static Bound<T> ReadOnly<T>(Key key, string name, T value) where T : notnull
        => Reading(key, name, Some(value));

    public static Bound<T> Reading<T>(Key key, string name, Option<T> value) where T : notnull
        => new(key, name, value, _ => IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, key)));

    public static Bound<T> OnCommit<T>(Key key, string name, T value, Func<T, IO<Unit>> write) where T : notnull
        => new(key, name, Some(value), edit => when(edit.Phase == EditPhase.Commit, IO.lift(() => edit.Change(value)).Bind(write)).As()) {
            Settable = true,
        };

    public abstract IO<Unit> Stepped(int steps, StepSize size);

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
    public Func<Edit<T>, IO<Unit>> Edited {
        get;
        init => (field, Staging) = (value, None);
    } = Edited;

    internal Option<Func<Edit<T>, StagedEdit>> Staging { get; init; }
    public Domain<T> Domain { get; init; } = new Domain<T>.Any();
    public Option<T> Default { get; init; }
    public Seq<(string Name, T Value)> Presets { get; init; }
    public Seq<Command<Unit>> Actions { get; init; }
    internal Seq<Option<T>> Observed { get; init; }
    public Option<T> Reference => Observed.Choose(static value => value).Head;
    public Option<IO<Unit>> Restored { get; init; }

    public FieldValue<T> ValueState
        => Mixed ? new FieldValue<T>.Mixed(Observed.Choose(static value => value), Reference)
            : Value.Match<FieldValue<T>>(Some: static value => new FieldValue<T>.Uniform(value), None: static () => new FieldValue<T>.Absent());

    public override bool Changed => Default.Exists(rest => Some(rest) != Value);

    public override bool IsConfigured => Changed || Value.Exists(static value => value is IOptional { IsSome: true });

    public override Option<string> Text => Value.Map(value => Domain.Written(Format, value));

    public override IO<Unit> Reset => Restored.IfNone(() => Default.Map(rest => Write(EditPhase.Commit, rest)).IfNone(unitIO));

    public override Seq<Command<Unit>> Commands {
        get {
            return [
                .. Settable && Changed ? [Offered(nameof(Reset), Messages.Of(typeof(Bound).Assembly).Write(Format.Culture, nameof(Reset)), Reset)] : Seq<Command<Unit>>(),
                .. Settable ? (Domain.Marked(Value).Map(static held => (Name: held.Mark.Title, held.Value)) + Presets)
                    .Map(preset => Offered($"Preset:{preset.Name}", preset.Name, Write(EditPhase.Commit, preset.Value))) : [],
                .. Actions,
            ];

            Command<Unit> Offered(string key, string name, IO<Unit> run) => Row.Run<Unit>(name, _ => run) with { Key = new Key.Named(key).Under(Key) };
        }
    }

    public override IO<Unit> Stepped(int steps, StepSize size)
        => steps is 0 || !Settable || Domain is not Domain<T>.Measured
            ? unitIO
            : Edited(new Edit<T>(EditPhase.Step, value => Domain.Nudged(value, steps, size).IfNone(() => value)));

    public IO<Unit> Write(EditPhase phase, T value) => Edited(Edit.To(phase, value));

    public Fin<StagedEdit> Prepared(T value)
        => (Settable ? Staging : None).Map(stage => stage(Edit.To(EditPhase.Commit, value))).ToFin(Fault.Of(EditingReason.ReadOnly, Key));

    public Bound<TInner> Focused<TInner>(
        Func<T, Option<TInner>> read,
        Func<T, TInner, Fin<T>> write,
        Option<Domain<TInner>> domain = default,
        Option<IO<Unit>> restored = default) where TInner : notnull {
        Seq<Option<TInner>> observed = Observed.Map(value => value.Bind(read)).Strict();
        Option<TInner> first = observed.Head.Bind(static value => value);
        bool mixed = observed.IsEmpty ? Mixed : observed.Tail.Exists(value => value != first);
        Option<TInner> projected = Value.Bind(read);
        Edit<T> Lifted(Edit<TInner> edit) => edit.In(read, write);
        return new(Key, Name, mixed ? projected : projected || first, edit => Edited(Lifted(edit))) {
            Staging = Staging.Map<Func<Edit<TInner>, StagedEdit>>(stage => edit => stage(Lifted(edit))),
            Help = Help,
            Settable = Settable,
            Mixed = mixed,
            Refused = Refused,
            DisplayFormat = DisplayFormat,
            CoordinateScale = CoordinateScale,
            Domain = domain.IfNone(static () => new Domain<TInner>.Any()),
            Default = Default.Bind(read),
            Observed = mixed ? observed : [],
            Restored = restored,
        };
    }

    public Bound<TOther> Mapped<TOther>(Func<T, TOther> read, Func<TOther, Fin<T>> write, Option<Domain<TOther>> domain = default) where TOther : notnull {
        Edit<T> Lifted(Edit<TOther> edit)
            => edit.In<T>(current => Some(read(current)), (_, next) => write(next)) with { Value = edit.Value.Bind(value => write(value).ToOption()), Replaces = edit.Replaces };

        return Focused(value => Some(read(value)), (_, next) => write(next), domain, Restored) with {
            Edited = edit => Edited(Lifted(edit)),
            Staging = Staging.Map<Func<Edit<TOther>, StagedEdit>>(stage => edit => stage(Lifted(edit))),
            Presets = Presets.Map(preset => (preset.Name, read(preset.Value))),
            Actions = Actions,
        };
    }

    public Bound<T> Above(Bound<T> low) => Scaled(scale => low.Value.Bind(Domain<T>.Number).Map(end => scale.Above(end)).IfNone(scale));

    public Bound<T> Below(Bound<T> high) => Scaled(scale => high.Value.Bind(Domain<T>.Number).Map(end => scale.Below(end)).IfNone(scale));

    public Bound<T> Within(double low, double high) => Scaled(scale => scale.Within(low, high));

    private Bound<T> Scaled(Func<Scale, Scale> change)
        => this with { Domain = new Domain<T>.Measured(change(Domain.Measure.IfNone(Scale.Free))) { Drivers = Domain.Drivers } };

    public override Bound<T> Rescaled(double factor)
        => (CoordinateScale * factor) is > 0d and < double.PositiveInfinity and var scale && double.IsFinite(1d / scale)
            ? Domain.Times(factor).Map(times => Focused(
                value => Domain<T>.Multiplied(value, times).ToOption(),
                (_, value) => Domain<T>.Multiplied(value, 1d / times),
                domain: Some(Domain.Rescaled(times)),
                restored: Restored) with {
                CoordinateScale = scale,
                Presets = Presets.Choose(preset => Domain<T>.Multiplied(preset.Value, times).ToOption().Map(value => (preset.Name, value))),
                Actions = Actions,
            }).IfNone(this)
            : this;

    public Bound<T> InBaseCoordinates() => CoordinateScale is 1d ? this : Rescaled(1d / CoordinateScale) with { CoordinateScale = 1d };

    public Fin<T> FromBaseCoordinates(T value)
        => Domain.Times(CoordinateScale).Map(times => Domain<T>.Multiplied(value, times)).IfNone(() => value);

    public Option<Measurement<T>> Measured(Option<QuantityFormat> fallback = default)
        => Numbers.Of<T>().Map(numbers => new Measurement<T>(this, numbers, fallback.Map(Formatted).IfNone(() => Format)));

    public override TResult Read<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();

    public bool Equals([NotNullWhen(true)] Bound<T>? other)
        => other is not null && base.Equals(other) && Value == other.Value && Default == other.Default && Domain == other.Domain
            && Observed == other.Observed;

    public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Value, Default, Domain, Observed);
}
