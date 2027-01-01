using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Units;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MassSubject(GeometryBase Source) {
    [Range(0d, double.MaxValue)]
    public double Density { get; init; } = 1d;

    public Seq<Transform> Placements { get; init; }
    public Option<SubDToBrepOptions> Limit { get; init; }

    public static implicit operator MassSubject(GeometryBase source) => new(source);
}

public sealed record MassReport<T>(Seq<Seq<T>> Parts, Option<T> Total) : IDisposable where T : MassProperties {
    public void Dispose() => Calls.Disposed(Parts.Flatten() + Total.ToSeq());
}

public sealed record MassMeasure<T> where T : MassProperties {
    private readonly Func<MassMeasure<T>, Tolerances, GeometryBase, Option<IO<T>>> _compute;
    private readonly Func<IEnumerable<T>, IEnumerable<double>, T> _weighted;
    private readonly Func<Transform, bool> _supports;

    public bool FirstMoments { get; init; } = true;
    public bool SecondMoments { get; init; }
    public bool ProductMoments { get; init; }

    internal MassMeasure(Func<MassMeasure<T>, Tolerances, GeometryBase, Option<IO<T>>> compute, Func<IEnumerable<T>, IEnumerable<double>, T> weighted,
        Func<Transform, bool> supports) => (_compute, _weighted, _supports) = (compute, weighted, supports);

    public IO<MassReport<T>> Run(Conditions conditions, Seq<MassSubject> subjects)
        => (from accepted in IO.lift(Calls.Each(subjects, static (subject, index) =>
                Fault.Unless(subject.Density is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, subject.Density, index)
                    .Bind(_ => Fault.Unless(subject.Placements.ForAll(static placement => placement.IsValid), RhinoReason.Invalid, subject.Placements, index))))
            from parts in Scopes.Captured(Scopes.Transfer(subjects.Map((subject, index) => Calls.OnGeometry([subject.Source], Placed(conditions.Tolerances, subject, index)))),
                static groups => groups.Flatten().AsEnumerable())
            let weighted = subjects.Zip(parts).Filter(static row => row.First.Density > 0d).Bind(static row => row.Second.Map(part => (Part: part, row.First.Density))).Strict()
            from total in weighted.Head.Traverse(_ => Scopes.Acquired(Calls.Of(() => _weighted(
                weighted.Map(static row => row.Part), weighted.Map(static row => row.Density))))).As()
            select new MassReport<T>(parts, total)).BracketFail();

    public IO<Seq<TResult>> Measure<TResult>(Conditions conditions, Seq<GeometryBase> sources, Func<T, TResult> read)
        => Calls.Each(sources.Map((source, index) => Calls.OnGeometry([source],
            Scopes.Acquired(Placed(conditions.Tolerances, source, index)).Map(parts => read(parts[0])).Bracket())));

