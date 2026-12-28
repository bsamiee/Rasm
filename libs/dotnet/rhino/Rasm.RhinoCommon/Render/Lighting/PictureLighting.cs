using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LightingDifference(LightingAspect Aspect, string Statement, Seq<int> Renders);

[SmartEnum]
public sealed partial class LightingAspect {

    // --- [DECIDING]

    public static readonly LightingAspect Materials = new(
        static _ => new ViewportStyle { Front = new ViewportFace { Source = ViewportFaceSource.RenderMaterial } },
        static (view, shown, rendered) => Stated(rendered.Materials && !shown.Materials, "{0} shows object colors in place of materials", view));

    public static readonly LightingAspect Source = new(
        static _ => new ViewportStyle { Lighting = new ViewportLighting { Scheme = DisplayPipelineAttributes.LightingSchema.SceneLighting } },
        static (view, shown, rendered) => Stated(rendered.IsLit && !shown.LitByModel,
            "{0} is lit by its display mode, and the render by the sun, sky and lights of the model", view));

    // --- [LIGHT]

    public static readonly LightingAspect Sun = new(Copied(static settings => settings.Sun),
        static (view, shown, rendered) => Compared(shown.Sun, rendered.Sun,
            Stated("{0} has no sun, and the render has one", view), Stated("{0} shows a sun that the render leaves out", view),
            (seen, asked) => seen.Intensity == asked.Intensity && seen.Direction.EpsilonEquals(asked.Direction, RhinoMath.SqrtEpsilon) ? None
                : (from at in seen.Time
                   from due in asked.Time
                   where at != due
                   select Stated("{0} shows the sun of {1:g}, and the render the sun of {2:g}", view, at, due)).IfNone(() => Stated("{0} shows the sun from another direction or at another strength than the render", view))));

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

    public static readonly LightingAspect LightShadows = new(None, None,
        static (view, shown, rendered) => Stated(
            rendered.IgnoresShadowIntensity && !shown.IgnoresShadowIntensity && rendered.Shining.Exists(static light => light.ShadowIntensity < 1d),
            "{0} lightens the shadows of some lights, and the render casts them in full", view));

    // --- [SURROUNDINGS]

    public static readonly LightingAspect Background = new(
        static _ => new ViewportStyle {
            Background = new ViewportBackground {
                Source = DisplayPipelineAttributes.FrameBufferFillMode.Renderer, Renderer = Conversions.Present(Native.Available, RendererBackground.ByDocument),
            },
        },
        static (from, to) => Environment(RenderSettings.EnvironmentUsage.Background)(from, to) >> IO.lift(() => ignore(
            (to.BackgroundColorTop, to.BackgroundColorBottom, to.TransparentBackground, to.ScaleBackgroundToFit) =
                (from.BackgroundColorTop, from.BackgroundColorBottom, from.TransparentBackground, from.ScaleBackgroundToFit))),
        static (view, shown, rendered) => Stated(shown.Background != rendered.Background, "{0} has another background than the render", view));

    public static readonly LightingAspect Ground = new(
        static _ => new ViewportStyle { GroundPlane = new ViewportGroundPlane { Source = DisplayPipelineAttributes.GroundPlaneUsages.ByDocument } },
        Copied(static settings => settings.GroundPlane),
        static (view, shown, rendered) => Compared(shown.Ground, rendered.Ground,
            Stated("{0} leaves out the ground plane", view), Stated("{0} shows a ground plane that the render leaves out", view),
            (seen, asked) => Stated(seen != asked, "{0} has another ground plane than the render", view)));

    // --- [COLOR]

    public static readonly LightingAspect Textures = new(
        static _ => new ViewportStyle { Shading = new ViewportShading { BakeTextures = true } },
        static (view, shown, rendered) => Stated(rendered.HasProceduralTextures && rendered.BakesTextures && !shown.BakesTextures,
            "{0} approximates procedural textures, so their patterns differ from the render", view));

