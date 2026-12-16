using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class FramesAndMorphsTests(Fixtures fixtures) {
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
            Assert.All(result.AsEnumerable().Zip(expected), static pair => RhinoHost.PointsClose(pair.Second, pair.First, RhinoMath.SqrtEpsilon));
        });

    [Fact]
    public async Task AlongMorphCarriesAParallelLineWithoutJumpingWhereItsStationFramesTurn() {
        using LineCurve source = new(Point3d.Origin, new Point3d(60d, 0d, 0d));
        using Curve target = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 33)
            .Select(static i => new Point3d(10d * double.CosPi(i / 8d), 10d * double.SinPi(i / 8d), i / 2d)), degree: 3);
        Morph morph = new Morph.Along(new Rail(source), new Rail(target) { Alignment = new Alignment.Roadlike(Vector3d.ZAxis) }, new Spacing.Count(9));
        Seq<Point3d> moved = await RhinoHost.RunAsync(morph.Points(ModelGrid.Model, toSeq(Enumerable.Range(0, 601)).Map(static step => new Point3d(step / 10d, 2d, 1d))));
        Assert.Equal(601, moved.Count);
        Assert.All(moved, (point, index) => {
            Assert.True(target.NormalizedLengthParameter(index / 600d, out double t));
            Vector3d radial = point - target.PointAt(t);
            Assert.Equal(double.Sqrt(5d), radial.Length, ModelGrid.Model.Absolute);
            Assert.Equal(0d, radial * target.TangentAt(t), ModelGrid.Model.Absolute);
        });
        double[] steps = [.. moved.Zip(moved.Tail, static (from, to) => from.DistanceTo(to))];
        Assert.InRange(steps.Max(), 0d, 2d * steps.Average());
    }

    [Fact]
    public async Task PlaneMorphRotatesItsAxesAndMovesItsOriginTogether() {
        Plane original = new(new Point3d(2, 3, 4), Vector3d.ZAxis, Vector3d.XAxis);
        Plane result = Assert.Single(await RhinoHost.RunAsync(new Morph.Function(static p => new Point3d(5d - p.Y, 3d + p.X, p.Z - 7d)).Planes(ModelGrid.Model, [original])));
        RhinoHost.PointsClose(new Point3d(2, 5, -3), result.Origin, ModelGrid.Model.Absolute);
        Assert.InRange((result.XAxis - Vector3d.ZAxis).Length, 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange((result.YAxis - Vector3d.YAxis).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task PlaneCallbackExceptionSurvivesNativeMorphAsItsOriginalErrorKind() {
        Fin<Seq<Plane>> result = await RhinoHost.RunSafeAsync(
            new Morph.Function(static _ => throw new FormatException()).Planes(ModelGrid.Model, [Plane.WorldXY]));
        Error error = result.RequireFailure();
        Assert.True(error.HasException<FormatException>(), error.ToString());
    }

    [Fact]
    public Task RailFlowUsesContinuousArcLengthBetweenStationsOnUnrelatedDomains()
        => ModelGrid.Fraction.Select(Gen.Int[2, 9]).SampleAsync(static async (fraction, count) => {
            using LineCurve source = new(new Point3d(2, 3, 4), new Point3d(14, 3, 4)) { Domain = new Interval(7, 17) };
            using LineCurve target = new(new Point3d(9, -7, 2), new Point3d(9, -7, 32)) { Domain = new Interval(-4, 8) };
            Morph along = new Morph.Along(new Rail(source), new Rail(target), new Spacing.Count(count));
            Point3d moved = Assert.Single(await RhinoHost.RunAsync(along.Points(ModelGrid.Model, [new(2 + 12 * fraction, 3, 4)])));
            RhinoHost.PointsClose(new Point3d(9, -7, 2 + 30 * fraction), moved, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task ConcurrentUsesOfOneMorphKeepTheCallbackFailureWithItsOwnCurve() {
        using NurbsCurve left = NurbsCurve.Create(false, 3, [new(-4, 1, 0), new(-3, 2, 1), new(-2, 1, 1), new(-1, 0, 0)]);
        using NurbsCurve right = NurbsCurve.Create(false, 3, [new(1, 0, 0), new(2, 1, 1), new(3, 2, 1), new(4, 1, 0)]);
        Deformed<NurbsCurve> deform = new(new Morph.Function(static point =>
            point.X < 0d ? throw new FormatException() : point + 5d * Vector3d.YAxis) { PreserveStructure = true });
        Fin<Shapes<NurbsCurve>>[] results = await Fixtures.TogetherAsync(
            () => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, left)),
            () => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, right)));
        using Shapes<NurbsCurve> made = results[1].ThrowIfFail();
        Fault<RhinoReason> refused = Expect.FailedReason(results[0], RhinoReason.Declined);
        Assert.True(refused.Inner.Exists(static inner => inner.HasException<FormatException>()));
        Assert.Equal(new Point3d(-4, 1, 0), left.PointAtStart);
        NurbsCurve shifted = Assert.Single(made.Values);
        Assert.All(Enumerable.Range(0, 11), index => {
            double parameter = right.Domain.ParameterAt(index / 10d);
            Point3d expected = right.PointAt(parameter) + 5d * Vector3d.YAxis;
            RhinoHost.PointsClose(expected, shifted.PointAt(parameter), ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task AnInPlaceDeformationKeepsTheExtrusionsIdentityGroupAndUserTextAfterReopening() {
        string path = await fixtures.PathAsync("column.3dm");
        using ArcCurve profile = new(new Circle(Plane.WorldXY, 2d));
        using Extrusion extrusion = Extrusion.Create(profile, 6d, cap: true);
        Guid section = Guid.NewGuid();
        Assert.True(extrusion.SetUserString(nameof(section), section.ToString()));
        Morph shift = new Morph.Function(static point => point + 7d * Vector3d.XAxis);
        (Guid original, Guid changed, int group) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddExtrusion(extrusion))
            from grouped in IO.lift(() => doc.Groups.Add([id]))
            from written in DeformedObjects.Apply(doc, ModelGrid.Model, id, shift, ObjectMorphMode.Deform, MorphPlacement.InPlace)
            from saved in RhinoHost.Write(doc, path)
            select (id, written, grouped)));
        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject column = Assert.Single(reopened.Objects);
        Assert.Equal(original, changed);
        Assert.Equal(original, column.Attributes.ObjectId);
        Assert.Equal([group], column.Attributes.GetGroupList());
        Brep solid = Assert.IsType<Brep>(column.Geometry);
        Assert.Equal(section, Guid.Parse(solid.GetUserString(nameof(section))));
        using VolumeMassProperties mass = VolumeMassProperties.Compute(solid);
        RhinoHost.PointsClose(new Point3d(7, 0, 3), mass.Centroid, ModelGrid.Model.Absolute);
        Assert.Equal(double.Pi * 24d, mass.Volume, solid.GetArea() * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AFailedMiddleMappingCannotBeHiddenByALaterConstantMap() {
        Morph.Sequence mapping = new([
            new Morph.Function(static point => point + Vector3d.XAxis),
            new Morph.Function(static point => point.X == 3d ? Point3d.Unset : point),
            new Morph.Function(static _ => Point3d.Origin),
        ]);
        _ = await Expect.FailReasonAsync(mapping.Points(ModelGrid.Model, [Point3d.Origin, new(2, 1, 0)]), RhinoReason.Invalid);
    }

    [Fact]
    public async Task AnIncompleteSecondVertexMaskRefusesAlignmentBeforeMovingTheFirstMesh() {
        using Mesh left = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        using Mesh right = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(4.1, 8), new Interval(0, 3), 1, 1);
        VertexAlignment align = new() { Distance = Some(0.2d), Vertices = [[true, true, true, true], [true, true, true]] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [left, right]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(4d, left.GetBoundingBox(accurate: true).Max.X);
    }

    [Fact]
    public async Task CopyingARigidMorphKeepsBothIdentitiesAndMovesOnlyTheNewCurve() {
        Line source = new(new Point3d(1, -3, 2), new Point3d(4, -3, 6));
        Vector3d shift = new(-4, 9, 3);
        (Guid original, Guid duplicate, Point3d start, Point3d end) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddLine(source))
            from copy in DeformedObjects.Apply(doc, ModelGrid.Model, id, new Morph.Function(point => point + shift), ObjectMorphMode.Rigid, MorphPlacement.Copy)
            let before = Assert.IsAssignableFrom<Curve>(doc.Objects.FindId(id).Geometry)
            let after = Assert.IsAssignableFrom<Curve>(doc.Objects.FindId(copy).Geometry)
            select (id, copy, before.PointAtStart, after.PointAtEnd)));
        Assert.NotEqual(original, duplicate);
        RhinoHost.PointsClose(source.From, start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(source.To + shift, end, ModelGrid.Model.Absolute);
    }
}
