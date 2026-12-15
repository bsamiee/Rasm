using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Grid(
    GridPattern Pattern,
    FieldPlacement Placement,
    [property: Description("Height of a row of cells")] ShortSideLength Cell,
    [property: Description("Brick width over cell height")] Factor Aspect,
    [property: Description("Shift of alternate rows as a share of a brick")] float Offset,
    Unicolour LineColor,
    Unicolour CellColor,
    [property: Description("Color of alternate checks, which each brick blends toward by a seeded draw")] Unicolour AlternateColor,
    GeneratedLayer Layer,
    int Seed = 0) : IEffect<Grid> {
    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 3f), Factor.Unit, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), GeneratedLayer.Default) {
        LineWidth = ShortSideLength.Create(0.00522667f),
    };

    public Option<ShortSideLength> LineWidth { get; init; }

    [Description("Width over which lines and cell edges soften, one pixel when none")]
    public Option<ShortSideLength> Feather { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) {
        Matrix3x2 frame = Placement.Frame(context.Extent);
        return new BrickPattern(
                Cell, Cell * (float)Aspect, Offset, 2, 1f, 0, LineWidth.Share, Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide)
            .Fitted(frame, context.Extent)
            .Map(lattice => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Grid(
                Pattern, lattice, frame, LineColor, CellColor, AlternateColor, context.Encoding, HashSeed.Of(NoiseStream.Grid, Seed))))));
    }
}
