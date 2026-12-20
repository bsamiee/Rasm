namespace Rasm.Geometry.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record ScalarField {
    // --- [LEAVES]

    public sealed record HalfSpace : ScalarField {
        private HalfSpace(Vector3D<double> origin, Vector3D<double> normal) => (Origin, Normal) = (origin, normal);
        public Vector3D<double> Origin { get; }
        public new Vector3D<double> Normal { get; }
        public override double Distance(Vector3D<double> point) => (point / 2d - Origin / 2d).Dot(Normal) * 2d;
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Normal;

        [MethodShape]
        public static Fin<HalfSpace> Validated(Vector3D<double> origin, Vector3D<double> normal)
            => (guard<Error>(origin.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(origin)).ToFin(),
                guard<Error>(normal.IsFinite && normal.IsNonZero, () => new GeometryReason.Degenerate<Vector3D<double>>(normal)).ToFin())
                .Apply((_, _) => new HalfSpace(origin, normal.Unit)).As();
    }

    public sealed record Ball : ScalarField {
        private Ball(Vector3D<double> center, double radius) => (Center, Radius) = (center, radius);
        public Vector3D<double> Center { get; }
        public double Radius { get; }
        public override double Distance(Vector3D<double> point) => (point - Center).Norm - Radius;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            Vector3D<double> offset = point - Center;
            return offset.Norm is > 0d and < double.PositiveInfinity and var length ? offset / length : default;
        }

        internal override double Steepness => 1d;

        public override Option<Bounds> BoundsAt(double level) {
            double reach = Radius + double.Max(level, 0d);
            Vector3D<double> margin = new(reach, reach, reach);
            return Fields.Bounds.Validated(Center - margin, Center + margin).ToOption();
        }

        [MethodShape]
        public static Fin<Ball> Validated(Vector3D<double> center, double radius)
            => (guard<Error>(center.IsFinite,
                () => new GeometryReason.Range<Vector3D<double>>(center)).ToFin(),
                guard<Error>(double.IsFinite(radius) && radius > 0d, () => new GeometryReason.Range<double>(radius)).ToFin())
                .Apply((_, _) => new Ball(center, radius)).As();
    }

    public sealed record Box(Bounds Extent) : ScalarField {
        public override double Distance(Vector3D<double> point) => Extent.SignedDistance(point);

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            static double AxisSign(double coord, double max, double outside)
                => outside > 0d ? coord > max ? outside : -outside : 0d;

            Vector3D<double> reach = Extent.Reach(point);
            Vector3D<double> outside = reach.Upper(default);
            Vector3D<double> exterior = new(
                AxisSign(point.X, Extent.Max.X, outside.X),
                AxisSign(point.Y, Extent.Max.Y, outside.Y),
                AxisSign(point.Z, Extent.Max.Z, outside.Z));
            Vector3D<double> center = Extent.Center;
            return exterior.Norm switch {
                > 0d and < double.PositiveInfinity and var length => exterior / length,
                _ => (reach.X >= reach.Y && reach.X >= reach.Z, reach.Y >= reach.Z) switch {
                    (true, _) => new(point.X >= center.X ? 1d : -1d, 0d, 0d),
                    (false, true) => new(0d, point.Y >= center.Y ? 1d : -1d, 0d),
                    (false, false) => new(0d, 0d, point.Z >= center.Z ? 1d : -1d),
                },
            };
        }

        internal override double Steepness => 1d;
        public override Option<Bounds> BoundsAt(double level) => Extent.Inflated(double.Max(level, 0d)).ToOption();
    }

    public sealed record Capsule : ScalarField {
        private readonly Vector3D<double> _segment;
        private readonly double _lengthSquared;

        private Capsule(Vector3D<double> start, Vector3D<double> end, double radius) {
            (Start, End, Radius) = (start, end, radius);
            _segment = end - start;
            _lengthSquared = _segment.Dot(in _segment);
        }

        public Vector3D<double> Start { get; }
        public Vector3D<double> End { get; }
        public double Radius { get; }
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) => OffsetFromAxis(point).Norm - Radius;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            Vector3D<double> offset = OffsetFromAxis(point);
            return offset.Norm is > 0d and < double.PositiveInfinity and var length ? offset / length : default;
        }

        private Vector3D<double> OffsetFromAxis(Vector3D<double> point)
            => _lengthSquared is > 0d and < double.PositiveInfinity
                ? point - (Start + double.Clamp((point - Start).Dot(in _segment) / _lengthSquared, 0d, 1d) * _segment)
                : point - Start;

        public override Option<Bounds> BoundsAt(double level)
            => Fields.Bounds.Of(Start.Lower(End), Start.Upper(End)).Inflated(Radius + double.Max(level, 0d)).ToOption();

        [MethodShape]
        public static Fin<Capsule> Validated(Vector3D<double> start, Vector3D<double> end, double radius)
            => (guard<Error>(start.IsFinite && end.IsFinite, () => new GeometryReason.Range<(Vector3D<double>, Vector3D<double>)>((start, end))).ToFin(),
                guard<Error>(radius is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(radius)).ToFin())
                .Apply((_, _) => new Capsule(start, end, radius)).As();
    }

    public sealed record Cylinder : ScalarField {
        private Cylinder(Vector3D<double> basePoint, Vector3D<double> axis, double height, double radius)
            => (Base, Axis, Height, Radius) = (basePoint, axis, height, radius);

        public Vector3D<double> Base { get; }
        public Vector3D<double> Axis { get; }
        public double Height { get; }
        public double Radius { get; }
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            (_, double radial, double axial, _) = SectionAt(point - Base);
            return double.Hypot(double.Max(radial, 0d), double.Max(axial, 0d)) + double.Min(double.Max(radial, axial), 0d);
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (Vector3D<double> offset, double radial, double axial, Vector3D<double> normal) = SectionAt(point - Base);
            Vector3D<double> radialDirection = offset.IsNonZero ? offset.Unit : default;
            return (radial > 0d && axial > 0d, radial >= axial) switch {
                (true, _) => (radial * radialDirection + axial * normal).Unit,
                (false, true) => radialDirection,
                (false, false) => normal,
            };
        }

        private (Vector3D<double> Offset, double Radial, double Axial, Vector3D<double> Normal) SectionAt(Vector3D<double> delta) {
            (Vector3D<double> radial, double axial) = AxialOffset(delta, Axis);
            return (radial, radial.Norm - Radius, double.Max(-axial, axial - Height), axial > Height / 2d ? Axis : -Axis);
        }

        public override Option<Bounds> BoundsAt(double level)
            => SweepBounds(Base, Base + Height * Axis, Axis, Radius, double.Max(level, 0d));

        [MethodShape]
        public static Fin<Cylinder> Validated(Vector3D<double> basePoint, Vector3D<double> axis, double height, double radius)
            => (guard<Error>(basePoint.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(basePoint)).ToFin(),
                guard<Error>(axis.IsFinite && axis.IsNonZero, () => new GeometryReason.Degenerate<Vector3D<double>>(axis)).ToFin(),
                guard<Error>(height is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(height)).ToFin(),
                guard<Error>(radius is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(radius)).ToFin())
                .Apply((_, _, _, _) => new Cylinder(basePoint, axis.Unit, height, radius)).As();
    }

    public sealed record Torus : ScalarField {
        private Torus(Vector3D<double> center, Vector3D<double> axis, double major, double minor)
            => (Center, Axis, Major, Minor) = (center, axis, major, minor);

        public Vector3D<double> Center { get; }
        public Vector3D<double> Axis { get; }
        public double Major { get; }
        public double Minor { get; }
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            (Vector3D<double> radial, double axial) = AxialOffset(point - Center, Axis);
            return double.Hypot(radial.Norm - Major, axial) - Minor;
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (Vector3D<double> radial, double axial) = AxialOffset(point - Center, Axis);
            Vector3D<double> offset = (radial.IsNonZero ? (radial.Norm - Major) * radial.Unit : default) + axial * Axis;
            return offset.Norm is > 0d and < double.PositiveInfinity and var length ? offset / length : default;
        }

        public override Option<Bounds> BoundsAt(double level)
            => SweepBounds(Center, Center, Axis, Major, Minor + double.Max(level, 0d));

        [MethodShape]
        public static Fin<Torus> Validated(Vector3D<double> center, Vector3D<double> axis, double major, double minor)
            => (guard<Error>(center.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(center)).ToFin(),
                guard<Error>(axis.IsFinite && axis.IsNonZero, () => new GeometryReason.Degenerate<Vector3D<double>>(axis)).ToFin(),
                guard<Error>(major is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(major)).ToFin(),
                guard<Error>(minor is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(minor)).ToFin())
                .Apply((_, _, _, _) => new Torus(center, axis.Unit, major, minor)).As();
    }

    private static (Vector3D<double> Radial, double Axial) AxialOffset(Vector3D<double> delta, Vector3D<double> axis) {
        double along = delta.Dot(in axis);
        return (delta - along * axis, along);
    }

    private static Option<Bounds> SweepBounds(Vector3D<double> start, Vector3D<double> end, Vector3D<double> axis, double radius, double expansion) {
        static double Reach(double component) => double.Sqrt(double.Max(0d, double.FusedMultiplyAdd(-component, component, 1d)));
        Vector3D<double> disk = radius * new Vector3D<double>(Reach(axis.X), Reach(axis.Y), Reach(axis.Z));
        return Fields.Bounds.Validated(start.Lower(end) - disk, start.Upper(end) + disk).ToOption()
            .Bind(box => box.Inflated(expansion).ToOption());
    }
}