    public static readonly LightingAspect InputGamma = new(
        static _ => new ViewportStyle { LinearWorkflow = new ViewportLinearWorkflow { Source = DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument } },
        Copied(static settings => settings.LinearWorkflow),
        static (view, shown, rendered) => Stated(
            (shown.ColorGamma, shown.TextureGamma) != (rendered.ColorGamma, rendered.TextureGamma),
            "{0} reads colors with gamma {1:0.##} and textures with {2:0.##}, and the render with {3:0.##} and {4:0.##}",
            view, shown.ColorGamma, shown.TextureGamma, rendered.ColorGamma, rendered.TextureGamma));

    public static readonly LightingAspect OutputGamma = new(InputGamma.Follow, InputGamma.Copy,
        static (view, shown, rendered) => Stated(shown.OutputGamma != rendered.OutputGamma,
            "{0} displays light with gamma {1:0.##}, and the render with {2:0.##}", view, shown.OutputGamma, rendered.OutputGamma));

    public static readonly LightingAspect ToneMapping = new(CopiedEffects,
        static (view, shown, rendered) => Compared(shown.ToneMapper, rendered.ToneMapper,
            rendered.ToneMapper.Bind(asked => Stated("{0} cuts light off at white, and the render keeps it with {1}", view, asked.Name)),
            shown.ToneMapper.Bind(seen => Stated("{0} keeps light above white with {1}, and the render cuts it off", view, seen.Name)),
            (seen, asked) => Stated(seen.Id != asked.Id, "{0} maps light to the screen with {1}, and the render with {2}", view, seen.Name, asked.Name)));

    public static readonly LightingAspect Effects = new(CopiedEffects,
        static (view, shown, rendered) => Unmatched(rendered, shown).Bind(names => Stated("{0} leaves out {1}, which the render applies", view, names))
            || Unmatched(shown, rendered).Bind(names => Stated("{0} applies {1}, which the render leaves out", view, names)));

    // --- [ROWS]

    internal Option<Func<PictureLighting, ViewportStyle>> Follow { get; }
    internal Option<Func<RenderSettings, RenderSettings, IO<Unit>>> Copy { get; }

    private LightingAspect(Func<PictureLighting, ViewportStyle> follow, Func<string, PictureLighting, PictureLighting, Option<string>> compared)
        : this(Some(follow), None, compared) { }

    private LightingAspect(Func<RenderSettings, RenderSettings, IO<Unit>> copy, Func<string, PictureLighting, PictureLighting, Option<string>> compared)
        : this(None, Some(copy), compared) { }

    private LightingAspect(Func<PictureLighting, ViewportStyle> follow, Func<RenderSettings, RenderSettings, IO<Unit>> copy,
        Func<string, PictureLighting, PictureLighting, Option<string>> compared) : this(Some(follow), Some(copy), compared) { }

    public bool Decides => this == Materials || this == Source;

    [UseDelegateFromConstructor]
    public partial Option<string> Compare(string view, PictureLighting shown, PictureLighting rendered);

    private static Option<string> Compared<T>(Option<T> shown, Option<T> rendered, Option<string> missing, Option<string> extra, Func<T, T, Option<string>> differing)
        => shown.Match(
            Some: seen => rendered.Match(Some: asked => differing(seen, asked), None: () => extra),
            None: () => rendered.Bind(_ => missing));

    private static Option<string> Unmatched(PictureLighting from, PictureLighting other)
        => Conversions.Present(string.Join(", ", from.Effects.Filter(effect => !other.Effects.Exists(held => held.Id == effect.Id)).Map(static effect => effect.Name)));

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

    private static IO<Unit> CopiedEffects(RenderSettings from, RenderSettings to) => EffectList.Edit((RenderSettingsSource)to, new ListEdit.CopiedFrom(from));
}

public sealed record LightingView(ViewportTarget Target, string Name, (Guid Id, string Name) Mode, bool Realtime);

