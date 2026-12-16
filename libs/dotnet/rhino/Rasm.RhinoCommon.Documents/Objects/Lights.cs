using System.Drawing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ColorFilter {
    public double Red { get; }
    public double Green { get; }
    public double Blue { get; }

    public Unicolour Light => Lights.Peaked(new Unicolour(ColourSpace.RgbLinear, Red, Green, Blue));

    [MethodShape]
    public static Fin<ColorFilter> Validated(double red, double green, double blue)
        => Fault.Unless(double.Min(red, double.Min(green, blue)) >= 0d && double.Max(red, double.Max(green, blue)) is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (red, green, blue))
            .Map(_ => new ColorFilter(red, green, blue));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record LightShape {
    public sealed record PointLight(Point3d Location, double Radius, bool CameraRelative) : LightShape;

    public sealed record SpotLight(Point3d Location, Vector3d Direction, Angle Angle, double HotSpot, double Radius, bool CameraRelative) : LightShape;

    public sealed record DirectionalLight(Point3d Location, Vector3d Direction, Angle Angle, bool CameraRelative) : LightShape;

    public sealed record LinearLight(Point3d Location, Vector3d Length, Vector3d Width) : LightShape;

    public sealed record RectangularLight(Point3d Location, Vector3d Length, Vector3d Width, Vector3d Direction) : LightShape;

    public sealed record AmbientLight : LightShape;

    public LightStyle Style
        => this switch {
            PointLight point => point.CameraRelative ? LightStyle.CameraPoint : LightStyle.WorldPoint,
            SpotLight spot => spot.CameraRelative ? LightStyle.CameraSpot : LightStyle.WorldSpot,
            DirectionalLight directional => directional.CameraRelative ? LightStyle.CameraDirectional : LightStyle.WorldDirectional,
            LinearLight => LightStyle.WorldLinear,
            RectangularLight => LightStyle.WorldRectangular,
            AmbientLight => LightStyle.Ambient,
        };

    internal Action<Light> Writer
        => this switch {
            PointLight point => light => (light.Location, light.Radius) = (point.Location, point.Radius),
            SpotLight spot => light => (light.Location, light.Direction, light.SpotAngleRadians, light.HotSpot, light.Radius) =
                (spot.Location, spot.Direction, spot.Angle.Radians.ToDouble(), spot.HotSpot, spot.Radius),
            DirectionalLight directional => light => (light.Location, light.Direction, light.Radius) =
                (directional.Location, directional.Direction, directional.Angle.Degrees.ToDouble()),
            LinearLight linear => light => (light.Location, light.Length, light.Width) = (linear.Location, linear.Length, linear.Width),
            RectangularLight rectangular => light => (light.Location, light.Length, light.Width, light.Direction) =
                (rectangular.Location, rectangular.Length, rectangular.Width, rectangular.Direction),
            AmbientLight => static _ => { },
        };

    public static Fin<Option<LightShape>> Of(Light light)
        => Conversions.Known(light.LightStyle).Map(Option<LightShape> (style) => style switch {
            LightStyle.CameraPoint or LightStyle.WorldPoint => new PointLight(light.Location, light.Radius, light.CoordinateSystem is CoordinateSystem.Camera),
            LightStyle.CameraSpot or LightStyle.WorldSpot => new SpotLight(
                light.Location, light.Direction, Angle.FromRadians(Quantities.Exact(light.SpotAngleRadians)), light.HotSpot, light.Radius, light.CoordinateSystem is CoordinateSystem.Camera),
            LightStyle.CameraDirectional or LightStyle.WorldDirectional =>
                new DirectionalLight(light.Location, light.Direction, Angle.FromDegrees(Quantities.Exact(light.Radius)), light.CoordinateSystem is CoordinateSystem.Camera),
            LightStyle.WorldLinear => new LinearLight(light.Location, light.Length, light.Width),
            LightStyle.WorldRectangular => new RectangularLight(light.Location, light.Length, light.Width, light.Direction),
            LightStyle.Ambient => new AmbientLight(),
            LightStyle.None => None,
        });
}

public readonly union LightColor(Color, UnitsNet.Temperature, ColorFilter) {
    internal (Color Diffuse, double Gain) Emitted(float gamma)
        => this switch {
            Color diffuse => (diffuse, 1d),
            UnitsNet.Temperature temperature => Lights.Emitted(Lights.Peaked(new Unicolour(temperature.Kelvins.ToDouble())), gamma),
            ColorFilter filter => Lights.Emitted(filter.Light, gamma),
        };
}

public readonly union LightPower(Power, LuminousFlux, LuminousIntensity) {
    internal Action<Light> Writer
        => this switch {
            Power stated => light => light.PowerWatts = stated.Watts.ToDouble(),
            LuminousFlux flux => light => light.PowerLumens = flux.Lumens.ToDouble(),
            LuminousIntensity intensity => light => light.PowerCandela = intensity.Candela.ToDouble(),
        };

    internal readonly string Key
        => this switch {
            Power => nameof(Light.PowerWatts),
            LuminousFlux => nameof(Light.PowerLumens),
            LuminousIntensity => nameof(Light.PowerCandela),
        };

    public static Option<LightPower> Of(Light light)
        => Conversions.Present<LightPower>(light.PowerWatts > 0d, light.GetUserString(nameof(LightPower)) switch {
            nameof(Light.PowerLumens) => LuminousFlux.FromLumens(Quantities.Exact(light.PowerLumens)),
            nameof(Light.PowerCandela) => LuminousIntensity.FromCandela(Quantities.Exact(light.PowerCandela)),
            _ => Power.FromWatts(Quantities.Exact(light.PowerWatts)),
        });
}

public sealed record LightSpec(
    Option<string> Name, bool Enabled, LightShape Shape, LightColor Color, double Intensity, Option<LightPower> Power, double ShadowIntensity, Vector3d AttenuationVector) {
    public static Fin<Option<LightSpec>> Of(Light light)
        => LightShape.Of(light).Map(found => found.Map(shape => new LightSpec(
            Conversions.Present(light.Name), light.IsEnabled, shape, light.Diffuse, light.Intensity, LightPower.Of(light), light.ShadowIntensity, light.AttenuationVector)));

    public Step<Light> Written(float gamma)
        => Step.Then<Light>(light => IO.lift(() => Write(light, gamma))) with {
            Holds = Some<Func<Light, bool>>(light => {
                using GeometryBase copy = light.Duplicate();
                return copy is Light staged && EditStage.Archived<GeometryBase>(static held => held.Duplicate())(light, Write(staged, gamma));
            }),
        };

    private Light Write(Light light, float gamma) {
        (Color diffuse, double gain) = Color.Emitted(gamma);
        (light.Diffuse, light.LightStyle, light.Name, light.IsEnabled, light.Intensity, light.ShadowIntensity, light.AttenuationVector, light.PowerWatts) =
            (diffuse, Shape.Style, Conversions.Unset(Name), Enabled, Intensity * gain, ShadowIntensity, AttenuationVector, 0d);
        Shape.Writer(light);
        Power.Iter(held => held.Writer(light));
        _ = light.SetUserString(nameof(LightPower), Power.Map(static held => held.Key).ValueUnsafe());
        return light;
    }
}

public sealed record LightState(Guid Id, LightSpec Spec, bool Solo, string Description);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Lights {

    // --- [EMISSION]

    public static Unicolour Peaked(Unicolour light) => Scaled(Scaled(light).MapToRgbGamut());

    private static Unicolour Scaled(Unicolour light)
        => double.Abs(double.MaxMagnitude(light.RgbLinear.R, double.MaxMagnitude(light.RgbLinear.G, light.RgbLinear.B))) switch {
            0d => light,
            var peak => new Unicolour(light.Configuration, ColourSpace.RgbLinear, light.RgbLinear.R / peak, light.RgbLinear.G / peak, light.RgbLinear.B / peak),
        };

    internal static (Color Diffuse, double Gain) Emitted(Unicolour light, float gamma)
        => (Color4f.ApplyGamma(new Color4f((float)light.RgbLinear.R, (float)light.RgbLinear.G, (float)light.RgbLinear.B, 1f), 1f / gamma).AsSystemColor(),
            light.Xyz.Y switch {
                > 0d and var luminance => 1d / luminance,
                _ => 1d,
            });

    public static IO<float> PreProcessGamma(RhinoDoc doc)
        => (from settings in use(() => doc.RenderSettings)
            from flow in use(() => settings.LinearWorkflow)
            select flow.PreProcessColors ? flow.PreProcessGamma : 1f).Bracket();

    public static IO<Option<float>> PostProcessGamma(RhinoDoc doc)
        => (from settings in use(() => doc.RenderSettings)
            from flow in use(() => settings.LinearWorkflow)
            from effects in use(Products.Of(() => settings.PostEffects))
            from held in Products.Acquired(Products.Many(() => effects, required: false))
            select Conversions.Present(held.Exists(static data => data.Id == PostEffectUuids.Gamma && data.On && data.Shown), flow.PostProcessGamma)).Bracket();

    // --- [READS]

    public static IO<Seq<LightState>> Read(RhinoDoc doc)
        => use(() => new LightManagerSupportClient(doc.RuntimeSerialNumber))
            .Bind(client => IO.lift(() => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted)
                .Traverse(row => LightSpec.Of(row.LightGeometry)
                    .Map(found => found.Map(spec => new LightState(row.Id, spec, client.GetLightSolo(row.LightGeometry), client.LightDescription(row.LightGeometry)))))
                .As()
                .Map(static rows => rows.Somes().Strict())))
            .Bracket()
            .OnMainThread;

    public static IO<Seq<(string Slot, LightObject Light)>> Slotted(RhinoDoc doc, KeyName owner)
        => IO.lift(() => SlotKey(owner))
            .Bind(key => IO.lift(() => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted)
                .Choose(row => Conversions.Present(row.Attributes.GetUserString(key)).Map(slot => (Slot: slot, Light: row)))
                .Strict()))
            .OnMainThread;

    // --- [WRITES]

    public static IO<Guid> Put(RhinoDoc doc, Option<Guid> id, LightSpec spec, Option<ObjectAttributes> attributes = default)
        => PreProcessGamma(doc).Bind(gamma => id.Match(
            Some: held => Edited(doc, held, spec.Written(gamma)).Map(_ => held),
            None: () => Added(doc, spec.Written(gamma), attributes).Map(static added => added.Id)));

    public static IO<RowChanges> Reconcile(RhinoDoc doc, KeyName owner, Seq<(string Slot, LightSpec Spec)> lights)
        => (from gamma in PreProcessGamma(doc)
            from key in IO.lift(() => SlotKey(owner))
            from held in Slotted(doc, owner)
            from plan in IO.lift(() => RowPlan.Of(held, lights, static row => row.Slot, static light => light.Slot, StringComparer.Ordinal, Some(Prune.Delete)))
            from changes in plan.MapM(step => step switch {
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Create create =>
                    (from attributes in use(doc.CreateDefaultAttributes)
                     from keyed in Products.Accepted(() => attributes.SetUserString(key, create.Spec.Slot))
                     from added in Added(doc, create.Spec.Spec.Written(gamma), Some(attributes))
                     select new RowChanges { Created = [ComponentIdentity.Of(added)] }).Bracket(),
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Change change
                    when EditStage.Held(change.Row.Light.LightGeometry, [change.Spec.Spec.Written(gamma)]) => IO.pure(new RowChanges()),
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Change change =>
                    Edited(doc, change.Row.Light.Id, change.Spec.Spec.Written(gamma)).Map(_ => new RowChanges { Changed = [ComponentIdentity.Of(change.Row.Light)] }),
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Remove remove =>
                    from identity in IO.lift(() => ComponentIdentity.Of(remove.Row.Light))
                    from removed in Products.Accepted(() => doc.Lights.Delete(remove.Row.Light))
                    select new RowChanges { Removed = [identity] },
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Order => IO.pure(new RowChanges()),
            })
            select RowChanges.All(changes)).OnMainThread;

    private static IO<LightObject> Added(RhinoDoc doc, Step<Light> written, Option<ObjectAttributes> attributes)
        => (from staged in use(static () => new Light())
            from light in EditStage.InPlace<Light>().Apply(staged, [written])
            from index in IO.lift(() => Conversions.Present(doc.Lights.Add(light, attributes.ValueUnsafe())).ToFin(Fault.Of(RhinoReason.Declined, light.LightStyle)))
            select doc.Lights[index]).Bracket().OnMainThread;

    private static IO<Seq<Guid>> Edited(RhinoDoc doc, Guid id, Step<Light> written)
        => ObjectEdits.Edit<Light>(doc, new ObjectTarget.Ids([id]), _ => [written], Some(ObjectModes.Ignored));

    private static Fin<string> SlotKey(KeyName owner) => Session.PlugIn.Map(plugIn => $"{plugIn.Id:N}.{owner}");
}
