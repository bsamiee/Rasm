using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record AnalyticCurve {
    public sealed record Harmonic : AnalyticCurve {
        private readonly Vector3D<double> _constant;
        private readonly Seq<(Vector3D<double> Cosine, Vector3D<double> Sine)> _dense;

        private Harmonic(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms, long divisor)
            : base(Seq(0d, double.Tau / divisor)) {
            Terms = terms;
            _constant = terms.Find(static term => term.Frequency is 0).Map(static term => term.Cosine).IfNone(default(Vector3D<double>));
            Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> moving = terms.Filter(static term => term.Frequency > 0).Strict();
            int peak = moving.IsEmpty ? 0 : moving.Max(static term => term.Frequency);
            HashMap<int, (Vector3D<double> Cosine, Vector3D<double> Sine)> byFrequency = peak >= 2 && peak <= 2 * moving.Count && peak <= 65_536
                ? toHashMap(moving.Map(static term => (term.Frequency, (term.Cosine, term.Sine))))
                : HashMap<int, (Vector3D<double>, Vector3D<double>)>();
            _dense = byFrequency.IsEmpty
                ? []
                : toSeq(Enumerable.Range(0, peak).Select(offset =>
                    byFrequency.Find(peak - offset).IfNone((default(Vector3D<double>), default(Vector3D<double>))))).Strict();
        }

        public Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> Terms { get; }

        public override Vector3D<double> At(double t) {
            static Vector3D<double> EvalDense(Vector3D<double> constant, Seq<(Vector3D<double> Cosine, Vector3D<double> Sine)> dense, double angle) {
                (double halfSin, double halfCos) = double.SinCos(angle / 2d);
                double sign = double.Abs(halfCos) >= double.Abs(halfSin) ? 1d : -1d;
                double lambda = sign > 0d ? -4d * halfSin * halfSin : 4d * halfCos * halfCos;
                (_, _, Vector3D<double> dc, Vector3D<double> uc, _, Vector3D<double> us) = dense.Fold(
                    (Sign: sign, Lambda: lambda, DC: default(Vector3D<double>), UC: default(Vector3D<double>), DS: default(Vector3D<double>), US: default(Vector3D<double>)),
                    static (acc, coeff) => {
                        Vector3D<double> nextDc = coeff.Cosine + acc.Sign * acc.DC + acc.Lambda * acc.UC;
                        Vector3D<double> nextDs = coeff.Sine + acc.Sign * acc.DS + acc.Lambda * acc.US;
                        return (acc.Sign, acc.Lambda, nextDc, nextDc + acc.Sign * acc.UC, nextDs, nextDs + acc.Sign * acc.US);
                    });
                return constant + sign * dc + lambda * 0.5d * uc + 2d * halfSin * halfCos * us;
            }

            return _dense.IsEmpty ? Series(t, 0) : EvalDense(_constant, _dense, t);
        }

        public override Vector3D<double> Derivative(double t) => Series(t, 1);

        public override Vector3D<double> SecondDerivative(double t) => Series(t, 2);

        private Vector3D<double> Series(double t, int order)
            => Terms.Fold((At: t, Order: order, Total: default(Vector3D<double>)), static (state, term) => {
                (double sin, double cos) = double.SinCos(term.Frequency * state.At);
                Vector3D<double> value = state.Order switch {
                    1 => term.Frequency * (cos * term.Sine - sin * term.Cosine),
                    2 => -(double)term.Frequency * term.Frequency * (cos * term.Cosine + sin * term.Sine),
                    _ => cos * term.Cosine + sin * term.Sine,
                };
                return (state.At, state.Order, state.Total + value);
            }).Total;

        [MethodShape]
        public static Fin<Harmonic> Validated(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms)
            => from valid in terms.Map(static (term, index) =>
                   guard<Error>(term.Frequency >= 0 && term.Cosine.IsFinite && term.Sine.IsFinite,
                       () => new GeometryReason.Range<(int, Vector3D<double>, Vector3D<double>)>(term, index)).ToFin()).Traverse(identity).As()
               let spectrum = toSeq(terms.AggregateBy(static term => term.Frequency,
                       (Cosine: default(Vector3D<double>), Sine: default(Vector3D<double>)),
                       static (sum, term) => (Cosine: sum.Cosine + term.Cosine, Sine: term.Frequency is 0 ? default : sum.Sine + term.Sine))
                   .Select(static pair => (Frequency: pair.Key, pair.Value.Cosine, pair.Value.Sine))
                   .Where(static term => term.Cosine.IsNonZero || term.Sine.IsNonZero)).Strict()
               from finite in guard<Error>(spectrum.ForAll(static term => term.Cosine.IsFinite && term.Sine.IsFinite),
                   () => new GeometryReason.Range<Seq<(int, Vector3D<double>, Vector3D<double>)>>(spectrum)).ToFin()
               let divisor = spectrum.Fold(0L, static (gcd, term) => Euclid.GreatestCommonDivisor(gcd, term.Frequency))
               from moving in guard<Error>(divisor > 0L, () => new GeometryReason.Degenerate<Seq<(int, Vector3D<double>, Vector3D<double>)>>(terms)).ToFin()
               select new Harmonic(spectrum, divisor);
    }
}
