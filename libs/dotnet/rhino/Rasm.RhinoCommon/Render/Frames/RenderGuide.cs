using System.Text.Json;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class RenderGuide {
    public static readonly RenderGuide Depth = new(nameof(Depth), PlaneRole.Depth, RenderWindow.StandardChannels.DistanceFromCamera);
    public static readonly RenderGuide Normal = new(nameof(Normal), PlaneRole.Normal, RenderWindow.StandardChannels.NormalXYZ);
    public static readonly RenderGuide Albedo = new(nameof(Albedo), PlaneRole.Albedo, RenderWindow.StandardChannels.AlbedoRGB);
    public static readonly RenderGuide ObjectId = new(nameof(ObjectId), PlaneRole.ObjectId, RenderWindow.StandardChannels.ObjectIds);
    public static readonly RenderGuide MaterialId = new(nameof(MaterialId), PlaneRole.MaterialId, RenderWindow.StandardChannels.MaterialIds);

    public PlaneRole Plane { get; }
    public RenderChannel.Standard Channel { get; }

    private RenderGuide(string name, PlaneRole plane, RenderWindow.StandardChannels channel)
        : this(JsonNamingPolicy.KebabCaseLower.ConvertName(name), plane, new RenderChannel.Standard(channel)) { }

    public static Option<RenderGuide> For(PlaneRole plane) => toSeq(Items).Find(guide => guide.Plane == plane);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EffectGuides {
    extension(EffectChain stack) {
        public Seq<RenderGuide> Guides => stack.Needs.RequestedGuides.Choose(RenderGuide.For).Strict();
        public Seq<RenderChannel> Channels => stack.Guides.Map<RenderChannel>(static guide => guide.Channel);
        internal bool Runs => stack.Effects.Exists(static effect => effect.Runs) || stack.Unread.Exists(static effect => effect.On && effect.Mix is not 0f);
    }
}
