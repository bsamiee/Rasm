using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Environments {

    // --- [INTENSITY]

    private static readonly Seq<string> s_gainParameters = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

    public static Preference<double> Intensity(RenderEnvironment lighting)
        => Preference.Of(
            from texture in Lit(lighting)
            from gain in Gain(texture)
            select gain.Value,
            intensity => Lit(lighting).Bind(texture => Contents.Edit(texture, RenderContent.ChangeContexts.Program, [Gained(intensity)])).Map(unit),
            Some(Subscriptions.On<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
                .Choose(args => Conversions.Present(Optional(lighting.FirstChild).Exists(child => child.Id == args.Content?.Id), unit))));

    private static IO<RenderContent> Lit(RenderEnvironment lighting)
        => IO.lift(() => Conversions.Required(lighting.FirstChild, subject: (lighting.Id, nameof(RenderContent.FirstChild))));

    private static IO<(string Parameter, double Value)> Gain(RenderContent texture)
        => s_gainParameters.FoldM(Option<(string Parameter, double Value)>.None, (found, parameter) => found.IsSome
                ? IO.pure(found)
                : ContentField.GetParameter<double>(texture, parameter).Map(gain => gain.Map(value => (Parameter: parameter, Value: value))))
            .Bind(found => IO.lift(() => Conversions.Required(found, subject: (texture.Id, s_gainParameters))));

    private static Step<RenderContent> Gained(double intensity)
        => Step.Derived<RenderContent>(texture =>
            from gain in Gain(texture)
            from written in ContentField.SetParameter(texture, gain.Parameter, intensity)
            select texture);

    // --- [LIGHTING]

    public static IO<UInt128> LightingKey(RhinoDoc doc)
        => RenderSettingsSource.Read(doc, static scope =>
            (from sun in use(() => scope.Settings.Sun)
             from skylight in use(() => scope.Settings.Skylight)
             from environment in IO.lift(() => Optional(scope.Settings.RenderEnvironment(RenderSettings.EnvironmentUsage.Skylighting, RenderSettings.EnvironmentPurpose.ForRendering))
                 .Map(static lit => lit.RenderHash))
             select (Sun: sun.Hash, Skylight: skylight.Enabled, Shadow: skylight.ShadowIntensity, Environment: environment)).Bracket())
        .Bind(sky => IO.lift(() => ContentKeys.Of("render-environment", stream => stream
            .Rows(Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted).Map(static row => (row.Id, Light: row.LightGeometry)).Strict(), static (held, row) => held
                .Id(row.Id).Integer((int)row.Light.LightStyle).Integer(row.Light.IsEnabled ? 1 : 0).Integer(row.Light.Diffuse.ToArgb())
                .Number(row.Light.Intensity).Number(row.Light.PowerWatts).Number(row.Light.SpotAngleRadians).Number(row.Light.HotSpot).Number(row.Light.ShadowIntensity)
                .Rows(Seq(new Vector3d(row.Light.Location), row.Light.Direction, row.Light.Length, row.Light.Width, row.Light.AttenuationVector), static (axes, axis) => axes.Number(axis.X).Number(axis.Y).Number(axis.Z)))
            .Integer(sky.Sun)
            .Integer(sky.Skylight ? 1 : 0)
            .Number(sky.Shadow)
            .Rows(sky.Environment.ToSeq(), static (held, hash) => held.Integer(hash)))));

    // --- [PHYSICAL_SKY]

    public static IO<Guid> AddPhysicalSky(RhinoDoc doc, string name, bool useDocumentSun, double intensity)
        => Products.Transfer(() => RenderContentType.NewContentFromTypeId(ContentUuids.BasicEnvironmentType, doc) as RenderEnvironment, created =>
            from slot in IO.lift(() => created.TextureChildSlotName)
            from named in Contents.Edit(created, RenderContent.ChangeContexts.Program, [
                Step.Then<RenderContent>(content => {
                    content.SetName(name, renameEvents: false, ensureNameUnique: false);
                    return content;
                }),
                Contents.Child(() => RenderContentType.NewContentFromTypeId(ContentUuids.PhysicalSkyTextureType, doc), slot)])
            from texture in IO.lift(() => Conversions.Required(created.FindChild(slot), subject: (created.Id, slot)))
            from configured in Contents.Edit(texture, RenderContent.ChangeContexts.Program, [
                Step.Derived<RenderContent>(sky => ContentField.SetParameter(sky, "use-document-sun", useDocumentSun).Map(_ => sky)),
                Gained(intensity)])
            from attached in Contents.Attach(doc, created)
            select created.Id);
}
