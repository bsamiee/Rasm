using Rasm.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EnvironmentUse(RenderSettings.EnvironmentUsage Usage, Option<Guid> Content, bool Overrides);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderEnvironments {

    // --- [USES]

    public static IO<Seq<EnvironmentUse>> Read(RenderSettingsSource source, RenderSettings.EnvironmentPurpose purpose)
        => RenderSettingsSource.Read(source, settings => IO.lift(() => toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>())
            .Map(usage => new EnvironmentUse(usage, Conversions.Present(settings.RenderEnvironmentId(usage, purpose)), settings.RenderEnvironmentOverride(usage)))
            .Strict()));

    public static IO<Unit> Write(RenderSettingsSource source, params Seq<EnvironmentUse> uses)
        => RenderSettingsSource.Edit(source, uses.Map(static row => Step.Write<RenderSettings>(settings =>
            from valid in IO.lift(Fault.Unless(Enum.IsDefined(row.Usage) && row.Content.ForAll(static id => id != Guid.Empty)
                && (row.Usage is RenderSettings.EnvironmentUsage.Background || !row.Overrides || row.Content.IsSome), RhinoReason.Invalid, row))
            from assigned in IO.lift(() => settings.SetRenderEnvironmentId(row.Usage, Conversions.Unset(row.Content)))
            from enabled in IO.lift(() => settings.SetRenderEnvironmentOverride(row.Usage, row.Overrides))
            select unit)));

    // --- [INTENSITY]

    public static Preference<double> Intensity(RenderEnvironment environment, Option<Seq<string>> parameters = default)
        => Preference.Of(
            Gain(environment, parameters).Map(static gain => gain.Value),
            intensity => Gain(environment, parameters)
                .Bind(gain => Contents.Edit(gain.Texture, RenderContent.ChangeContexts.Program,
                    Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write(gain.Parameter, intensity))))
                .Map(static _ => unit),
            Some(HostEvent.Of<RenderContentChangedEventArgs>(static handler => RenderContent.ContentChanged += handler, static handler => RenderContent.ContentChanged -= handler)
                .Choose(args => Optional(args.Content).Filter(content => Optional(environment.FirstChild).Exists(child => child.Id == content.Id)).Map(static _ => unit))));

    private static IO<(RenderContent Texture, string Parameter, double Value)> Gain(RenderEnvironment environment, Option<Seq<string>> named)
        => from texture in IO.lift(() => Conversions.Required(environment.FirstChild, subject: (environment.Id, nameof(RenderContent.FirstChild))))
           from gain in Contents.Gain(texture, named)
           select (texture, gain.Parameter, gain.Value);

    // --- [KEYS]

    public static IO<UInt128> Key(RhinoDoc doc)
        => RenderSettingsSource.Read(doc, settings => (
            from sun in use(() => settings.Sun)
            from skylight in use(() => settings.Skylight)
            from ground in use(() => settings.GroundPlane)
            from workflow in use(() => settings.LinearWorkflow)
            select ContentKeys.Of(nameof(RenderEnvironments), stream => stream
                .Integer((int)settings.BackgroundStyle).Integer(workflow.Hash)
                .Integer(settings.AmbientLight.ToArgb()).Integer(Convert.ToInt32(settings.UseHiddenLights))
                .Integer(sun.Hash).Integer(Convert.ToInt32(skylight.Enabled)).Number(skylight.ShadowIntensity)
                .Integer(Convert.ToInt32(ground.Enabled)).Integer(Convert.ToInt32(ground.AutoAltitude))
                .Integer(Convert.ToInt32(ground.ShadowOnly)).Integer(Convert.ToInt32(ground.ShowUnderside))
                .Number(ground.Altitude).Id(ground.MaterialInstanceId).Number(ground.TextureRotation)
                .Number(ground.TextureSize.X).Number(ground.TextureSize.Y).Number(ground.TextureOffset.X).Number(ground.TextureOffset.Y)
                .Rows(Optional(doc.RenderMaterials.Find(ground.MaterialInstanceId)).ToSeq(), static (held, material) => held.Integer(material.RenderHash))
                .Rows(toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>()), (held, usage) => held
                    .Integer((int)usage).Id(settings.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.ForRendering))
                    .Rows(Optional(settings.RenderEnvironment(usage, RenderSettings.EnvironmentPurpose.ForRendering)).ToSeq(),
                        static (key, environment) => key.Integer(environment.RenderHash)))
                .Rows(toSeq(Conversions.Rows(doc.Lights).AsEnumerable().Where(static row => !row.IsDeleted).OrderBy(static row => row.Id)),
                    static (held, row) => held.Id(row.Id).Integer(Convert.ToInt32(row.Visible)).Integer(Lights.AppearanceKey(row.LightGeometry))))).Bracket());
}
