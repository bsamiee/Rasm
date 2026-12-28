using System.ComponentModel;
using System.Drawing;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Least differences that count as visible. Each one left out is the usual one, which a person just sees")]
public sealed record VisibleStep {
    [Description("Distance in Oklab, of the body or of any layer by its share")]
    public Option<double> Color { get; init; }

    [Description("Change of a perceptual roughness or of its direction")]
    public Option<double> Gloss { get; init; }

    [Description("Turn of the outermost surface")]
    public Option<UnitsNet.Angle> Slope { get; init; }

    [Description("Change of the share that matter covers, or of a layer's depth as a share of it")]
    public Option<double> Coverage { get; init; }

    internal material_threshold Parameters(double times) => new() {
        color = (float)Color.IfNone(0d),
        gloss = (float)Gloss.IfNone(0d),
        slope = (float)Slope.Map(static angle => double.Tan(angle.Radians)).IfNone(0d),
        share = (float)Coverage.IfNone(0d),
        gain = (float)times,
    };
}

[Description("Where a surface changes. The texture has one lane of half floats, the size of the change in steps a person just sees, so 1 and above is visible")]
public sealed record MaterialInfluence(SurfaceTexture Steps, MapPlacement Placement,
    [property: Description("Greatest change, in the same steps")] double Greatest,
    [property: Description("Share of the surface that changes visibly")] double Share,
    [property: Description("Texels that hold every visible change. None where nothing changes, as with the grain of a sand whose share is 0")] Option<Rectangle> Bounds) : IDisposable {
    private const double Part = 1d / 20d;

    public bool IsEmpty => Bounds.IsNone;

    public void Dispose() => Steps.Dispose();

    [Description("The steps row by row from the top, for a picture laid over the surface")]
    public ReadOnlyMemory2D<float> Values() {
        Span2D<Half> steps = Steps.Texels<Half>();
        float[] values = GC.AllocateUninitializedArray<float>(steps.Width * steps.Height);
        for (int row = 0; row < steps.Height; row++)
            TensorPrimitives.ConvertToSingle(steps.GetRowSpan(row), values.AsSpan(row * steps.Width, steps.Width));
        return new(values, steps.Height, steps.Width);
    }

    internal Option<MaterialInfluence> Retain() => Steps.Retain().Map(steps => this with { Steps = steps });

    // --- [FINDING]

    [Description("Where another design changes the surface a raster forms. The raster stays as it is. Times multiplies each change, for a control that was moved by a part of its range")]
    public static IO<MaterialInfluence> Between(MaterialRaster raster, MaterialDesign other, VisibleStep? least = null, double times = 1d)
        => raster.Compared(other, (least ?? new()).Parameters(times)).Map(held => new MaterialInfluence(held.Steps, raster.Placement,
            held.Found.greatest, held.Found.covered > 0u ? (double)held.Found.marked / held.Found.covered : 0d,
            held.Found.marked > 0u ? Some(Rectangle.FromLTRB((int)held.Found.low.x, (int)held.Found.low.y, (int)held.Found.high.x, (int)held.Found.high.y)) : None));

    [Description("Where a control acts, found by moving it a part of its usual range. The place is that of the control, as wall.kiln.heat")]
    public static IO<MaterialInfluence> Of(MaterialRaster raster, string place, VisibleStep? least = null, double part = Part)
        => IO.lift(() => raster.Design.Moved(place, part)).Bind(moved => Between(raster, moved.Design, least, moved.Times));
}
