using System.Diagnostics.CodeAnalysis;

namespace Rasm.Geometry.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record ScalarField {
    // --- [COMBINATORS]

    public sealed record Complement(ScalarField Field) : ScalarField {
        internal override double Lipschitz => Field.Lipschitz;
        public override double Distance(Vector3D<double> point) => -Field.Distance(point);
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => -Field.Gradient(point, step);
    }

    public sealed record Combined : ScalarField {
        private readonly Option<FieldTree> _tree;
        private readonly Seq<ScalarField> _scanned;

        public Combined(Seq<ScalarField> operands, Combination combination) {
            (Operands, Combination) = (operands.Strict(), combination);
            (_scanned, Seq<(ScalarField Field, Bounds Extent)> leaves) = combination == Combination.Union
                ? Operands.Fold((Scan: Seq<ScalarField>(), Leaves: Seq<(ScalarField, Bounds)>()), static (parts, field) =>
                    field.Bounds.Filter(_ => field.Steepness > 0d).Match(
                        Some: extent => (parts.Scan, parts.Leaves.Add((field, extent))),
                        None: () => (parts.Scan.Add(field), parts.Leaves)))
                : (Operands, Seq<(ScalarField, Bounds)>());
            _tree = leaves.IsEmpty ? None : Some(FieldTree.Build(leaves));
            Steepness = combination == Combination.Union
                ? _scanned.IsEmpty ? _tree.Match(Some: static tree => tree.Steepness, None: static () => 0d) : 0d
                : Operands.IsEmpty ? 0d : Operands.Map(static operand => operand.Steepness).Min(double.PositiveInfinity) / double.Sqrt(3d);
            Lipschitz = Operands.IsEmpty ? 0d : Operands.Map(static operand => operand.Lipschitz).Max(0d);
        }

        public Seq<ScalarField> Operands { get; }
        public Combination Combination { get; }
        internal override double Steepness { get; }
        internal override double Lipschitz { get; }

        public bool Equals([NotNullWhen(true)] Combined? other) => other is not null && Combination == other.Combination && Operands == other.Operands;

        public override int GetHashCode() => HashCode.Combine(Operands, Combination);

        public override Option<Bounds> BoundsAt(double level) => Combination.Bounded(Operands.Map(operand => operand.BoundsAt(level)));

        public override double Distance(Vector3D<double> point) => Measure(point, identify: false).Distance;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => Measure(point, identify: true).Field.Map(field => field.Gradient(point, step)).IfNone(static () => default);

        private (double Distance, Option<ScalarField> Field) Measure(Vector3D<double> point, bool identify) {
            (double Distance, Option<ScalarField> Field) scanned = _scanned.Fold((Distance: Combination.Identity, Field: Option<ScalarField>.None), (held, field) => {
                double value = field.Distance(point);
                double met = Combination.Meet(held.Distance, value);
                return (met, identify && (held.Field.IsNone || (met == value && met != held.Distance)) ? Some(field) : held.Field);
            });
            return _tree.Match(Some: tree => tree.Nearest(point, scanned, identify), None: () => scanned);
        }
    }

    public sealed record Difference(ScalarField Body, ScalarField Cutter) : ScalarField {
        internal override double Steepness => Body.Steepness;
        internal override double Lipschitz => double.Max(Body.Lipschitz, Cutter.Lipschitz);
        public override double Distance(Vector3D<double> point) => double.Max(Body.Distance(point), -Cutter.Distance(point));

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => Body.Distance(point) >= -Cutter.Distance(point) ? Body.Gradient(point, step) : -Cutter.Gradient(point, step);

        public override Option<Bounds> BoundsAt(double level) => Body.BoundsAt(level);
    }

    public sealed record Blend : ScalarField {
        private Blend(ScalarField a, ScalarField b, double radius, Combination combination) => (A, B, Radius, Combination) = (a, b, radius, combination);
        public ScalarField A { get; }
        public ScalarField B { get; }
        public double Radius { get; }
        public Combination Combination { get; }

