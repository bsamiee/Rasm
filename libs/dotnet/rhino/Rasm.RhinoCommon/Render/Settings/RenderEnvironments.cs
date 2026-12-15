using Rasm.Data;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EnvironmentUse(RenderSettings.EnvironmentUsage Usage, Option<Guid> Content, bool Overrides);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderEnvironments {

    // --- [USES]

    public static IO<Seq<EnvironmentUse>> Read(RenderSettingsSource source, RenderSettings.EnvironmentPurpose purpose)
        => RenderSettingsSource.Read(source, scope => IO.lift(() => toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>())
            .Map(usage => new EnvironmentUse(usage, Conversions.Present(scope.Settings.RenderEnvironmentId(usage, purpose)), scope.Settings.RenderEnvironmentOverride(usage)))
            .Strict()));

    public static IO<Unit> Write(RenderSettingsSource source, params Seq<EnvironmentUse> uses)
        => RenderSettingsSource.Edit(source, uses.Bind(static row => Seq(
            Step.Write<RenderSettings>(settings => IO.lift(() => settings.SetRenderEnvironmentId(row.Usage, Conversions.Unset(row.Content)))),
            Step.Write<RenderSettings>(settings => IO.lift(() => settings.SetRenderEnvironmentOverride(row.Usage, row.Overrides))))));

    // --- [INTENSITY]

    private static readonly Seq<string> s_gains = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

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
           let parameters = named.IfNone(s_gains)
           from found in parameters.MapM(parameter => new ParameterOwner.Content(texture).Read<double>(parameter).Map(value => value.Map(held => (Parameter: parameter, Value: held))))
           from gain in IO.lift(Conversions.Required(found.Somes().Head, subject: (texture.Id, parameters)))
           select (texture, gain.Parameter, gain.Value);

    // --- [KEYS]

    public static IO<UInt128> Key(RhinoDoc doc)
        => from sky in RenderSettingsSource.Read(doc, static scope => (
               from sun in use(() => scope.Settings.Sun)
               from skylight in use(() => scope.Settings.Skylight)
               from environment in IO.lift(() => Optional(scope.Settings.RenderEnvironment(RenderSettings.EnvironmentUsage.Skylighting, RenderSettings.EnvironmentPurpose.ForRendering))
                   .Map(static lit => lit.RenderHash))
               select (Sun: sun.Hash, Skylight: skylight.Enabled, Shadow: skylight.ShadowIntensity, Environment: environment)).Bracket())
           from lights in IO.lift(() => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted).Map(static row => (row.Id, Light: row.LightGeometry)).Strict())
           select ContentKeys.Of("render-environment", stream => stream
               .Rows(lights, static (held, row) => held
                   .Id(row.Id).Integer((int)row.Light.LightStyle).Integer(Convert.ToInt32(row.Light.IsEnabled)).Integer(row.Light.Diffuse.ToArgb())
                   .Number(row.Light.Intensity).Number(row.Light.PowerWatts).Number(row.Light.SpotAngleRadians).Number(row.Light.HotSpot).Number(row.Light.ShadowIntensity)
                   .Rows(Seq(new Vector3d(row.Light.Location), row.Light.Direction, row.Light.Length, row.Light.Width, row.Light.AttenuationVector),
                       static (axes, axis) => axes.Number(axis.X).Number(axis.Y).Number(axis.Z)))
               .Integer(sky.Sun)
               .Integer(Convert.ToInt32(sky.Skylight))
               .Number(sky.Shadow)
               .Rows(sky.Environment.ToSeq(), static (held, hash) => held.Integer(hash)));
}
