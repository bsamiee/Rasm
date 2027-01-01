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

public closed record LitRelief {
    public sealed record Raised([property: Range(-1024d, 1024d)][property: Usual(-24d, 24d)] float Height = 8f) : LitRelief {
        [Range(0d, 256d)]
        [Usual(0d, 8d)]
        public float Softness { get; init; } = 2f;
    }

    public sealed record Scene : LitRelief;

    private static readonly ReliefGrid s_texels = new(UnitsNet.Length.FromMeters(1));

    internal EffectNeeds Needs => this is Scene ? new() { OptionalGuides = [PlaneRole.Normal] } : EffectNeeds.None;

    internal Option<Picture> Normals(Picture light, float pixel, EffectContext context)
        => this switch {
            Raised(var height) { Softness: var softness } => Turned(new Picture.Filtered(
                CoverageSource.ProjectedLevel(light, Gamut.StandardRgb.Luminance, new ColorTransform.Affine(Matrix4x4.CreateScale(pixel * height))).Opaque.Blurred(pixel * softness, WrapMode.Clamp),
                new ReliefMap(s_texels, new ReliefMeasure.Normals())), Matrix4x4.Identity),
            Scene => context.Guide(PlaneRole.Normal).Bind(normals => context.Camera.Map(Picture (camera) => Turned(normals, Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation))))),
        };

    private static Picture.Transformed Turned(Picture normals, Matrix4x4 turn) => new(normals, new ColorTransform.Affine(turn * Matrix4x4.CreateScale(1f, -1f, 1f)));
}

public sealed partial record IndirectLight : IEffect<IndirectLight> {
    public Option<Coverage> Sources { get; init; }
    public Option<Coverage> Walls { get; init; }
    public Option<LitRelief> Relief { get; init; }

    public EffectNeeds Needs
        => Sources.IfNone(Coverage.Whole).Needs + Walls.IfNone(Coverage.Whole).Needs + Relief.Map(static held => held.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sources in Sources.IfNone(Coverage.Whole).Plane(input, context)
           from walls in Walls.IfNone(Coverage.Whole).Plane(input, context)
           let pixel = (float)context.Canvas.ShortSide / PixelExtent.Reference.ShortSide
           let light = input.Converted(context.Encoding, ColorEncoding.LinearSrgb)
           select Some<EffectResult>(context.Generated(new IndirectLightPicture(
               this with { Reach = float.Max(1f, pixel * Reach), Falloff = Falloff / pixel, Interval = pixel * Interval }, light) {
               Sources = sources, Walls = walls, Normals = Relief.Bind(held => held.Normals(light, pixel, context)),
           }).Converted(ColorEncoding.LinearSrgb, context.Encoding));
}

public sealed record IndirectLightPicture(IndirectLight Settings, Picture Scene) : PictureGenerator {
    public Option<Picture> Sources { get; init; }
    public Option<Picture> Walls { get; init; }
    public Option<Picture> Normals { get; init; }
}
