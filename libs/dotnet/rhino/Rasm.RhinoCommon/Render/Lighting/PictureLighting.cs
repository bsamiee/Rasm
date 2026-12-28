using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;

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

public sealed record ColorWorkflow(float ColorGamma, float TextureGamma, float OutputGamma) {
    private static readonly FrozenSet<Guid> s_noiseRemoval = [
        new("57baba9e-fc02-40d2-9682-5f61b9049eaa"),
        new("1ec87a84-f61f-43dc-b331-92d8b81ed468"),
        new("1ec87a84-f61f-43dc-b330-62d8b82ed438"),
    ];

    public Option<EffectEntry> ToneMapper { get; init; }
    public Seq<EffectEntry> Effects { get; init; }

    public static IO<ColorWorkflow> Of(RenderSettingsSource source)
        => from flow in RenderSettingsSource.Read(source, static settings => settings.LinearWorkflow, static flow => Fin.Succ((
               Input: flow.PreProcessGammaOn ? flow.PreProcessGamma : 1f, flow.PreProcessColors, flow.PreProcessTextures,
               Output: flow.PostProcessGammaOn ? flow.PostProcessGamma : 1f)))
           from entries in EffectList.Read(source)
           let running = entries.Filter(static entry => entry.Runs)
           select new ColorWorkflow(flow.PreProcessColors ? flow.Input : 1f, flow.PreProcessTextures ? flow.Input : 1f,
               entries.Exists(static entry => entry.Id == PostEffectUuids.Gamma && !entry.Runs) ? 1f : flow.Output) {
               ToneMapper = running.Find(static entry => entry.Stage is PostEffectType.ToneMapping && entry.Id != PostEffectUuids.ToneMapper_Clamp),
               Effects = running.Filter(static entry => entry.Stage is not PostEffectType.ToneMapping
                   && entry.Id != PostEffectUuids.Gamma && entry.Id != PostEffectUuids.Dithering && !s_noiseRemoval.Contains(entry.Id)).Strict(),
           };

    internal ColorWorkflow Through(ViewportWorkflow mode, Option<bool> postGamma, Option<RealtimeView> realtime) {
        ColorWorkflow shown = realtime.Exists(static view => view.Effects) ? this : this with { ToneMapper = None, Effects = [] };
        bool own = mode.Source == Some(DisplayPipelineAttributes.LinearWorkflowUsages.Custom) && !realtime.Exists(static view => view.Raytraced);
        return !own ? shown : shown with {
            ColorGamma = mode.InputGamma.Filter(_ => mode.Colors.IfNone(noneValue: false)).IfNone(1f),
            TextureGamma = mode.InputGamma.Filter(_ => mode.Textures.IfNone(noneValue: false)).IfNone(1f),
            OutputGamma = mode.OutputGamma.Filter(_ => mode.FrameBuffer.IfNone(noneValue: false) && postGamma.IfNone(noneValue: true)).IfNone(1f),
        };
    }
}

public sealed record SunLight(Vector3d Direction, double Intensity) {
    public Option<LocalDateTime> Time { get; init; }

    internal static Option<SunLight> Of(Sun sun)
        => Conversions.Present(sun.Enabled, new SunLight(-sun.Vector, sun.Intensity) { Time = Conversions.Present(!sun.ManualControlOn, sun).Map(SunSite.Moment) });

    internal bool Same(SunLight other) => Intensity == other.Intensity && Direction.EpsilonEquals(other.Direction, RhinoMath.SqrtEpsilon);
}

public sealed record PictureLighting(ColorWorkflow Workflow) {

    // --- [SOURCES]

    public bool LitByModel { get; init; } = true;
    public Option<SunLight> Sun { get; init; }
    public Option<UInt128> Skylight { get; init; }
    public UInt128 Reflection { get; init; }
    public Option<UInt128> Background { get; init; }
    public Option<UInt128> Ground { get; init; }
    public Seq<(Guid Id, bool Visible, double ShadowIntensity, UInt128 Appearance)> Lights { get; init; }
    public bool HiddenLights { get; init; }
    public bool LightColors { get; init; } = true;
    public Color Ambient { get; init; }

