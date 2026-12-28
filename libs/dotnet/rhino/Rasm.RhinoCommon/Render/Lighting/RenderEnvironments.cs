using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EnvironmentUse(RenderSettings.EnvironmentUsage Usage, Option<Guid> Content, bool Overrides) {
    public Option<BackgroundStyle> Style { get; init; }

    internal static EnvironmentUse Of(RenderSettings settings, RenderSettings.EnvironmentUsage usage, RenderSettings.EnvironmentPurpose purpose)
        => new(usage, Conversions.Present(settings.RenderEnvironmentId(usage, purpose)), settings.RenderEnvironmentOverride(usage)) {
            Style = Conversions.Present(usage is RenderSettings.EnvironmentUsage.Background, settings.BackgroundStyle),
        };

    public Fin<Step<RenderSettings>> Chosen
        => Fault.Unless(Enum.IsDefined(Usage) && Content.ForAll(static id => id != Guid.Empty)
                && (Usage is RenderSettings.EnvironmentUsage.Background || !Overrides || Content.IsSome),
            RhinoReason.Invalid, this).Map(_ => Step.Write<RenderSettings>(Applied));

    internal IO<Unit> Applied(RenderSettings settings)
        => IO.lift(() => settings.SetRenderEnvironmentId(Usage, Conversions.Unset(Content))) >>
            (Usage is RenderSettings.EnvironmentUsage.Background
                ? IO.lift(() => ignore(settings.BackgroundStyle = (Overrides, Style.IfNone(settings.BackgroundStyle)) switch {
                    (true, _) => BackgroundStyle.Environment,
                    (false, BackgroundStyle.Environment) => BackgroundStyle.SolidColor,
                    (_, var style) => style,
                }))
                : IO.lift(() => settings.SetRenderEnvironmentOverride(Usage, Overrides)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderEnvironments {

    // --- [USES]

    internal static Seq<RenderSettings.EnvironmentUsage> Usages { get; } = toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>());

    public static IO<Seq<EnvironmentUse>> Read(RenderSettingsSource source, RenderSettings.EnvironmentPurpose purpose = RenderSettings.EnvironmentPurpose.Standard)
        => RenderSettingsSource.Read(source, settings => IO.lift(() => Usages.Map(usage => EnvironmentUse.Of(settings, usage, purpose)).Strict()));

    public static IO<Unit> Write(RenderSettingsSource source, params Seq<EnvironmentUse> uses)
        => IO.lift(uses.Traverse(static row => row.Chosen).As()).Bind(steps => RenderSettingsSource.Edit(source, steps));

    public static Step<RenderSettings> Throughout(Guid environment)
        => Step.Write<RenderSettings>(settings => Usages.IterM(usage => new EnvironmentUse(usage, Some(environment), Overrides: true).Applied(settings)));

    // --- [INTENSITY]

    private static readonly Seq<string> s_gains = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

    public static Preference<double> Intensity(RenderEnvironment environment, Option<Seq<string>> parameters = default)
        => Preference.Of(
            Gain(environment, parameters).Map(static gain => gain.Value),
            intensity => Gain(environment, parameters)
                .Bind(gain => Contents.Write(gain.Texture, (gain.Parameter, intensity)))
                .Map(static _ => unit),
            Some(HostEvent.Of<RenderContentChangedEventArgs>(static handler => RenderContent.ContentChanged += handler, static handler => RenderContent.ContentChanged -= handler)
                .Choose(args => Optional(args.Content)
                    .Filter(content => content.Id == environment.Id || Texture(environment).Exists(child => child.Id == content.Id)).Map(static _ => unit))));

    private static IO<(RenderContent Texture, string Parameter, double Value)> Gain(RenderEnvironment environment, Option<Seq<string>> named)
        => from texture in IO.lift(() => Texture(environment).ToFin(Fault.Of(RhinoReason.Missing, environment.Id)))
           let parameters = named.IfNone(s_gains)
           from held in parameters.MapM(parameter => texture.ReadParameter<double>(parameter).Map(value => value.Map(found => (Texture: texture, Parameter: parameter, Value: found))))
           from gain in IO.lift(Conversions.Required(held.Somes().Head, subject: (texture.Id, parameters)))
           select gain;

    private static Option<RenderContent> Texture(RenderEnvironment environment)
        => Optional(environment.FindChild(environment.TextureChildSlotName));

    // --- [ASSIGNED]

    internal static Seq<(RenderSettings.EnvironmentUsage Usage, Guid Id)> Assigned(RenderSettings settings, RenderSettings.EnvironmentPurpose purpose = RenderSettings.EnvironmentPurpose.ForRendering)
        => Usages.Map(usage => (usage, settings.RenderEnvironmentId(usage, purpose)));

    internal static Seq<(Guid Id, Option<RenderEnvironment> Environment)> ForRendering(RhinoDoc doc, RenderSettings settings)
        => Assigned(settings).Map(row => (row.Id, Conversions.Present(row.Id).Bind(content => Optional(doc.RenderEnvironments.Find(content)))));
}
