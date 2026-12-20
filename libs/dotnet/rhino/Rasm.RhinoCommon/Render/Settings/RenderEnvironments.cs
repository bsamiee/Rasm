using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EnvironmentUse(RenderSettings.EnvironmentUsage Usage, Option<Guid> Content, bool Overrides);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderEnvironments {

    // --- [USES]

    public static IO<Seq<EnvironmentUse>> Read(RenderSettingsSource source, RenderSettings.EnvironmentPurpose purpose)
        => RenderSettingsSource.Read(source, settings => IO.lift(() => Assigned(settings, purpose)
            .Map(row => new EnvironmentUse(row.Usage, Conversions.Present(row.Id), settings.RenderEnvironmentOverride(row.Usage)))
            .Strict()));

    public static IO<Unit> Write(RenderSettingsSource source, params Seq<EnvironmentUse> uses)
        => IO.lift(() => uses.Traverse(static row => Fault.Unless(
                Enum.IsDefined(row.Usage) && row.Content.ForAll(static id => id != Guid.Empty)
                    && (row.Usage is RenderSettings.EnvironmentUsage.Background || !row.Overrides || row.Content.IsSome),
                RhinoReason.Invalid, row).Map(_ => row)).As())
            .Bind(valid => RenderSettingsSource.Edit(source, valid.Map(static row => Step.Write<RenderSettings>(settings =>
                IO.lift(() => settings.SetRenderEnvironmentId(row.Usage, Conversions.Unset(row.Content))) >> Enabled(settings, row)))));

    private static IO<Unit> Enabled(RenderSettings settings, EnvironmentUse row)
        => row.Usage is RenderSettings.EnvironmentUsage.Background
            ? IO.lift(() => ignore(settings.BackgroundStyle = (row.Overrides, settings.BackgroundStyle) switch {
                (true, _) => BackgroundStyle.Environment,
                (false, BackgroundStyle.Environment) => BackgroundStyle.SolidColor,
                (_, var style) => style,
            }))
            : IO.lift(() => settings.SetRenderEnvironmentOverride(row.Usage, row.Overrides));

    // --- [INTENSITY]

    public static Preference<double> Intensity(RenderEnvironment environment, Option<Seq<string>> parameters = default)
        => Preference.Of(
            Gain(environment, parameters).Map(static gain => gain.Value),
            intensity => Gain(environment, parameters)
                .Bind(gain => Contents.Edit(gain.Texture, RenderContent.ChangeContexts.Program,
                    Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write(gain.Parameter, intensity))))
                .Map(static _ => unit),
            Some(HostEvent.Of<RenderContentChangedEventArgs>(static handler => RenderContent.ContentChanged += handler, static handler => RenderContent.ContentChanged -= handler)
                .Choose(args => Optional(args.Content)
                    .Filter(content => content.Id == environment.Id || Texture(environment).Exists(child => child.Id == content.Id)).Map(static _ => unit))));

    private static IO<(RenderContent Texture, string Parameter, double Value)> Gain(RenderEnvironment environment, Option<Seq<string>> named)
        => from texture in IO.lift(() => Texture(environment).ToFin(Fault.Of(RhinoReason.Missing, environment.Id)))
           from gain in Contents.Gain(texture, named)
           select (texture, gain.Parameter, gain.Value);

    private static Option<RenderContent> Texture(RenderEnvironment environment)
        => Optional(environment.FindChild(environment.TextureChildSlotName));

    // --- [KEYS]

    internal static Seq<(RenderSettings.EnvironmentUsage Usage, Guid Id)> Assigned(RenderSettings settings, RenderSettings.EnvironmentPurpose purpose = RenderSettings.EnvironmentPurpose.ForRendering)
        => toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>()).Map(usage => (usage, settings.RenderEnvironmentId(usage, purpose)));

    internal static Seq<(Guid Id, Option<RenderEnvironment> Environment)> ForRendering(RhinoDoc doc, RenderSettings settings)
        => Assigned(settings).Map(row => (row.Id, Conversions.Present(row.Id).Bind(content => Optional(doc.RenderEnvironments.Find(content)))));

    public static IO<UInt128> Key(RhinoDoc doc)
        => RenderSettingsSource.Read(doc, settings => (
            from sun in use(() => settings.Sun)
            from skylight in use(() => settings.Skylight)
            from ground in use(() => settings.GroundPlane)
            from workflow in use(() => settings.LinearWorkflow)
            select ContentKeys.Of(nameof(RenderEnvironments), stream => stream
                .Integer((int)settings.BackgroundStyle).Integer(workflow.Hash).Integer(Convert.ToInt32(settings.TransparentBackground))
                .Integer(settings.BackgroundColorTop.ToArgb()).Integer(settings.BackgroundColorBottom.ToArgb())
                .Integer(Convert.ToInt32(settings.ScaleBackgroundToFit))
                .Integer(settings.AmbientLight.ToArgb()).Integer(Convert.ToInt32(settings.UseHiddenLights))
                .Integer(sun.Hash).Integer(Convert.ToInt32(skylight.Enabled)).Number(skylight.ShadowIntensity)
                .Integer(Convert.ToInt32(ground.Enabled)).Integer(Convert.ToInt32(ground.AutoAltitude))
                .Integer(Convert.ToInt32(ground.ShadowOnly)).Integer(Convert.ToInt32(ground.ShowUnderside))
                .Number(ground.Altitude).Id(ground.MaterialInstanceId).Number(ground.TextureRotation)
                .Number(ground.TextureSize.X).Number(ground.TextureSize.Y).Number(ground.TextureOffset.X).Number(ground.TextureOffset.Y)
                .Rows(Optional(doc.RenderMaterials.Find(ground.MaterialInstanceId)).ToSeq(), static (held, material) => held.Integer(material.RenderHash))
                .Rows(ForRendering(doc, settings), static (held, row) => held.Id(row.Id)
                    .Rows(row.Environment.ToSeq(), static (key, environment) => key.Integer(environment.RenderHash)))
                .Rows(toSeq(Conversions.Rows(doc.Lights).AsEnumerable().Where(static row => !row.IsDeleted).OrderBy(static row => row.Id)),
                    static (held, row) => held.Id(row.Id).Integer(Convert.ToInt32(row.Visible)).Integer(Lights.AppearanceKey(row.LightGeometry))))).Bracket());
}
