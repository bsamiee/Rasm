using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LightingDifference(LightingAspect Aspect, string Statement);

[SmartEnum]
public sealed partial class LightingAspect {

    // --- [DECIDING]

    public static readonly LightingAspect Materials = new(
        static _ => new ViewportStyle { Front = new ViewportFace { Source = ViewportFaceSource.Assigned } },
        static (view, shown, rendered) => Stated(rendered.Materials && !shown.Materials, "{0} shows object colors in place of materials", view));

    public static readonly LightingAspect Source = new(
        static _ => new ViewportStyle { Lighting = new ViewportLighting { Scheme = DisplayPipelineAttributes.LightingSchema.SceneLighting } },
        static (view, shown, rendered) => Stated(rendered.IsLit && !shown.LitByModel,
            "{0} is lit by its display mode, and the render by the sun, sky and lights of the model", view));

    // --- [LIGHT]

    public static readonly LightingAspect Sun = new(Copied(static settings => settings.Sun),
        static (view, shown, rendered) => Compared(shown.Sun, rendered.Sun,
            Stated("{0} has no sun, and the render has one", view), Stated("{0} shows a sun that the render leaves out", view),
            (seen, asked) => seen.Same(asked) ? None : (from at in seen.Time
                                                        from due in asked.Time
                                                        where at != due
                                                        select Stated("{0} shows the sun of {1:g}, and the render the sun of {2:g}", view, at, due))
                .IfNone(() => Stated("{0} shows the sun from another direction or at another strength than the render", view))));

    public static readonly LightingAspect Skylight = new(
        static (from, to) => Copied(static settings => settings.Skylight)(from, to) >> Environment(RenderSettings.EnvironmentUsage.Skylighting)(from, to),
        static (view, shown, rendered) => Compared(shown.Skylight, rendered.Skylight,
            Stated("{0} takes no light from the sky, and the render does", view), Stated("{0} takes light from the sky, and the render does not", view),
            (seen, asked) => Stated(seen != asked, "{0} takes its skylight from another environment than the render", view)));

    public static readonly LightingAspect Reflection = new(Environment(RenderSettings.EnvironmentUsage.Reflection),
        static (view, shown, rendered) => Stated(shown.Reflection != rendered.Reflection, "{0} reflects another environment than the render", view));

    public static readonly LightingAspect HiddenLights = new(
        static _ => new ViewportStyle { Lighting = new ViewportLighting { HiddenLights = false } },
        static (from, to) => IO.lift(() => ignore(to.UseHiddenLights = from.UseHiddenLights)),
        static (view, shown, rendered) => (shown.Shining == rendered.Shining, shown.HiddenLights) switch {
            (true, _) => None,
            (false, true) => Stated("{0} is also lit by hidden lights, which the render leaves out", view),
            (false, false) => Stated("{0} leaves out hidden lights that the render uses", view),
        });

    public static readonly LightingAspect LightColors = new(
        static _ => new ViewportStyle { Lighting = new ViewportLighting { LightColors = true } },
        static (view, shown, rendered) => Stated(rendered.IsLit && rendered.LightColors && !shown.LightColors, "{0} draws every light white", view));

    public static readonly LightingAspect Ambient = new(
        static rendered => new ViewportStyle { Lighting = new ViewportLighting { Ambient = rendered.Ambient } },
        static (view, shown, rendered) => Stated(!Conversions.Same(shown.Ambient, rendered.Ambient), "{0} brightens shadows with an ambient color that the render does not use", view));

    // --- [SHADOWS]

    public static readonly LightingAspect Shadows = new(
        static _ => new ViewportStyle { Shadows = new ViewportShadows { Visible = true, Casting = true, Intensity = 100 } },
        static (view, shown, rendered) => (rendered.IsLit, shown.Shadows) switch {
            (true, <= 0d) => Stated("{0} casts no shadows", view),
            (true, < 1d and var strength) => Stated("{0} draws shadows at {1:P0} of their strength", view, strength),
            _ => None,
        });

    public static readonly LightingAspect LightShadows = new(
        static (view, shown, rendered) => Stated(
            rendered.IgnoresShadowIntensity && !shown.IgnoresShadowIntensity && rendered.Shining.Exists(static light => light.ShadowIntensity < 1d),
            "{0} lightens the shadows of some lights, and the render casts them in full", view));

    // --- [SURROUNDINGS]

    public static readonly LightingAspect Background = new(
        static _ => new ViewportStyle { Background = new ViewportBackground { Source = DisplayPipelineAttributes.FrameBufferFillMode.Renderer } },
        static (from, to) => Environment(RenderSettings.EnvironmentUsage.Background)(from, to) >> IO.lift(() => ignore(
            (to.BackgroundColorTop, to.BackgroundColorBottom, to.TransparentBackground, to.ScaleBackgroundToFit) =
                (from.BackgroundColorTop, from.BackgroundColorBottom, from.TransparentBackground, from.ScaleBackgroundToFit))),
        static (view, shown, rendered) => Stated(shown.Background != rendered.Background, "{0} has another background than the render", view));

    public static readonly LightingAspect Ground = new(
        static _ => new ViewportStyle { Ground = new ViewportGround { Source = DisplayPipelineAttributes.GroundPlaneUsages.ByDocument } },
        Copied(static settings => settings.GroundPlane),
        static (view, shown, rendered) => Compared(shown.Ground, rendered.Ground,
            Stated("{0} leaves out the ground plane", view), Stated("{0} shows a ground plane that the render leaves out", view),
            (seen, asked) => Stated(seen != asked, "{0} has another ground plane than the render", view)));