    internal Seq<(Guid Id, bool Visible, double ShadowIntensity, UInt128 Appearance)> Shining => Lights.Filter(light => light.Visible || HiddenLights).Strict();
    internal bool IsLit => Sun.IsSome || Skylight.IsSome || !Shining.IsEmpty;

    // --- [SURFACES]

    public bool Materials { get; init; } = true;
    public bool HasProceduralTextures { get; init; }
    public bool BakesTextures { get; init; } = true;

    // --- [SHADOWS]

    public double Shadows { get; init; } = 1d;
    public bool IgnoresShadowIntensity { get; init; }

    // --- [READS]

    public static IO<PictureLighting> Of(RhinoDoc doc, Option<RenderSettingsSource> settings = default, Option<Renderer> renderer = default)
        => (from drawn in renderer.IfNone(static () => new Renderer.Current()).Id
            from cycles in CyclesSettings.PlugInId.Map(id => id == drawn) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(false))
            from procedural in IO.lift(() => Contents.Worn(doc).Exists(static material =>
                Contents.Tree(material).Exists(static content => content is RenderTexture texture && !texture.IsImageBased()))).OnMainThread
            let source = settings.IfNone(() => doc)
            from workflow in ColorWorkflow.Of(source)
            from lighting in RenderSettingsSource.Read(source, held => (
                from sun in use(() => held.Sun)
                from skylight in use(() => held.Skylight)
                from ground in use(() => held.GroundPlane)
                from read in IO.lift(() => Read(doc, held, workflow, sun, skylight, ground))
                select read).Bracket())
            select lighting with { IgnoresShadowIntensity = cycles, Ambient = cycles ? Color.Black : lighting.Ambient, HasProceduralTextures = procedural }).OnMainThread;

    private static PictureLighting Read(RhinoDoc doc, RenderSettings settings, ColorWorkflow workflow, Sun sun, Skylight skylight, GroundPlane ground) {
        UInt128 Lit(RenderSettings.EnvironmentUsage usage) {
            Guid id = settings.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.ForRendering);
            return ContentKeys.Of(nameof(RenderEnvironment), key => key.Id(id)
                .Integer(Optional(doc.RenderEnvironments.Find(id)).Map(static held => held.RenderHash).IfNone(0u))
                .Rows(id == Guid.Empty ? Seq(settings.BackgroundColorTop, settings.BackgroundColorBottom) : [], static (hash, color) => hash.Integer(color.ToArgb())));
        }

        return new PictureLighting(workflow) {
            Sun = SunLight.Of(sun),
            Skylight = Conversions.Present(skylight.Enabled, RenderSettings.EnvironmentUsage.Skylighting).Map(Lit),
            Reflection = Lit(RenderSettings.EnvironmentUsage.Reflection),
            Background = ContentKeys.Of(nameof(Background), key => key.Integer((int)settings.BackgroundStyle).Integer(Lit(RenderSettings.EnvironmentUsage.Background))
                .Integer(Convert.ToInt32(settings.TransparentBackground)).Integer(Convert.ToInt32(settings.ScaleBackgroundToFit))),
            Ground = Conversions.Present(ground.Enabled, ground).Map(plane => Grounded(plane.ShadowOnly, Conversions.Present(!plane.AutoAltitude, plane.Altitude),
                Conversions.Present(!plane.ShadowOnly, ContentKeys.Of(nameof(GroundPlane.MaterialInstanceId), key => key.Id(plane.MaterialInstanceId)
                    .Integer(Optional(doc.RenderMaterials.Find(plane.MaterialInstanceId)).Map(static held => held.RenderHash).IfNone(0u))
                    .Integer(Convert.ToInt32(plane.ShowUnderside)).Number(plane.TextureRotation)
                    .Rows(Seq(plane.TextureSize, plane.TextureOffset), static (hash, pair) => hash.Number(pair.X).Number(pair.Y)))))),
            Lights = toSeq(Conversions.Rows(doc.Lights)
                .Filter(static row => !row.IsDeleted && row.LightGeometry.IsEnabled).OrderBy(static row => row.Id))
                .Map(static row => (row.Id, row.Visible, row.LightGeometry.ShadowIntensity, Documents.Objects.Lights.AppearanceKey(row.LightGeometry))).Strict(),
            HiddenLights = settings.UseHiddenLights,
            Ambient = settings.AmbientLight,
        };
    }

    private static UInt128 Grounded(bool shadowOnly, Option<double> altitude, Option<UInt128> surface)
        => ContentKeys.Of(nameof(Ground), key => key.Integer(Convert.ToInt32(shadowOnly))
            .Rows(altitude.ToSeq(), static (hash, height) => hash.Number(height)).Rows(surface.ToSeq(), static (hash, material) => hash.Integer(material)));

    public UInt128 Key
        => ContentKeys.Of(nameof(PictureLighting), key => key
            .Number(Workflow.ColorGamma).Number(Workflow.TextureGamma).Number(Workflow.OutputGamma)
            .Rows(Workflow.ToneMapper.ToSeq() + Workflow.Effects, static (hash, effect) => hash.Id(effect.Id))
            .Rows(Sun.ToSeq(), static (hash, sun) => hash.Number(sun.Intensity).Number(sun.Direction.X).Number(sun.Direction.Y).Number(sun.Direction.Z))
            .Rows(Skylight.ToSeq(), static (hash, sky) => hash.Integer(sky)).Integer(Reflection).Rows(Background.ToSeq(), static (hash, fill) => hash.Integer(fill))
            .Rows(Ground.ToSeq(), static (hash, plane) => hash.Integer(plane)).Rows(Shining, static (hash, light) => hash.Id(light.Id).Integer(light.Appearance))
            .Integer(Ambient.ToArgb()).Number(Shadows)
            .Rows(Seq(LitByModel, LightColors, Materials, BakesTextures), static (hash, holds) => hash.Integer(Convert.ToInt32(holds))));

    // --- [VIEWS]

    public ViewportStyle Style => toSeq(LightingAspect.Items).Choose(static aspect => aspect.Follow).Fold(new ViewportStyle(), (style, follow) => style + follow(this));

    internal PictureLighting Through(ViewportStyle style, Option<RealtimeView> realtime) {
        bool lit = style.Lighting.Scheme == Some(DisplayPipelineAttributes.LightingSchema.SceneLighting);
        bool materials = realtime.IsSome || style.Front.Source == Some(ViewportFaceSource.Assigned);
        bool casts = style.Shadows.Visible.IfNone(noneValue: false) && style.Shadows.Casting.IfNone(noneValue: false);
        return this with {
            Workflow = Workflow.Through(style.Workflow, style.Rendering.PostGamma, realtime),
            LitByModel = lit,
            Sun = Sun.Filter(_ => lit),
            Skylight = Skylight.Filter(_ => lit),
            Lights = lit ? Lights : [],
            HiddenLights = style.Lighting.HiddenLights.IfNone(noneValue: false) || (HiddenLights && materials),
            LightColors = realtime.IsSome || style.Lighting.LightColors.IfNone(noneValue: true),
            Ambient = realtime.IsSome ? Ambient : style.Lighting.Ambient.IfNone(Ambient),
            Background = Background.Filter(_ => style.Background.Source == Some(DisplayPipelineAttributes.FrameBufferFillMode.Renderer)),
            Ground = style.Ground.Source == Some(DisplayPipelineAttributes.GroundPlaneUsages.Custom)
                ? style.Ground.Visible.Filter(identity).Map(_ => Grounded(style.Ground.ShadowOnly.IfNone(noneValue: false),
                    style.Ground.Altitude.Filter(_ => !style.Ground.AutomaticAltitude.IfNone(noneValue: false)), None))
                : Ground,
            Materials = materials,
            BakesTextures = realtime.IsSome || style.Scene.BakeTextures.IfNone(noneValue: false),
            Shadows = (realtime.IsSome, casts) switch {
                (true, _) => 1d,
                (false, true) => style.Shadows.Intensity.Map(static percent => percent / 100d).IfNone(1d),
                (false, false) => 0d,
            },
            IgnoresShadowIntensity = realtime.Exists(static view => view.Raytraced),
        };
    }
}

