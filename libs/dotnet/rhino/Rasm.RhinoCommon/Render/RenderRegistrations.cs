using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Render.Renderers;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderRegistrations {
    private static readonly ConditionalWeakTable<HostSession, Type> s_following = [];

    public static Registration DefinedEffect<T>() where T : PostEffect, IEffectRegistration => Registrations.Effect<T>(T.Prepare() >> Following);

    public static Registration Engine<T>() where T : RealtimeEngine<T>, IDefined<RealtimeDefinition>, new() => Registration.Of(static _ => RealtimeEngine.Register<T>());

    private static IO<Unit> Following
        => IO.lift(static () => Session.Current).Bind(static session => when(s_following.TryAdd(session, typeof(EffectList)), EffectList.Following).As());
}
