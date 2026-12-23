using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MapDisplacement : IEffect<MapDisplacement> {
    public sealed record Displaced(MapReading Reading) : MapDisplacement {
        public Option<string> Source { get; init; }
        public Coverage Field { get; init; } = Coverage.Whole;
        public Vector2 Amount { get; init; }
        public Angle Rotation { get; init; } = Angle.Zero;
        public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
        public Option<ShortSideLength> TileSize { get; init; }
    }

    public sealed record Coordinates(string Source) : MapDisplacement;

    public Resampling Resampling { get; init; } = Resampling.Default;

    public static MapDisplacement Default { get; } = new Displaced(MapReading.Gradient) { Field = CoverageSource.Clouds.Default, Amount = new(0.035f) };

    public EffectNeeds Needs
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => EffectNeeds.None,
            Coordinates coordinates => new() { Images = [coordinates.Source] },
            Displaced displaced => displaced.Source.Match(Some: static path => new EffectNeeds { Images = [path] }, None: () => displaced.Field.Needs),
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => Option<EffectResult>.None,
            Displaced displaced =>
                from map in displaced.Source.Traverse(context.Image).As()
                from field in map.IsSome ? Option<PixelPass>.None : displaced.Field.Plane(input, context)
                let source = field.Map(PixelPass (plane) => new PixelPass.Filtered(plane, new ImageFilter.Scale(context.Extent, Sampling.Linear))).IfNone(input)
                select Some<EffectResult>(new EffectResult.Movement(displaced.Reading.Coordinates(
                    source, context.Extent, map, displaced.TileSize, displaced.Softness, displaced.Amount, (float)displaced.Rotation.Radians,
                    context.Working, (float)context.Exposure, Resampling.Sampling, Resampling.Wrap))),
            Coordinates { Source: var source } => context.Image(source).Map(frame => Some<EffectResult>(new EffectResult.Movement(
                new CoordinateMap.STMap(PixelPass.Of(frame.As(new PixelContent.Values())), Resampling.Sampling, Resampling.Edges)))),
        };
}
