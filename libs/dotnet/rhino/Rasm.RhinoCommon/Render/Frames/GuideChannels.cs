using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GuideChannels {
    extension(GuideRole role) {
        public RenderChannel.Standard Channel
            => new(role.Map(
                depth: RenderWindow.StandardChannels.DistanceFromCamera,
                normal: RenderWindow.StandardChannels.NormalXYZ,
                albedo: RenderWindow.StandardChannels.AlbedoRGB,
                objectId: RenderWindow.StandardChannels.ObjectIds,
                materialId: RenderWindow.StandardChannels.MaterialIds));
    }

    extension(EffectChain stack) {
        public Seq<RenderChannel> Channels => stack.Needs.RequestedGuides.Map<RenderChannel>(static role => role.Channel);
        internal bool Runs => stack.Effects.Exists(static effect => effect.Runs) || stack.Unread.Exists(static effect => effect.On && effect.Mix is not 0f);
    }
}
