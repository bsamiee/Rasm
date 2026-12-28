#if !WINDOWS
#endif

using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AnnotationsTests {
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
        ((Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text) angle, (Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text) ordinate) =
            await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(static doc =>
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
