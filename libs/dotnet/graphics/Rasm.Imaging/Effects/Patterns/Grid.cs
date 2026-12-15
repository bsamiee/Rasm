using System.ComponentModel;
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
    ShortSideLength Cell,
    [property: Description("Brick width over cell height")] Factor Aspect,
    [property: Description("Shift of alternate rows as a share of a brick")] float Offset,
    Unicolour LineColor,
    Unicolour CellColor,
    Unicolour AlternateColor,
    GeneratedLayer Layer,
    int Seed = 0) : IEffect<Grid> {
    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 3f), Factor.Unit, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), GeneratedLayer.Default) {
        LineWidth = ShortSideLength.Create(0.00522667f),
    };

    public Option<ShortSideLength> LineWidth { get; init; }
    public Option<ShortSideLength> Feather { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => new BrickPattern(
                Cell, Cell * Aspect, Offset, 2, 1f, 0, LineWidth.Share, Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide)
            .Fitted(Placement.Frame(context.Extent), context.Extent)
            .Map(lattice => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Grid(
                Pattern, lattice, Placement.Frame(context.Extent), LineColor, CellColor, AlternateColor, context.Encoding, HashSeed.Of(NoiseStream.Grid, Seed))))));
}