public sealed record PictureLighting {
    private static readonly FrozenSet<Guid> s_noiseRemoval = [
new Guid(0x57baba9e, 0xfc02, 0x40d2, 0x96, 0x82, 0x5f, 0x61, 0xb9, 0x4, 0x9e, 0xaa) /* 57baba9e-fc02-40d2-9682-5f61b9049eaa */,
new Guid(0x1ec87a84, 0xf61f, 0x43dc, 0xb3, 0x31, 0x92, 0xd8, 0xb8, 0x1e, 0xd4, 0x68) /* 1ec87a84-f61f-43dc-b331-92d8b81ed468 */,
new Guid(0x1ec87a84, 0xf61f, 0x43dc, 0xb3, 0x30, 0x62, 0xd8, 0xb8, 0x2e, 0xd4, 0x38) /* 1ec87a84-f61f-43dc-b330-62d8b82ed438 */,
    ];

    public Option<LightingView> View { get; init; }

    // --- [SOURCES]

    public bool LitByModel { get; init; } = true;
    public Option<(Vector3d Direction, double Intensity, Option<LocalDateTime> Time)> Sun { get; init; }
    public Option<UInt128> Skylight { get; init; }
    public UInt128 Reflection { get; init; }
    public Option<UInt128> Background { get; init; }
    private BackgroundStyle Behind { get; init; }
    public Option<(bool ShadowOnly, Option<double> Altitude, Option<UInt128> Surface)> Ground { get; init; }
    public Seq<(Guid Id, bool Visible, double ShadowIntensity, UInt128 Appearance)> EnabledLights { get; init; }
    public bool HiddenLights { get; init; }
    public bool LightColors { get; init; } = true;
    public Color Ambient { get; init; }

    internal Seq<(Guid Id, bool Visible, double ShadowIntensity, UInt128 Appearance)> Shining => EnabledLights.Filter(light => light.Visible || HiddenLights).Strict();
    internal bool IsLit => Sun.IsSome || Skylight.IsSome || !Shining.IsEmpty;

    // --- [SURFACES]

    public bool Materials { get; init; } = true;
    public bool HasProceduralTextures { get; init; }
    public bool BakesTextures { get; init; } = true;

    // --- [SHADOWS]

    public double Shadows { get; init; } = 1d;
    public bool IgnoresShadowIntensity { get; init; }

    // --- [COLOR]

    public float ColorGamma { get; init; } = 1f;
    public float TextureGamma { get; init; } = 1f;
    public float OutputGamma { get; init; } = 1f;
    public Option<EffectEntry> ToneMapper { get; init; }
    public Seq<EffectEntry> Effects { get; init; }

    // --- [READS]

    public static IO<PictureLighting> Of(RhinoDoc doc, Option<RenderSettingsSource> settings = default, Renderer renderer = default)
        => IO.lift(() => new PictureLighting {
            EnabledLights = toSeq(Conversions.Rows(doc.Lights)
                .Filter(static row => !row.IsDeleted && row.LightGeometry.IsEnabled).OrderBy(static row => row.Id))
                .Map(static row => (row.Id, row.Visible, row.LightGeometry.ShadowIntensity, Lights.AppearanceKey(row.LightGeometry))).Strict(),
            HasProceduralTextures = Contents.Worn(doc).Exists(static material =>
                Contents.Tree(material).Exists(static content => content is RenderTexture texture && !texture.IsImageBased())),
        }).Bind(model => model.Rendered(doc, settings.IfNone(() => doc), renderer)).OnMainThread;

