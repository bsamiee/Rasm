#if !WINDOWS
using System.Runtime.Versioning;
using Rhino.DocObjects;
#endif
using Rasm.RhinoCommon.Documents.Annotation;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AnnotationsTests {

    // --- [PLACEMENT]

    [Fact]
    public async Task AnUnknownPageCannotFallBackToModelSpace() {
        Guid missing = Guid.NewGuid();
        (Fin<Guid> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from text in use(() => TextEntity.Create("Note", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d))
            from result in Annotations.Add(doc, text, Some(missing)).Try().Run().As()
            select (result, doc.Objects.Count)));

        Assert.Equal(missing, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
        Assert.Equal(0, count);
    }

#if !WINDOWS

    // --- [DIMENSION_LAYER]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ClearingTheDimensionLayerReturnsNewAnnotationsToTheCurrentLayer() {
        (int current, int special, int before, int after) = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(static doc =>
            from layer in use(static () => new Layer { Name = "Measurements" })
            let alternate = doc.Layers.Add(layer)
            let original = doc.Layers.CurrentLayerIndex
            from text in use(() => TextEntity.Create("Depth", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d))
            from enabled in Annotations.DimensionLayer(doc, Some(Assert.IsType<Layer>(doc.Layers.FindIndex(alternate)).Id))
            from one in Annotations.Add(doc, text)
            from cleared in Annotations.DimensionLayer(doc, None)
            from two in Annotations.Add(doc, text)
            select (original, alternate,
                Assert.IsType<RhinoObject>(doc.Objects.FindId(one), exactMatch: false).Attributes.LayerIndex,
                Assert.IsType<RhinoObject>(doc.Objects.FindId(two), exactMatch: false).Attributes.LayerIndex))));
        Assert.NotEqual(current, special);
        Assert.Equal((special, current), (before, after));
    }
#endif
}