    // --- [COLOR]

    public static readonly LightingAspect Textures = new(
        static _ => new ViewportStyle { Scene = new ViewportScene { BakeTextures = true } },
        static (view, shown, rendered) => Stated(rendered.HasProceduralTextures && rendered.BakesTextures && !shown.BakesTextures,
            "{0} approximates procedural textures, so their patterns differ from the render", view));

    public static readonly LightingAspect InputGamma = new(
        static _ => new ViewportStyle { Workflow = new ViewportWorkflow { Source = DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument } },
        Copied(static settings => settings.LinearWorkflow),
        static (view, shown, rendered) => Stated(
            (shown.Workflow.ColorGamma, shown.Workflow.TextureGamma) != (rendered.Workflow.ColorGamma, rendered.Workflow.TextureGamma),
            "{0} reads colors with gamma {1:0.##} and textures with {2:0.##}, and the render with {3:0.##} and {4:0.##}",
            view, shown.Workflow.ColorGamma, shown.Workflow.TextureGamma, rendered.Workflow.ColorGamma, rendered.Workflow.TextureGamma));

    public static readonly LightingAspect OutputGamma = new(InputGamma.Follow, InputGamma.Copy,
        static (view, shown, rendered) => Stated(shown.Workflow.OutputGamma != rendered.Workflow.OutputGamma,
            "{0} displays light with gamma {1:0.##}, and the render with {2:0.##}", view, shown.Workflow.OutputGamma, rendered.Workflow.OutputGamma));

    public static readonly LightingAspect ToneMapping = new(CopiedEffects,
        static (view, shown, rendered) => Compared(shown.Workflow.ToneMapper, rendered.Workflow.ToneMapper,
            rendered.Workflow.ToneMapper.Bind(asked => Stated("{0} cuts light off at white, and the render keeps it with {1}", view, asked.Name)),
            shown.Workflow.ToneMapper.Bind(seen => Stated("{0} keeps light above white with {1}, and the render cuts it off", view, seen.Name)),
            (seen, asked) => Stated(seen.Id != asked.Id, "{0} maps light to the screen with {1}, and the render with {2}", view, seen.Name, asked.Name)));

    public static readonly LightingAspect Effects = new(CopiedEffects,
        static (view, shown, rendered) => rendered.Workflow.Effects.Filter(asked => !shown.Workflow.Effects.Exists(seen => seen.Id == asked.Id)) switch {
            { IsEmpty: true } => None,
            var missing => Stated("{0} leaves out {1}, which the render applies", view, string.Join(", ", missing.Map(static effect => effect.Name))),
        });

    // --- [ROWS]

    internal Option<Func<PictureLighting, ViewportStyle>> Follow { get; }
    internal Option<Func<RenderSettings, RenderSettings, IO<Unit>>> Copy { get; }

    private LightingAspect(Func<PictureLighting, ViewportStyle> follow, Func<string, PictureLighting, PictureLighting, Option<string>> compared)
        : this(Some(follow), None, compared) { }

    private LightingAspect(Func<RenderSettings, RenderSettings, IO<Unit>> copy, Func<string, PictureLighting, PictureLighting, Option<string>> compared)
        : this(None, Some(copy), compared) { }

    private LightingAspect(Func<string, PictureLighting, PictureLighting, Option<string>> compared) : this(None, None, compared) { }

    private LightingAspect(Func<PictureLighting, ViewportStyle> follow, Func<RenderSettings, RenderSettings, IO<Unit>> copy,
        Func<string, PictureLighting, PictureLighting, Option<string>> compared) : this(Some(follow), Some(copy), compared) { }

    public bool Decides => this == Materials || this == Source;

    [UseDelegateFromConstructor]
    public partial Option<string> Compare(string view, PictureLighting shown, PictureLighting rendered);

    private static Option<string> Compared<T>(Option<T> shown, Option<T> rendered, Option<string> missing, Option<string> extra, Func<T, T, Option<string>> differing)
        => shown.Match(
            Some: seen => rendered.Match(Some: asked => differing(seen, asked), None: () => extra),
            None: () => rendered.Bind(_ => missing));

    private static Option<string> Stated([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string statement, params ReadOnlySpan<object?> arguments)
        => LocalText.Of(statement, arguments).Local;

    private static Option<string> Stated(bool differs, [StringSyntax(StringSyntaxAttribute.CompositeFormat)] string statement, params ReadOnlySpan<object?> arguments)
        => differs ? Stated(statement, arguments) : None;

    // --- [COPIES]

    private static Func<RenderSettings, RenderSettings, IO<Unit>> Copied<T>(Func<RenderSettings, T> part) where T : FreeFloatingBase, IDisposable
        => (before, after) => (
            from source in use(() => part(before))
            from target in use(() => part(after))
            from copied in IO.lift(() => target.CopyFrom(source))
            select unit).Bracket();

    private static Func<RenderSettings, RenderSettings, IO<Unit>> Environment(RenderSettings.EnvironmentUsage usage)
        => (from, to) => EnvironmentUse.Of(from, usage, RenderSettings.EnvironmentPurpose.Standard).Applied(to);

    private static IO<Unit> CopiedEffects(RenderSettings from, RenderSettings to) => EffectList.Edit(new RenderSettingsSource.Detached(to), new ListEdit.CopiedFrom(from));
}
