using Rasm.RhinoCommon.Documents.Annotation;
using Rhino;
using Rhino.DocObjects;
using Xunit;
#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Tables;
#endif

namespace Rasm.RhinoCommon.Tests.Documents.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AnnotationsTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task ALeaderDrawsItsSplineUntilTheDisplayScopeEndsAndKeepsItsOwnCurve(bool overridden)
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => Spline(doc, overridden, degree: 1)));

    private static IO<Unit> Spline(RhinoDoc doc, bool overridden, int degree)
        => from style in use(() => doc.DimStyles.Current.Duplicate())
           from leader in use(() => Leader.Create("Slope", Plane.WorldXY, style,
               [Point3d.Origin, new Point3d(3, 8, 0), new Point3d(7, -2, 0), new Point3d(11, 3, 0)]))
           from configured in IO.lift(() => {
               _ = overridden ? leader.LeaderCurveStyle = DimensionStyle.LeaderCurveStyle.Spline : style.LeaderCurveType = DimensionStyle.LeaderCurveStyle.Spline;
           })
           from original in Scopes.Acquired(Calls.Of(() => leader.Curve))
           from drawn in Annotations.Display(leader, style, 1d).Map(display => {
               NurbsCurve curve = Assert.Single(display.Spline.ToSeq());
               Assert.NotSame(original, curve);
               Assert.True(curve.IsValidWithLog(out string log), log);
               Assert.Equal(degree, curve.Degree);
               Assert.Equal(leader.Points3D.Length, curve.Points.Count);
               Assert.All(leader.Points3D.Zip(curve.Points), static pair => RhinoHost.PointsClose(pair.First, pair.Second.Location, RhinoMath.SqrtEpsilon));
               return curve;
           }).Bracket()
           from released in IO.lift(() => {
               Assert.True(drawn.Disposed);
               Assert.Equal(overridden, leader.IsPropertyOverridden(DimensionStyle.Field.LeaderCurveType));
               Assert.True(original.IsValidWithLog(out string log), log);
           })
           select unit;

    [Fact]
    public async Task AnUnknownPageCannotFallBackToModelSpace() {
        Guid missing = Guid.NewGuid();
        (Fin<Guid> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from text in use(() => TextEntity.Create("Note", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d))
            from result in Annotations.Add(doc, text, Some(missing)).Try().Run().As()
            select (result, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()))));

        Assert.Equal(missing, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
        Assert.Equal(0, count);
    }

#if !WINDOWS
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public Task ALeaderKeepsItsCurveWhenTheNativeDisplaySplineIsReleased(bool overridden)
        => RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(doc => Spline(doc, overridden, degree: 3))));

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ClearingTheDimensionLayerReturnsNewAnnotationsToTheCurrentLayer() {
        (int current, int special, int before, int after) = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(static doc =>
            from layer in Layers.Table.Put(doc, "Measurements", [])
            from text in use(() => TextEntity.Create("Depth", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d))
            from enabled in Annotations.DimensionLayer(doc, Some(layer.Id))
            from one in Annotations.Add(doc, text)
            from cleared in Annotations.DimensionLayer(doc, None)
            from two in Annotations.Add(doc, text)
            select (doc.Layers.CurrentLayerIndex, layer.Index,
                Assert.IsType<TextObject>(doc.Objects.FindId(one)).Attributes.LayerIndex, Assert.IsType<TextObject>(doc.Objects.FindId(two)).Attributes.LayerIndex))));

        Assert.NotEqual(current, special);
        Assert.Equal((special, current), (before, after));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task AngularAndOrdinateDimensionsDrawTheirLinesAndArcs() {
        (AnnotationDisplay angle, AnnotationDisplay ordinate) = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(static doc =>
            from corner in use(() => AngularDimension.Create(doc.DimStyles.Current, Plane.WorldXY, Vector3d.XAxis, Point3d.Origin,
                new Point3d(10d, 0d, 0d), new Point3d(0d, 10d, 0d), new Point3d(12d, 16d, 0d)))
            from offset in use(() => OrdinateDimension.Create(doc.DimStyles.Current, Plane.WorldXY, OrdinateDimension.MeasuredDirection.Xaxis,
                Point3d.Origin, new Point3d(5d, 0d, 0d), new Point3d(8d, 20d, 0d), 2d, 2d))
            from turned in Annotations.Display(corner, doc.DimStyles.Current, 1d)
            from placed in Annotations.Display(offset, doc.DimStyles.Current, 1d)
            select (turned, placed))));

        Assert.Equal(2, angle.Lines.Count);
        Assert.NotEmpty(angle.Arcs);
        Assert.All(angle.Arcs, static arc => {
            RhinoHost.PointsClose(Point3d.Origin, arc.Center, 1e-9d);
            Assert.Equal(20d, arc.Radius, 1e-9d);
        });
        Assert.Equal(5d, ordinate.Lines[0].FromX, 1e-9d);
        Assert.Equal(8d, ordinate.Lines[^1].ToX, 1e-9d);
    }
#endif
}
