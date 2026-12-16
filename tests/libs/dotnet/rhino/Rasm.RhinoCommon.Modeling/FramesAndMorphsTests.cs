using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FramesAndMorphsTests {

    // --- [POINT_MORPHS]

    [Fact]
    public Task PointMorphSequenceComposesInOrderIncludingNestedAndEmptyParts()
        => ModelGrid.Point.Select(ModelGrid.Point).SampleAsync(static async (first, second) => {
            Morph morph = new Morph.Sequence([
                new Morph.Function(static p => new Point3d(p.X + 3d, p.Y - 7d, p.Z)),
                new Morph.Sequence([]),
                new Morph.Sequence([new Morph.Function(static p => new Point3d(2d * p.X, p.Y, -p.Z)), new Morph.Function(static p => new Point3d(p.X, p.Y + 2d, p.Z - 4d))]),
            ]);
            Seq<Point3d> result = await RhinoHost.RunAsync(morph.Points(ModelGrid.Model, [first, second]));
            Point3d[] expected = [new(2d * first.X + 6d, first.Y - 5d, -first.Z - 4d), new(2d * second.X + 6d, second.Y - 5d, -second.Z - 4d)];
            Assert.Equal(expected.Length, result.Count);
            Assert.All(result.AsEnumerable().Zip(expected), static pair => Assert.InRange(pair.First.DistanceTo(pair.Second), 0d, RhinoMath.SqrtEpsilon));
        });

    [Fact]
    public Task LatticeMorphMapsTheOrientedReferenceBoxThroughAnAffineControlNet()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            Plane plane = new(new Point3d(4, -3, 7), Vector3d.ZAxis, Vector3d.XAxis);
            Box reference = new(plane, new Interval(-2, 6), new Interval(3, 7), new Interval(-5, 5));
            BezierVolume volume = BezierVolume.Validated(1, 1, 1, [
                new(11, -3, 5), new(18, -1, 4), new(9, 6, 9), new(16, 8, 8), new(14, -4, 17), new(21, -2, 16), new(12, 5, 21), new(19, 7, 20),
            ]).ThrowIfFail();
            Point3d input = plane.PointAt(-2d + 8d * u, 3d + 4d * v, -5d + 10d * w);
            Point3d actual = Assert.Single(await RhinoHost.RunAsync(new Morph.Lattice(reference, volume).Points(ModelGrid.Model, [input])));
            Point3d expected = new Point3d(11, -3, 5) + new Vector3d(7, 2, -1) * u + new Vector3d(-2, 9, 4) * v + new Vector3d(3, -1, 12) * w;
            Assert.InRange(actual.DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task AlongMorphMapsRailPointsByArcLengthNotByNearestStation() {
        using LineCurve source = new(new Point3d(2, 3, 4), new Point3d(14, 3, 4)) { Domain = new Interval(7, 17) };
        using LineCurve target = new(new Point3d(9, -7, 2), new Point3d(9, -7, 32)) { Domain = new Interval(-4, 8) };
        Morph morph = new Morph.Along(new Rail(source), new Rail(target), new Spacing.Count(4));
        Seq<Point3d> actual = await RhinoHost.RunAsync(morph.Points(ModelGrid.Model, [new(2, 3, 4), new(5, 3, 4), new(11, 3, 4), new(14, 3, 4)]));
        Point3d[] expected = [new(9, -7, 2), new(9, -7, 9.5), new(9, -7, 24.5), new(9, -7, 32)];
        Assert.Equal(expected.Length, actual.Count);
        Assert.All(actual.AsEnumerable().Zip(expected), static pair => Assert.InRange(pair.First.DistanceTo(pair.Second), 0d, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task AlongMorphCarriesAParallelLineWithoutJumpingWhereItsStationFramesTurn() {
        using LineCurve source = new(Point3d.Origin, new Point3d(60d, 0d, 0d));
        using Curve target = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 33)
            .Select(static i => new Point3d(10d * double.CosPi(i / 8d), 10d * double.SinPi(i / 8d), i / 2d)), degree: 3);
        Morph morph = new Morph.Along(new Rail(source), new Rail(target) { Alignment = new Alignment.Roadlike(Vector3d.ZAxis) }, new Spacing.Count(9));
        Seq<Point3d> moved = await RhinoHost.RunAsync(morph.Points(ModelGrid.Model, toSeq(Enumerable.Range(0, 601)).Map(static step => new Point3d(step / 10d, 2d, 1d))));
        double[] steps = [.. moved.Zip(moved.Tail, static (from, to) => from.DistanceTo(to))];
        Assert.InRange(steps.Max(), 0d, 2d * steps.Average());
    }

    // --- [NATIVE_MORPHS]

    [Fact]
    public async Task GeometryMorphPreservesTheSourceAndMapsEveryCurveSampleUnderARigidMove() {
        using NurbsCurve? created = NurbsCurve.Create(periodic: false, 3, [new(1, 2, 3), new(4, 7, 2), new(8, 2, -1), new(12, -4, 6)]);
        NurbsCurve original = Assert.IsType<NurbsCurve>(created);
        Point3d[] before = [.. Enumerable.Range(0, 11).Select(step => original.PointAt(original.Domain.ParameterAt(step / 10d)))];
        using Shapes<NurbsCurve> made = await RhinoHost.RunAsync(new Deformed<NurbsCurve>(
            new Morph.Function(static p => new Point3d(5d - p.Y, 3d + p.X, p.Z - 7d)) { PreserveStructure = true }).Run(ModelGrid.Model, original));
        NurbsCurve morphed = Assert.Single(made.Values);
        Assert.NotSame(original, morphed);
        Assert.True(morphed.IsValidWithLog(out string log), log);
        Assert.Equal((original.Degree, original.Points.Count), (morphed.Degree, morphed.Points.Count));
        Assert.All(before.Select(static (point, index) => (point, index)), pair => {
            Point3d expected = new(5d - pair.point.Y, 3d + pair.point.X, pair.point.Z - 7d);
            Assert.InRange(original.PointAt(original.Domain.ParameterAt(pair.index / 10d)).DistanceTo(pair.point), 0d, RhinoMath.SqrtEpsilon);
            Assert.InRange(morphed.PointAt(morphed.Domain.ParameterAt(pair.index / 10d)).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task PlaneMorphRotatesItsAxesAndMovesItsOriginTogether() {
        Plane original = new(new Point3d(2, 3, 4), Vector3d.ZAxis, Vector3d.XAxis);
        Plane result = Assert.Single(await RhinoHost.RunAsync(new Morph.Function(static p => new Point3d(5d - p.Y, 3d + p.X, p.Z - 7d)).Planes(ModelGrid.Model, [original])));
        Assert.InRange(result.Origin.DistanceTo(new Point3d(2, 5, -3)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange((result.XAxis - Vector3d.ZAxis).Length, 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange((result.YAxis - Vector3d.YAxis).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ExceptionFromPointMapSurvivesNativeGeometryMorphAndLeavesSourceUnchanged() {
        using NurbsCurve? created = NurbsCurve.Create(periodic: false, 3, [new(1, 2, 3), new(4, 7, 2), new(8, 2, -1), new(12, -4, 6)]);
        NurbsCurve original = Assert.IsType<NurbsCurve>(created);
        Point3d before = original.PointAtStart;
        Fin<Shapes<NurbsCurve>> result = await RhinoHost.RunSafeAsync(new Deformed<NurbsCurve>(
            new Morph.Function(static _ => throw new FormatException("invalid mapping")) { PreserveStructure = true }).Run(ModelGrid.Model, original));
        Fault<RhinoReason> fault = Assert.IsType<Fault<RhinoReason>>(Assert.IsType<Fin<Shapes<NurbsCurve>>.Fail>(result).Error);
        Assert.Equal((Some(RhinoReason.Declined), Some(0), true), (fault.Reason, fault.Index, fault.Inner.Exists(static inner => inner.HasException<FormatException>())));
        Assert.Equal(before, original.PointAtStart);
    }

    [Fact]
    public async Task PlaneCallbackExceptionSurvivesNativeMorphAsItsOriginalErrorKind() {
        Fin<Seq<Plane>> result = await RhinoHost.RunSafeAsync(
            new Morph.Function(static _ => throw new FormatException("invalid mapping")).Planes(ModelGrid.Model, [Plane.WorldXY]));
        Error error = Assert.IsType<Fin<Seq<Plane>>.Fail>(result).Error;
        Assert.True(error.HasException<FormatException>(), error.ToString());
    }

    // --- [DOCUMENT_MORPHS]

    [Fact]
    public async Task DeformingAnExtrusionInPlaceKeepsItsObjectIdAndGroupAsABrep() {
        using ArcCurve profile = new(new Circle(Plane.WorldXY, 2d));
        using Extrusion extrusion = Extrusion.Create(profile, 6d, cap: true);
        Morph twist = new Morph.Twist(new Line(new Point3d(5d, 0d, 0d), new Point3d(5d, 0d, 6d)), double.Pi / 2d);
        (Guid Before, Guid After, ObjectType Type, int[] Groups, int Group) result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddExtrusion(extrusion))
            from grouped in IO.lift(() => doc.Groups.Add([id]))
            from written in DeformedObjects.Apply(doc, ModelGrid.Model, id, twist, ObjectMorphMode.Deform, MorphPlacement.InPlace)
            from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(written), subject: written))
            select (id, written, found.ObjectType, found.Attributes.GetGroupList() ?? [], grouped)));
        Assert.Equal((result.Before, ObjectType.Brep), (result.After, result.Type));
        Assert.Equal([result.Group], result.Groups);
    }
}
