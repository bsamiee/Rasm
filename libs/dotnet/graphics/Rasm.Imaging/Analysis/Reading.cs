using System.ComponentModel;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A value to read from pictures, with every measurement it takes. Readings combine into one, which a renderer takes in one pass")]
public sealed record Reading<T> : K<Reading, T> {
    private readonly Func<Func<Picture.Measured, Option<object>>, Fin<T>> _value;

    internal Reading(Seq<Picture.Measured> measured, Func<Func<Picture.Measured, Option<object>>, Fin<T>> value) => (Measured, _value) = (measured, value);

    public Seq<Picture.Measured> Measured { get; }

    public Reading<TResult> Map<TResult>(Func<T, TResult> map) => new(Measured, found => _value(found).Map(map));

    [Description("The value, from what a renderer found for each measurement")]
    public Fin<T> From(Func<Picture.Measured, Option<object>> found) => _value(found);
}

public sealed class Reading : Applicative<Reading> {
    public static K<Reading, TValue> Pure<TValue>(TValue value) => new Reading<TValue>([], _ => value);

    public static K<Reading, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Reading, TSource> ma) => ma.As().Map(f);

    public static K<Reading, TResult> Apply<TSource, TResult>(K<Reading, Func<TSource, TResult>> mf, K<Reading, TSource> ma) {
        Reading<Func<TSource, TResult>> left = mf.As();
        Reading<TSource> right = ma.As();
        return new Reading<TResult>((left.Measured + right.Measured).Distinct(),
            found => (left.From(found), right.From(found)).Apply(static (map, value) => map(value)).As());
    }

    public static K<Reading, TResult> Apply<TSource, TResult>(K<Reading, Func<TSource, TResult>> mf, Memo<Reading, TSource> ma) => Apply(mf, ma.Value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readings {
    extension<T>(K<Reading, T> reading) {
        public Reading<T> As() => (Reading<T>)reading;
    }
}