        internal override double Steepness
            => Combination == Combination.Union
                ? double.Min(A.Steepness, B.Steepness)
                : double.Min(A.Steepness, B.Steepness) / double.Sqrt(3d);

        internal override double Lipschitz => double.Max(A.Lipschitz, B.Lipschitz);

        public override double Distance(Vector3D<double> point) {
            (double a, double b) = (A.Distance(point), B.Distance(point));
            double overlap = a == b ? Radius : double.Max(Radius - double.Abs(a - b), 0d);
            return double.FusedMultiplyAdd(overlap, (Combination == Combination.Union ? -0.25d : 0.25d) * (overlap / Radius), Combination.Meet(a, b));
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (double a, double b) = (A.Distance(point), B.Distance(point));
            double weight = a == b ? 0.5d : double.Clamp(0.5d + (Combination == Combination.Union ? 0.5d : -0.5d) * (b - a) / Radius, 0d, 1d);
            return weight switch {
                1d => A.Gradient(point, step),
                0d => B.Gradient(point, step),
                _ => weight * A.Gradient(point, step) + (1d - weight) * B.Gradient(point, step),
            };
        }

        public override Option<Bounds> BoundsAt(double level)
            => Combination == Combination.Union
                ? Combination.Union.Bounded([A.BoundsAt(level + Radius / 4d), B.BoundsAt(level + Radius / 4d)])
                : Combination.Intersection.Bounded([A.BoundsAt(level), B.BoundsAt(level)]);

        [MethodShape]
        public static Fin<Blend> Validated(ScalarField a, ScalarField b, double radius, Option<Combination> combination = default)
            => guard<Error>(double.IsFinite(radius) && radius > 0d, () => new GeometryReason.Range<double>(radius)).ToFin()
                .Map(_ => new Blend(a, b, radius, combination.IfNone(Combination.Union)));
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        internal override double Steepness => Amount is Uniform ? Field.Steepness : 0d;
        internal override double Lipschitz => Field.Lipschitz + Amount.Lipschitz;
        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Field.Gradient(point, step) - Amount.Gradient(point, step);
        public override Option<Bounds> BoundsAt(double level) => Amount is Uniform amount ? Field.BoundsAt(level + amount.Value) : None;
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        internal override double Steepness => Thickness is Uniform { Value: >= 0d } ? Field.Steepness : 0d;
        internal override double Lipschitz => Field.Lipschitz + 0.5d * Thickness.Lipschitz;
        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - Thickness.Distance(point) / 2d;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => (Field.Distance(point) >= 0d ? Field.Gradient(point, step) : -Field.Gradient(point, step)) - 0.5d * Thickness.Gradient(point, step);

        public override Option<Bounds> BoundsAt(double level) => Thickness is Uniform thickness ? Field.BoundsAt(level + thickness.Value / 2d) : None;
    }

    public sealed record Moved : ScalarField {
        private readonly AffineMap _inverse;
        private readonly double _scale;

        private Moved(ScalarField field, AffineMap map, (double Minimum, double Mean, double Maximum) stretch)
            => (Field, Map, Steepness, Lipschitz, _scale, _inverse) = (
                field, map, field.Steepness * (stretch.Mean / stretch.Maximum),
                field.Lipschitz * (stretch.Mean / stretch.Minimum), stretch.Mean, map.Inverse());

        public ScalarField Field { get; }
        public AffineMap Map { get; }
        internal override double Steepness { get; }
        internal override double Lipschitz { get; }
        public override double Distance(Vector3D<double> point) => _scale * Field.Distance(_inverse.Apply(point));

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => _scale * Map.ApplyNormal(Field.Gradient(_inverse.Apply(point), step / _scale));

        public override Option<Bounds> BoundsAt(double level) => Field.BoundsAt(level / _scale).Bind(bounds => bounds.Transformed(Map).ToOption());

        public static Fin<Moved> Of(ScalarField field, AffineMap map, double tolerance)
            => map.Stretch(tolerance).ToFin(new GeometryReason.Distortion(map, tolerance)).Map(stretch => new Moved(field, map, stretch));
    }
}
