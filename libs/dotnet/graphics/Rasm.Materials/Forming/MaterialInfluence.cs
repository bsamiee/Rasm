using System.Drawing;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VisibleStep {
    public Option<double> Color { get; init; }

    public Option<double> Gloss { get; init; }

    public Option<UnitsNet.Angle> Slope { get; init; }

    public Option<double> Coverage { get; init; }

    internal material_threshold Parameters(double times) => new() {
        color = (float)Color.IfNone(0d),
        gloss = (float)Gloss.IfNone(0d),
        slope = (float)Slope.Map(static angle => double.Tan(angle.Radians)).IfNone(0d),
        share = (float)Coverage.IfNone(0d),
        gain = (float)times,
    };
}

public sealed record MaterialInfluence(SurfaceTexture Steps, MapPlacement Placement,
    double Greatest,
    double Share,
    Option<Rectangle> Bounds) : IDisposable {
    private const double Part = 1d / 20d;

    public bool IsEmpty => Bounds.IsNone;

    public void Dispose() => Steps.Dispose();

    public ReadOnlyMemory2D<float> Values() {
        Span2D<Half> steps = Steps.Texels<Half>();
        float[] values = GC.AllocateUninitializedArray<float>(steps.Width * steps.Height);
        for (int row = 0; row < steps.Height; row++)
            TensorPrimitives.ConvertToSingle(steps.GetRowSpan(row), values.AsSpan(row * steps.Width, steps.Width));
        return new(values, steps.Height, steps.Width);
    }

    internal Option<MaterialInfluence> Retain() => Steps.Retain().Map(steps => this with { Steps = steps });

    // --- [FINDING]

    public static IO<MaterialInfluence> Between(MaterialRaster raster, MaterialDesign other, VisibleStep? least = null, double times = 1d)
        => raster.Compared(other, (least ?? new()).Parameters(times)).Map(held => new MaterialInfluence(held.Steps, raster.Placement,
            held.Found.greatest, held.Found.covered > 0u ? (double)held.Found.marked / held.Found.covered : 0d,
            held.Found.marked > 0u ? Some(Rectangle.FromLTRB((int)held.Found.low.x, (int)held.Found.low.y, (int)held.Found.high.x, (int)held.Found.high.y)) : None));

    public static IO<MaterialInfluence> Of(MaterialRaster raster, string place, VisibleStep? least = null, double part = Part)
        => IO.lift(() => raster.Design.Moved(place, part)).Bind(moved => Between(raster, moved.Design, least, moved.Times));
}