public sealed record RealtimeView(bool Effects, bool Raytraced);

public sealed record ViewLighting(ViewportTarget Target, string Name, (Guid Id, string Name) Mode, ViewportStyle Style) {
    public Option<RealtimeView> Realtime { get; init; }

    public static IO<Seq<ViewLighting>> Read(RhinoDoc doc, ViewportSet views)
        => Viewports.Resolve(doc, views).Bind(ports => ports.Filter(static port => port.Detail.IsSome || port.View is not RhinoPageView).MapM(Read))
            .Map(static read => read.Filter(static view => view.Realtime.IsSome || view.Style.Front.Source != Some(ViewportFaceSource.Culled)).Strict()).Bracket().OnMainThread;

    private static IO<ViewLighting> Read(ViewportRef port)
        => (from mode in use(Calls.Of(() => port.Viewport.DisplayMode))
            from style in ViewportStyle.Read(mode)
            from raytraced in mode.Id == DisplayModeDescription.RaytracedId ? IO.pure(Some(value: true))
                : Conversions.Present(mode.DisplayAttributes.RealtimeDisplayId).Traverse(static id => DisplayModes.With(DisplayModeDescription.RaytracedId,
                    traced => IO.lift(() => traced.DisplayAttributes.RealtimeDisplayId == id))).As()
            select new ViewLighting(port.Target, port.View is RhinoPageView page ? $"{page.PageName}: {port.Viewport.Name}" : port.Viewport.Name,
                (mode.Id, mode.LocalName), style) {
                Realtime = raytraced.Map(cycles => new RealtimeView(port.View.RealtimeDisplayMode is not { PostEffectsOn: false }, cycles)),
            }).Bracket();

