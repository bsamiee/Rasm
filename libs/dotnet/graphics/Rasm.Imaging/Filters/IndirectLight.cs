using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Faces the light falls on, so it catches those that turn toward it")]
public closed record LitRelief {
    private static readonly ReliefGrid s_texels = new(UnitsNet.Length.FromMeters(1));

    [Description("Light parts of the picture stand out over dark ones, as paint, plaster or paper does")]
    public sealed record Raised([property: Description("How far white stands over black, in pixels")][property: Range(-1024d, 1024d)][property: Usual(-24d, 24d)] float Height = 8f) : LitRelief {
        [Description("Distance over which light and dark are evened out first, in pixels, so grain does not turn into relief")]
        [Range(0d, 256d)]
        [Usual(0d, 8d)]
        public float Softness { get; init; } = 2f;
    }

    [Description("The surfaces of the scene the picture shows, where a renderer gives their normals")]
    public sealed record Scene : LitRelief;

    internal EffectNeeds Needs => this is Scene ? new() { OptionalGuides = [PlaneRole.Normal] } : EffectNeeds.None;

    [Description("Unit normals to the right, down and out of the picture. None for a scene without them")]
    internal Option<Picture> Normals(Picture light, float pixel, EffectContext context)
        => this switch {
            Raised(var height) { Softness: var softness } => Turned(new Picture.Filtered(
                Even(CoverageSource.ProjectedLevel(light, Gamut.StandardRgb.Luminance, [new ColorTransform.Affine(Matrix4x4.CreateScale(pixel * height))]), pixel * softness),
                new ReliefMap(s_texels, new ReliefMeasure.Normals())), Matrix4x4.Identity),
            Scene => from normals in context.Guide(PlaneRole.Normal)
                     from camera in context.Camera
                     select Turned(normals, Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation))),
        };

    private static Picture Even(Picture heights, float deviation) => deviation > 0f ? new Picture.Filtered(heights, new ImageFilter.Gaussian(deviation, WrapMode.Clamp)) : heights;

    [Description("Normals with y up in the frame a turn leads to, as ones with y down")]
    private static Picture.Transformed Turned(Picture normals, Matrix4x4 turn) => new Picture.Transformed(normals, new ColorTransform.Affine(turn * Matrix4x4.CreateScale(1f, -1f, 1f)));
}

[Description("Light that bright parts of a flat picture shed over the rest of it, with the shadows of what stands in its way, as a neon sign lights the wall it hangs on. Pixels are those of a picture 1080 high")]
public sealed partial record IndirectLight : IEffect<IndirectLight> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    [Description("Places that shed light. None lets every bright one do so")]
    public Option<Coverage> Sources { get; init; }

    [Description("Places that hold light back, as walls drawn over the picture")]
    public Option<Coverage> Walls { get; init; }

    [Description("Relief the light falls on. None for a flat face")]
    public Option<LitRelief> Relief { get; init; }

    public EffectNeeds Needs
        => Sources.Map(static held => held.Needs).IfNone(EffectNeeds.None) + Walls.Map(static held => held.Needs).IfNone(EffectNeeds.None) + Relief.Map(static held => held.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sources in Sources.Traverse(held => held.Plane(input, context)).As()
           from walls in Walls.Traverse(held => held.Plane(input, context)).As()
           let pixel = (float)context.Canvas.ShortSide / PixelExtent.Reference.ShortSide
           let light = input.Converted(context.Encoding, s_light)
           select Some<EffectResult>(context.Generated(new IndirectLightPicture(
               this with { Reach = float.Max(1f, pixel * Reach), Falloff = Falloff / pixel, Interval = pixel * Interval }, light) {
               Sources = sources.Flatten(), Walls = walls.Flatten(), Normals = Relief.Bind(held => held.Normals(light, pixel, context)),
           }).Converted(s_light, context.Encoding));
}

[Description("A picture in the light its own bright parts shed. Linear Rec.709")]
public sealed record IndirectLightPicture(IndirectLight Settings, Picture Scene) : PictureGenerator {
    [Description("Share of its light each pixel sheds, in red")] public Option<Picture> Sources { get; init; }
    [Description("Share of light each pixel holds back, in red")] public Option<Picture> Walls { get; init; }
    [Description("Unit normals of what the light falls on, to the right, down and out of the picture")] public Option<Picture> Normals { get; init; }
}
