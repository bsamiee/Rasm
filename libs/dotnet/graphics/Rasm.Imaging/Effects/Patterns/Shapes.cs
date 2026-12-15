using System.ComponentModel;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class ShapeOperation {
    public static readonly ShapeOperation Union = new("union", static (first, second, smoothing) => new DistanceField.Union(first, second, smoothing));
    public static readonly ShapeOperation Difference = new("difference", static (first, second, smoothing) => new DistanceField.Difference(first, second, smoothing));
    public static readonly ShapeOperation Intersection = new("intersection", static (first, second, smoothing) => new DistanceField.Intersection(first, second, smoothing));

    [UseDelegateFromConstructor]
    public partial DistanceField Join(DistanceField first, DistanceField second, float smoothing);
}

public closed record ShapeJoin {
    public sealed record Combined : ShapeJoin {
        public ShapeOperation Operation { get; init; } = ShapeOperation.Union;
        [Description("Width over which the two shapes blend where they meet")]
        public Option<ShortSideLength> Smoothing { get; init; }
    }

    public sealed record Morphed([property: Description("0 draws the first shape, 1 the second")] float Progress = 0f) : ShapeJoin;

    public DistanceField Joined(DistanceField first, DistanceField second)
        => this switch {
            Combined { Operation: var operation, Smoothing: var smoothing } => operation.Join(first, second, smoothing.Share),
            Morphed { Progress: var progress } => new DistanceField.Morph(first, second, progress),
        };
}

public sealed record Shapes(ShapePrimitive First, ShapePrimitive Second, ShapeStyle Style, GeneratedLayer Layer, int Seed = 0) : IEffect<Shapes> {
    public static Shapes Default { get; } = new(ShapePrimitive.Default, ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = 0.3f }, ShapeStyle.Default, GeneratedLayer.Default);

    public Option<ShapeJoin> Join { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => from first in First.Field(context.Extent)
           from field in Join.Map(join => Second.Field(context.Extent).Map(second => join.Joined(first, second))).IfNone(first)
           select Some(Layer.Over(input, Style.Layer(field, context, Seed)));
}
