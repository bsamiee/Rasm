using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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
            Assert.All(result.AsEnumerable().Zip(expected), static pair => Assert.InRange(pair.First.DistanceTo(pair.Second), 0d, RhinoMath.SqrtEpsilon));
        });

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

    [Fact]
    public async Task PlaneMorphRotatesItsAxesAndMovesItsOriginTogether() {
        Plane original = new(new Point3d(2, 3, 4), Vector3d.ZAxis, Vector3d.XAxis);
        Plane result = Assert.Single(await RhinoHost.RunAsync(new Morph.Function(static p => new Point3d(5d - p.Y, 3d + p.X, p.Z - 7d)).Planes(ModelGrid.Model, [original])));
        Assert.InRange(result.Origin.DistanceTo(new Point3d(2, 5, -3)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange((result.XAxis - Vector3d.ZAxis).Length, 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange((result.YAxis - Vector3d.YAxis).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task PlaneCallbackExceptionSurvivesNativeMorphAsItsOriginalErrorKind() {
        Fin<Seq<Plane>> result = await RhinoHost.RunSafeAsync(
            new Morph.Function(static _ => throw new FormatException("invalid mapping")).Planes(ModelGrid.Model, [Plane.WorldXY]));
        Error error = Assert.IsType<Fin<Seq<Plane>>.Fail>(result).Error;
        Assert.True(error.HasException<FormatException>(), error.ToString());
    }

    [Fact]
    public Task RailFlowUsesContinuousArcLengthBetweenStationsOnUnrelatedDomains()
        => ModelGrid.Fraction.Select(Gen.Int[2, 9]).SampleAsync(static async (fraction, count) => {
            using LineCurve source = new(new Point3d(2, 3, 4), new Point3d(14, 3, 4)) { Domain = new Interval(7, 17) };
            using LineCurve target = new(new Point3d(9, -7, 2), new Point3d(9, -7, 32)) { Domain = new Interval(-4, 8) };
            Morph along = new Morph.Along(new Rail(source), new Rail(target), new Spacing.Count(count));
            Point3d moved = Assert.Single(await RhinoHost.RunAsync(along.Points(ModelGrid.Model, [new(2 + 12 * fraction, 3, 4)])));
            Assert.InRange(moved.DistanceTo(new Point3d(9, -7, 2 + 30 * fraction)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task ConcurrentUsesOfOneMorphKeepTheCallbackFailureWithItsOwnCurve() {
        using NurbsCurve left = NurbsCurve.Create(false, 3, [new(-4, 1, 0), new(-3, 2, 1), new(-2, 1, 1), new(-1, 0, 0)]);
        using NurbsCurve right = NurbsCurve.Create(false, 3, [new(1, 0, 0), new(2, 1, 1), new(3, 2, 1), new(4, 1, 0)]);
        Deformed<NurbsCurve> deform = new(new Morph.Function(static point =>
            point.X < 0d ? throw new FormatException() : point + 5d * Vector3d.YAxis) { PreserveStructure = true });
        Fin<Shapes<NurbsCurve>>[] results = await Task.WhenAll(new[] { left, right }.Select(curve =>
            Task.Run(() => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, curve)), TestContext.Current.CancellationToken)));
        using Shapes<NurbsCurve> made = results[1].ThrowIfFail();
        Fault<RhinoReason> refused = Expect.FailedReason(results[0], RhinoReason.Declined);
        Assert.True(refused.Inner.Exists(static inner => inner.HasException<FormatException>()));
        Assert.Equal(new Point3d(-4, 1, 0), left.PointAtStart);
        NurbsCurve shifted = Assert.Single(made.Values);
        Assert.All(Enumerable.Range(0, 11), index => {
            double parameter = right.Domain.ParameterAt(index / 10d);
            Point3d expected = right.PointAt(parameter) + 5d * Vector3d.YAxis;
            Assert.InRange(shifted.PointAt(parameter).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task AnInPlaceDeformationKeepsTheExtrusionsIdentityGroupAndUserTextAfterReopening() {
        string path = Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "column.3dm");
        using ArcCurve profile = new(new Circle(Plane.WorldXY, 2d));
        using Extrusion extrusion = Extrusion.Create(profile, 6d, cap: true);
        Assert.True(extrusion.SetUserString("section", "shaft"));
        Morph shift = new Morph.Function(static point => point + 7d * Vector3d.XAxis);
        (Guid original, Guid changed, int group) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddExtrusion(extrusion))
            from grouped in IO.lift(() => doc.Groups.Add([id]))
            from written in DeformedObjects.Apply(doc, ModelGrid.Model, id, shift, ObjectMorphMode.Deform, MorphPlacement.InPlace)
            from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true })
            from saved in Products.Accepted(() => doc.Write3dmFile(path, options))
            select (id, written, grouped)));
        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject column = Assert.Single(reopened.Objects);
        Assert.Equal(original, changed);
        Assert.Equal(original, column.Attributes.ObjectId);
        Assert.Equal([group], column.Attributes.GetGroupList());
        Brep solid = Assert.IsType<Brep>(column.Geometry);
        Assert.Equal("shaft", solid.GetUserString("section"));
        using VolumeMassProperties mass = VolumeMassProperties.Compute(solid);
        Assert.InRange(mass.Centroid.DistanceTo(new Point3d(7, 0, 3)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(double.Pi * 24d, mass.Volume, solid.GetArea() * ModelGrid.Model.Absolute);
    }
}