    private IO<Seq<T>> Placed(Tolerances tolerances, MassSubject subject, int index) {
        IO<T> Measured(GeometryBase geometry)
            => _compute(this, tolerances, geometry).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)));

        return (from source in subject.Source switch {
            Surface => BrepConversion.Scoped(subject.Source).Map(static GeometryBase (brep) => brep),
            SubD subd => subject.Limit.Match(Some: options => Scopes.Acquired(Calls.Of<GeometryBase>(() => subd.ToBrep(options))), None: () => IO.pure<GeometryBase>(subd)),
            var geometry => IO.pure(geometry),
        }
                let instances = subject.Placements.Map(xform => (Placement: xform, Reuse: xform.IsIdentity ||
                    (SecondMoments == ProductMoments && (!SecondMoments || FirstMoments) && _supports(xform)))).Strict()
                from original in instances.Find(static row => row.Reuse).Traverse(_ => Scopes.Acquired(Measured(source))).As()
                from parts in instances.IsEmpty ? Measured(source).Map(static part => Seq(part))
                    : Scopes.Transfer(instances.Map(row => original.Filter(_ => row.Reuse).Match(
                        Some: part => Scopes.Transfer(() => (T)part.Duplicate(), copy => IO.lift(() =>
                            Fault.Unless(row.Placement.IsIdentity || copy.Transform(row.Placement), RhinoReason.Declined, row.Placement, index).Map(_ => copy))),
                        None: () => Scopes.Acquired(Operations.Edited(source, Step.Transformed<GeometryBase>(row.Placement))).Bind(Measured).Bracket())))
                select parts).Bracket();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MassMeasure {
    extension(MassMeasure<PointMassProperties> measure) {
        public IO<PointMassProperties> Weighted(Seq<(Point3d Point, double Weight)> points)
            => Calls.Of(() => PointMassProperties.Compute(points.Map(static row => row.Point), points.Map(static row => row.Weight),
                measure.FirstMoments, measure.SecondMoments, measure.ProductMoments));
    }

    extension(MassProperties part) {
        public Option<(int Dimension, double Value, double Error)> Measured
            => part.HasMass ? Some((part.MassDimension, part.Mass, part.MassError)) : None;

        public Option<(Point3d Center, Vector3d Error)> CenterOfMass => part.HasCentroid ? Some((part.Centroid, part.CentroidError)) : None;

        public Option<(Vector3d Value, Vector3d Error)> FirstMoments
            => part.HasFirstMoments ? Some((part.WorldCoordinatesFirstMoments, part.WorldCoordinatesFirstMomentsError)) : None;

        public Option<(Vector3d Value, Vector3d Error)> SecondMoments(bool centroid = false)
            => !part.HasSecondMoments || (centroid && !part.HasCentroid) ? None : centroid
                ? Some((part.CentroidCoordinatesSecondMoments, part.CentroidCoordinatesSecondMomentsError))
                : Some((part.WorldCoordinatesSecondMoments, part.WorldCoordinatesSecondMomentsError));

        public Option<(Vector3d Value, Vector3d Error)> ProductMoments(bool centroid = false)
            => !part.HasProductMoments || (centroid && !part.HasCentroid) ? None : centroid
                ? Some((part.CentroidCoordinatesProductMoments, part.CentroidCoordinatesProductMomentsError))
                : Some((part.WorldCoordinatesProductMoments, part.WorldCoordinatesProductMomentsError));

        public Option<Seq<(double Moment, Vector3d Axis)>> PrincipalMoments(bool centroid = true, bool inertia = false) {
            Principal read = (centroid, inertia) switch {
                (true, true) => part.CentroidCoordinatesPrincipalMomentsOfInertia,
                (true, false) => part.CentroidCoordinatesPrincipalMoments,
                (false, true) => part.WorldCoordinatesPrincipalMomentsOfInertia,
                (false, false) => part.WorldCoordinatesPrincipalMoments,
            };
            return part.HasSecondMoments && part.HasProductMoments && (!centroid || part.HasCentroid)
                && read(out double x, out Vector3d a, out double y, out Vector3d b, out double z, out Vector3d c)
                ? Some(Seq((x, a), (y, b), (z, c))) : None;
        }
    }

    private delegate bool Principal(out double x, out Vector3d xAxis, out double y, out Vector3d yAxis, out double z, out Vector3d zAxis);

    public static MassMeasure<PointMassProperties> Points(bool valuesAsWeights = false) => new(
        (mass, _, geometry) => geometry switch {
            PointCloud cloud => Calls.Of(() => PointMassProperties.Compute(cloud, valuesAsWeights, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            Point point => Calls.Of(() => PointMassProperties.Compute(Seq(point.Location), mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            _ => None,
        }, PointMassProperties.WeightedSum, Affine);

    public static MassMeasure<LengthMassProperties> Length { get; } = new(
        static (mass, _, geometry) => geometry is Curve curve
            ? Calls.Of(() => LengthMassProperties.Compute(curve, length: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments))
            : None, LengthMassProperties.WeightedSum, Similar);

    public static MassMeasure<AreaMassProperties> Area { get; } = new(
        static (mass, tolerances, geometry) => geometry switch {
            Brep brep => Calls.Of(() => AreaMassProperties.Compute(brep, area: true,
                mass.FirstMoments, mass.SecondMoments, mass.ProductMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Calls.Of(() => AreaMassProperties.Compute(mesh, area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            SubD subd => Calls.Of(() => AreaMassProperties.Compute([subd], area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            Hatch hatch => Calls.Of(() => AreaMassProperties.Compute(hatch)),
            Curve curve => Calls.Of(() => AreaMassProperties.Compute(curve, tolerances.Absolute)),
            _ => None,
        }, AreaMassProperties.WeightedSum, Similar);

    public static MassMeasure<VolumeMassProperties> Volume { get; } = new(
        static (mass, tolerances, geometry) => geometry switch {
            Brep brep => Calls.Of(() => VolumeMassProperties.Compute(brep, volume: true,
                mass.FirstMoments, mass.SecondMoments, mass.ProductMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Calls.Of(() => VolumeMassProperties.Compute(mesh, volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            SubD subd => Calls.Of(() => VolumeMassProperties.Compute([subd], volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            _ => None,
        }, VolumeMassProperties.WeightedSum, Affine);

    private static bool Similar(Transform placement) => placement.IsAffine && placement.SimilarityType is not TransformSimilarityType.NotSimilarity;
    private static bool Affine(Transform placement) => placement.IsAffine && placement.TryGetInverse(out _);
}
