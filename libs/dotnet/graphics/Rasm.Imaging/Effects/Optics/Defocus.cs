using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Defocus : IEffect<Defocus> {
    public sealed record Uniform : Defocus;

    public sealed record Depth : Defocus;

    public sealed record Curvature(
        [property: Description("Width over height of its sharp area, 0 for a band"), Range(0d, double.PositiveInfinity)] float Aspect = 1f) : Defocus {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
        public ShortSideLength Extent { get; init; } = ShortSideLength.Create(0.15f);
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.25f);
    }

    public sealed record Tilt : Defocus {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
        public ShortSideLength Extent { get; init; } = ShortSideLength.Create(0.15f);
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.25f);
    }

    public static Defocus Default { get; } = new Depth();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Across(0.02f, PixelExtent.Reference);
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);
    public float Fringe { get; init; }

    public EffectNeeds Needs
        => this switch {
            Depth => new() { Guides = [GuideRole.Depth] },
            Uniform or Curvature or Tilt => EffectNeeds.None,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Uniform => new PointSpread.Bokeh(Aperture, Fringe, new Vector4((float)Radius.Pixels(context.Extent))).Convolved(input, context.Extent, WrapMode.Clamp).Map(static pass => Some(pass)),
            Depth => (from guide in context.Guide(GuideRole.Depth)
                      from camera in context.Camera
                      select (Guide: guide, Camera: camera))
                .Traverse(scene => Bokeh.Depth(input, scene.Guide, Aperture, Fringe, scene.Camera, Radius.Pixels(context.Extent))).As()
                .Map(static gathered => gathered.Flatten()),
            Curvature curvature => Focal(input, context.Extent, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2),
            Tilt tilt => Focal(input, context.Extent, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1),
        };

    private Fin<Option<PixelPass>> Focal(PixelPass input, PixelExtent frame, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
        => from region in aspect switch {
            > 0f => DistanceField.Ellipse.Validated(new Vector2(extent / aspect, extent), 2f).Map(static DistanceField (ellipse) => ellipse),
            _ => Fin.Succ<DistanceField>(new DistanceField.Box(new Vector2(float.PositiveInfinity, extent), 0f)),
        }
           from focal in Bokeh.Focal(
               input, Aperture, Fringe, frame, region, DistanceField.Frame(frame, frame.Point(placement.Center.Vector) + new Vector2(0.5f), placement.Rotation), feather, power,
               (float)Radius.Pixels(frame))
           select Some(focal);
}
