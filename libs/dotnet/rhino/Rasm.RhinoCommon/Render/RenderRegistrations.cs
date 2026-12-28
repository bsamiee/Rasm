using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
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

    public static Registration Viewport<T>() where T : IDefined<RenderEngine>
        => Registration.Of(static plugIn => IO.lift(static () => T.Definition.Viewport.ToFin(Fault.Of(RhinoReason.Missing, typeof(ViewportMode))))
            .Bind(mode => mode.DrawsObjects && Native.Available
                ? new NativeViewportMode<T>().Register
                : Registrations.Register(plugIn, Registrations.DisplayMode<ViewportRendererInfo<T>>())).Scoped().Map(unit));

    private static IO<Unit> Following
        => IO.lift(static () => Session.Current).Bind(static session => when(s_following.TryAdd(session, typeof(EffectList)), EffectList.Following).As());
}