    // --- [COMPARISON]

    public PictureLighting Shows(PictureLighting model) => model.Through(Style, Realtime);

    public Seq<LightingDifference> Differences(PictureLighting model, PictureLighting rendered) {
        PictureLighting shown = Shows(model);
        Seq<LightingDifference> found = toSeq(LightingAspect.Items)
            .Choose(aspect => aspect.Compare(Name, shown, rendered).Map(statement => new LightingDifference(aspect, statement))).Strict();
        return found.Find(static difference => difference.Aspect.Decides).Map(static difference => Seq(difference)).IfNone(found);
    }

    public Remedy Matching(RhinoDoc doc, LightingAspect aspect, PictureLighting rendered)
        => aspect.Follow.Filter(_ => !aspect.Decides).Match(
            Some: follow => new Remedy(LocalText.Of("Let display mode {0} follow the model", Mode.Name).Local, DisplayModes.Edit([Mode.Id], follow(rendered))),
            None: () => (aspect.Decides, Realtime.IsSome && aspect != LightingAspect.LightShadows) switch {
                (true, _) => new Remedy(LocalText.Of("Show {0} in Rendered", Name).Local, DisplayModes.Of(doc, Target).Write(DisplayModeDescription.RenderedId)),
                (false, false) => new Remedy(LocalText.Of("Show {0} in Raytraced", Name).Local, DisplayModes.Of(doc, Target).Write(DisplayModeDescription.RaytracedId)),
                (false, true) => new Remedy(LocalText.Of("Turn on post effects in {0}", Name).Local, Viewports.With(doc, Target, static port =>
                    IO.lift(() => Optional(port.View.RealtimeDisplayMode).Iter(static drawn => drawn.PostEffectsOn = true)))),
            });
}
