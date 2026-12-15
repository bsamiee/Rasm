using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public closed record MapDisplacement : IEffect<MapDisplacement> {
    public sealed record Displaced(MapReading Reading) : MapDisplacement {
        public Option<string> Source { get; init; }
        public Vector2 Amount { get; init; } = Vector2.Zero;
        public Angle Rotation { get; init; } = Angle.Zero;
        public ShortSideLength Softness { get; init; } = ShortSideLength.Of(28.8d, PixelExtent.Reference);
        public Option<ShortSideLength> TileSize { get; init; }
    }

    public sealed record Coordinates(string Source) : MapDisplacement;

    public Resampling Resampling { get; init; } = Resampling.Default;

    public static MapDisplacement Default { get; } = new Displaced(MapReading.Gradient);

    public EffectNeeds Needs
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } or Coordinates => EffectNeeds.None,
            Displaced displaced => new() { Images = displaced.Source.ToSeq() },
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => Option<PixelPass>.None,
            Displaced displaced => displaced.Source.Traverse(context.Image).As().Map(map => Some(displaced.Reading.Pass(
                input, context.Extent, map, displaced.TileSize, displaced.Softness, displaced.Amount, (float)displaced.Rotation.Radians, context.Working, (float)context.Exposure,
                Resampling.Sampling, Resampling.Wrap))),
            Coordinates { Source: var source } => Some(input.Through(new CoordinateMap.STMap(
                new PixelPass.Image(new ImageSource.File(source) { Content = new PixelContent.Values() }), Resampling.Sampling, Resampling.Edges))),
        };
}
