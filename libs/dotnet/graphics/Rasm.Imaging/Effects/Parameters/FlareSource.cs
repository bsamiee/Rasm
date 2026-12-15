using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FlareSource {
    public sealed record Point(Vector2 At) : FlareSource;

    public sealed record Sun : FlareSource;

    public sealed record Light(Guid Id) : FlareSource;

    public static FlareSource Default { get; } = new Point(new Vector2(0.5f));

    public static ShortSideLength Radius { get; } = ShortSideLength.Across(0.03f, PixelExtent.Reference);

    public bool Occlusion { get; init; } = true;

    public EffectNeeds Needs
        => this switch {
            Point => EffectNeeds.None,
            Sun => new() { Guides = Occluders },
            Light { Id: var id } => new() { Guides = Occluders, Lights = [id] },
        };

    private Seq<GuideRole> Occluders => Occlusion ? [GuideRole.Depth] : [];

    public Fin<Option<(LightAnchor Anchor, Option<PixelPass> Depth)>> Located(EffectContext context)
        => (this switch {
            Point { At: var at } => Fin.Succ(Some<LightAnchor>(new LightAnchor.Screen(context.Extent.Point(at)))),
            Sun => Lit(context).Map(lights => lights.Sun.Bind(direction => Projected(context, direction))),
            Light { Id: var id } => Lit(context).Map(lights => lights.Lights.Find(id).Bind(position => Projected(context, position))),
        }).Map(located =>
            from anchor in located
            from depth in Needs.Guides.IsEmpty ? Some(Option<PixelPass>.None) : context.Guide(GuideRole.Depth).Map(static guide => Some(guide))
            select (anchor, depth));

    private Fin<SceneLights> Lit(EffectContext context) => context.Lights.ToFin(Fault.Of(ImagingReason.Missing, this));

    private static Option<LightAnchor> Projected(EffectContext context, Vector4 target) => context.Camera.Map(LightAnchor (camera) => new LightAnchor.Projected(camera, target));
}