    public IO<PictureLighting> Rendered(RhinoDoc doc, RenderSettingsSource settings, Renderer renderer)
        => (from drawn in renderer.Id
            from cycles in CyclesSettings.PlugInId.Map(id => id == drawn) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(value: false))
            from effects in EffectList.Read(settings)
            from lit in RenderSettingsSource.Read(settings, held => Rendered(doc, held, cycles, effects))
            select lit).OnMainThread;

    private IO<PictureLighting> Rendered(RhinoDoc doc, RenderSettings settings, bool cycles, Seq<EffectEntry> effects) {
        Seq<EffectEntry> running = effects.Filter(static effect => effect.Runs).Strict();
        return (from sun in use(() => settings.Sun)
                from skylight in use(() => settings.Skylight)
                from ground in use(() => settings.GroundPlane)
                from flow in use(() => settings.LinearWorkflow)
                from lit in IO.lift(() => this with {
                    Sun = Conversions.Present(sun.Enabled, sun).Map(static held => (-held.Vector, held.Intensity, Conversions.Present(!held.ManualControlOn, held).Map(SunSite.Moment))),
                    Skylight = Conversions.Present(skylight.Enabled, RenderSettings.EnvironmentUsage.Skylighting).Map(Environment),
                    Reflection = Environment(RenderSettings.EnvironmentUsage.Reflection),
                    Behind = settings.BackgroundStyle,
                    Background = ContentKeys.Of(nameof(Background), key => key.Integer((int)settings.BackgroundStyle).Integer(Environment(RenderSettings.EnvironmentUsage.Background))
                        .Flag(settings.TransparentBackground).Flag(settings.ScaleBackgroundToFit)),
                    Ground = Conversions.Present(ground.Enabled, ground).Map(plane => (plane.ShadowOnly, Conversions.Present(!plane.AutoAltitude, plane.Altitude),
                        Conversions.Present(!plane.ShadowOnly, plane).Map(surface => ContentKeys.Of(nameof(GroundPlane.MaterialInstanceId), key => key.Id(surface.MaterialInstanceId)
                            .Integer(Optional(doc.RenderMaterials.Find(surface.MaterialInstanceId)).Map(static held => held.RenderHash).IfNone(0u))
                            .Flag(surface.ShowUnderside).Number(surface.TextureRotation)
                            .Rows(Seq(surface.TextureSize, surface.TextureOffset), static (hash, pair) => hash.Number(pair.X).Number(pair.Y)))))),
                    HiddenLights = settings.UseHiddenLights,
                    Ambient = cycles ? Color.Black : settings.AmbientLight,
                    IgnoresShadowIntensity = cycles,
                    ColorGamma = Gamma(flow.PreProcessGamma, flow.PreProcessGammaOn && flow.PreProcessColors),
                    TextureGamma = Gamma(flow.PreProcessGamma, flow.PreProcessGammaOn && flow.PreProcessTextures),
                    OutputGamma = Gamma(flow.PostProcessGamma, flow.PostProcessGammaOn && !effects.Exists(static effect => effect.Id == PostEffectUuids.Gamma && !effect.Runs)),
                    ToneMapper = running.Find(static effect => effect.Stage is PostEffectType.ToneMapping && effect.Id != PostEffectUuids.ToneMapper_Clamp),
                    Effects = running.Filter(static effect => effect.Stage is not PostEffectType.ToneMapping
                        && effect.Id != PostEffectUuids.Gamma && effect.Id != PostEffectUuids.Dithering && !s_noiseRemoval.Contains(effect.Id)).Strict(),
                })
                select lit).Bracket();

        UInt128 Environment(RenderSettings.EnvironmentUsage usage) {
            Guid id = settings.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.ForRendering);
            return ContentKeys.Of(nameof(RenderEnvironment), key => key.Id(id)
                .Integer(Optional(doc.RenderEnvironments.Find(id)).Map(static held => held.RenderHash).IfNone(0u))
                .Rows(id == Guid.Empty ? Seq(settings.BackgroundColorTop, settings.BackgroundColorBottom) : [], static (hash, color) => hash.Integer(color.ToArgb())));
        }
    }

    private static float Gamma(float gamma, bool applies) => applies ? gamma : 1f;

    // --- [VIEWS]

    public IO<Seq<PictureLighting>> Shown(RhinoDoc doc, ViewportSet views)
        => Viewports.Resolve(doc, views).Bind(ports => ports.Filter(static port => port.Detail.IsSome || port.View is not RhinoPageView).ChooseM(Seen)).Bracket().OnMainThread;

    private IO<Option<PictureLighting>> Seen(ViewportRef port)
        => (from mode in use(Calls.Of(() => port.Viewport.DisplayMode))
            from style in ViewportStyle.Read(mode)
            from raytraced in mode.Id == DisplayModeDescription.RaytracedId ? IO.pure(Some(value: true))
                : Conversions.Present(mode.DisplayAttributes.RealtimeDisplayId).Traverse(static id => DisplayModes.With(DisplayModeDescription.RaytracedId,
                    traced => IO.lift(() => traced.DisplayAttributes.RealtimeDisplayId == id))).As()
            select Conversions.Present(raytraced.IsSome || style.Front.Source != Some(ViewportFaceSource.Culled),
                Through(style, raytraced.Map(cycles => (port.View.RealtimeDisplayMode is not { PostEffectsOn: false }, cycles))) with {
                    View = new LightingView(port.Target, port.View is RhinoPageView page ? $"{page.PageName}: {port.Viewport.Name}" : port.Viewport.Name,
                        (mode.Id, mode.LocalName), raytraced.IsSome),
                })).Bracket();

    public PictureLighting Through(ViewportStyle style, Option<(bool Effects, bool Raytraced)> realtime = default) {
        (ViewportLinearWorkflow flow, bool effects, bool raytraced) = (style.LinearWorkflow, realtime.Exists(static drawn => drawn.Effects), realtime.Exists(static drawn => drawn.Raytraced));
        bool own = !raytraced && flow.Source == Some(DisplayPipelineAttributes.LinearWorkflowUsages.Custom);
        bool lit = style.Lighting.Scheme == Some(DisplayPipelineAttributes.LightingSchema.SceneLighting);
        bool materials = realtime.IsSome || style.Front.Source == Some(ViewportFaceSource.RenderMaterial);
        bool casts = style.Shadows.Visible.IfNone(noneValue: false) && style.Shadows.Casting.IfNone(noneValue: false);
        return this with {
            LitByModel = lit,
            Sun = Sun.Filter(_ => lit),
            Skylight = Skylight.Filter(_ => lit),
            EnabledLights = lit ? EnabledLights : [],
            HiddenLights = style.Lighting.HiddenLights.IfNone(noneValue: false) || (HiddenLights && materials),
            LightColors = realtime.IsSome || style.Lighting.LightColors.IfNone(noneValue: true),
            Ambient = realtime.IsSome ? Ambient : style.Lighting.Ambient.IfNone(Ambient),
            Background = Background.Filter(_ => style.Background.Source == Some(DisplayPipelineAttributes.FrameBufferFillMode.Renderer))
                .Map(key => style.Background.Renderer.Filter(stated => stated is not RendererBackground.ByDocument && (BackgroundStyle)stated != Behind)
                    .Map(stated => ContentKeys.Of(nameof(RendererBackground), hash => hash.Integer(key).Integer((int)stated))).IfNone(key)),
            Ground = style.GroundPlane.Source == Some(DisplayPipelineAttributes.GroundPlaneUsages.Custom)
                ? style.GroundPlane.Visible.Filter(identity).Map(_ => (style.GroundPlane.ShadowOnly.IfNone(noneValue: false),
                    style.GroundPlane.Altitude.Filter(_ => !style.GroundPlane.AutomaticAltitude.IfNone(noneValue: false)), Option<UInt128>.None))
                : Ground,
            Materials = materials,
            BakesTextures = realtime.IsSome || style.Shading.BakeTextures.IfNone(noneValue: false),
            Shadows = (realtime.IsSome, casts) switch {
                (true, _) => 1d,
                (false, true) => style.Shadows.Intensity.Map(static percent => percent / 100d).IfNone(1d),
                (false, false) => 0d,
            },
            IgnoresShadowIntensity = raytraced,
            ColorGamma = own ? Gamma(flow.InputGamma.IfNone(1f), flow.InputColors.IfNone(noneValue: false)) : ColorGamma,
            TextureGamma = own ? Gamma(flow.InputGamma.IfNone(1f), flow.InputTextures.IfNone(noneValue: false)) : TextureGamma,
            OutputGamma = own ? Gamma(flow.OutputGamma.IfNone(1f), flow.OutputImage.IfNone(noneValue: false) && style.Rendering.PostGamma.IfNone(noneValue: true)) : OutputGamma,
            ToneMapper = ToneMapper.Filter(_ => effects),
            Effects = effects ? Effects : [],
        };
    }

    // --- [COMPARISON]

    public ViewportStyle Style => toSeq(LightingAspect.Items).Choose(static aspect => aspect.Follow).Fold(new ViewportStyle(), (style, follow) => style + follow(this));

    public Seq<LightingDifference> Differences(params Seq<PictureLighting> rendered) {
        string name = View.Map(static view => view.Name).IfNone(static () => LocalText.Of("The model").Local);
        Seq<LightingDifference> found = toSeq(LightingAspect.Items).Choose(aspect => Differing(aspect, name, rendered)).Strict();
        return found.Find(static difference => difference.Aspect.Decides).Map(static difference => Seq(difference)).IfNone(found);
    }

    private Option<LightingDifference> Differing(LightingAspect aspect, string name, Seq<PictureLighting> rendered) {
        Seq<(int Render, string Statement)> told = rendered.Map((lighting, index) => aspect.Compare(name, this, lighting).Map(statement => (index, statement))).Somes().Strict();
        return told.Head.Map(first => new LightingDifference(aspect, told.ForAll(row => string.Equals(row.Statement, first.Statement, StringComparison.Ordinal))
            ? first.Statement : LocalText.Of("{0}. {1} renders differ in this, each in its own way", first.Statement, told.Count).Local, told.Map(static row => row.Render).Strict()));
    }

    public Option<(string Caption, IO<Unit> Run)> Matching(RhinoDoc doc, LightingAspect aspect, PictureLighting rendered)
        => View.Map(view => aspect.Follow.Filter(_ => !aspect.Decides).Map(follow => follow(rendered)).Match(
            Some: style => Undoable(doc, LocalText.Of("Let display mode {0} follow the model", view.Mode.Name),
                DisplayModes.Style(view.Mode.Id).Map(held => held - (held + style)), held => DisplayModes.Edit([view.Mode.Id], held), style),
            None: () => (aspect.Decides, view.Realtime && aspect != LightingAspect.LightShadows) switch {
                (true, _) => Drawn(doc, view, LocalText.Of("Show {0} in Rendered", view.Name), DisplayModeDescription.RenderedId),
                (false, false) => Drawn(doc, view, LocalText.Of("Show {0} in Raytraced", view.Name), DisplayModeDescription.RaytracedId),
                (false, true) => Undoable(doc, LocalText.Of("Turn on post effects in {0}", view.Name),
                    Viewports.With(doc, view.Target, static port => IO.lift(() => port.View.RealtimeDisplayMode is { PostEffectsOn: true })),
                    on => Viewports.With(doc, view.Target, port => IO.lift(() => Optional(port.View.RealtimeDisplayMode).Iter(drawn => drawn.PostEffectsOn = on))), next: true),
            }));

    private static (string Caption, IO<Unit> Run) Drawn(RhinoDoc doc, LightingView view, LocalizeStringPair caption, Guid mode) {
        Preference<Guid> held = DisplayModes.Of(doc, view.Target);
        return Undoable(doc, caption, held.Read, held.Write, mode);
    }

    private static (string Caption, IO<Unit> Run) Undoable<T>(RhinoDoc doc, LocalizeStringPair caption, IO<T> read, Func<T, IO<Unit>> write, T next)
        => (caption.Local, UndoRecords.Write(doc, caption.Local, read, write, next, Delivery.Posted));
}
