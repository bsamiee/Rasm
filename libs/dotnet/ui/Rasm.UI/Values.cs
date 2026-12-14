using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using Rasm.UI.Motion;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>(SkipIComparable = true)]
public sealed partial class PhysicalAxis {
    public static readonly PhysicalAxis Horizontal = new(0);
    public static readonly PhysicalAxis Vertical = new(1);

    public PhysicalAxis Cross => Map(horizontal: Vertical, vertical: Horizontal);

    public float Of(Vector2 value) => value[Key];

    public float Of(SKSize size) => Of(size.ToPoint());

    public Vector2 With(Vector2 value, float along) => value.WithElement(Key, along);

    public SKRect Spanned(SKRect frame, float start, float extent) => SKRect.Create(With(frame.Location, start), new SKSize(With(frame.Size.ToPoint(), extent)));

    internal float End(SKRect rect) => Of(new SKPoint(rect.Right, rect.Bottom));
}

[ValueObject<float>(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(MinValue))]
public readonly partial struct Fraction : IInterpolated<Fraction> {
    public static Fraction Half { get; } = new(0.5f);
    public static Fraction MaxValue { get; } = new(1f);

    public Fraction Complement => new(1f - _value);

    public Fraction Midpoint(Fraction other) => new((_value + other._value) / 2f);

    public Option<Fraction> Toward(Fraction to, float progress) => Validated(float.Clamp(float.Lerp(_value, to._value, progress), 0f, 1f)).ToOption();

    public float Distance(Fraction to) => MathF.Abs(to._value - _value);

    public static Seq<Fraction> Partition(int count) => count > 0 ? toSeq(Range(0, count)).Map(index => new Fraction(index / float.Max(count - 1, 1))) : [];

    public static Fin<Fraction> Validated(float value) => Fault.Unless(value is >= 0f and <= 1f, UIReason.Range, value).Map(_ => new Fraction(value));
}

[ValueObject<float>(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal)]
public sealed partial class Factor {
    public static Factor Unit { get; } = new(1f);

    public static Fin<Factor> Validated(float value) => Fault.Unless(float.IsFinite(value) && value > 0f, UIReason.Range, value).Map(_ => new Factor(value));
}

public readonly record struct UnitPoint(Fraction X, Fraction Y) {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);

    public float Of(PhysicalAxis along) => along.Of(new Vector2((float)X, (float)Y));
}

[ComplexValueObject(SkipFactoryMethods = true, AllowDefaultStructs = true)]
public readonly partial struct Limits {
    public static Limits Open { get; } = new(0f, float.PositiveInfinity);

    public float Min { get; }
    public float Max { get; }

    public float Clamped(float value) => float.Clamp(value, Min, Max);

    public static Fin<Limits> Validated(float min, float max) => Fault.Unless(float.IsFinite(min) && min >= 0f && max >= min, UIReason.Order, (min, max)).Map(_ => new Limits(min, max));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Values {
    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }

    extension<T>(Seq<T> items) {
        internal IEnumerable<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join)
            => items.AsEnumerable().Zip(SuperEnumerable.Scan(items.AsEnumerable(), seed, step), join);
    }

    extension(TextInfo text) {
        internal string Listed(Seq<string> items) => string.Join($"{text.ListSeparator} ", items);
    }

    extension(SKMatrix matrix) {
        internal Option<SKMatrix> Inverse => matrix.TryInvert(out SKMatrix inverted) ? Some(inverted) : None;
    }

    extension(Seq<Key> path) {
        internal Option<int> Position(Key key) => Some(path.IndexOf(key)).Filter(static index => index >= 0);
    }
}
