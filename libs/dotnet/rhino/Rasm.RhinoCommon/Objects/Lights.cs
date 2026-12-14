using System.Drawing;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ColorFilter {
    public double Red { get; }
    public double Green { get; }
    public double Blue { get; }

    public Unicolour Light => Lights.Peaked(new Unicolour(ColourSpace.RgbLinear, Red, Green, Blue));

    public static Fin<ColorFilter> Validated(double red, double green, double blue)
        => Fault.Unless(double.Min(red, double.Min(green, blue)) >= 0d && double.Max(red, double.Max(green, blue)) is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (red, green, blue))
            .Map(_ => new ColorFilter(red, green, blue));
}

[RegularUnion]
public abstract partial record LightShape {
    public LightStyle Style => Switch(
        pointLight: static point => point.CameraRelative ? LightStyle.CameraPoint : LightStyle.WorldPoint,
        spotLight: static spot => spot.CameraRelative ? LightStyle.CameraSpot : LightStyle.WorldSpot,
        directionalLight: static directional => directional.CameraRelative ? LightStyle.CameraDirectional : LightStyle.WorldDirectional,
        linearLight: static _ => LightStyle.WorldLinear,
        rectangularLight: static _ => LightStyle.WorldRectangular,
        ambientLight: static _ => LightStyle.Ambient);

    internal void Write(Light light)
        => Switch(
            light,
            pointLight: static (target, point) => (target.Location, target.Radius) = (point.Location, point.Radius),
            spotLight: static (target, spot) => (target.Location, target.Direction, target.SpotAngleRadians, target.HotSpot, target.Radius) =
                (spot.Location, spot.Direction, spot.Angle.Radians.ToDouble(), spot.HotSpot, spot.Radius),
            directionalLight: static (target, directional) => (target.Location, target.Direction, target.Radius) =
                (directional.Location, directional.Direction, directional.Angle.Degrees.ToDouble()),
            linearLight: static (target, linear) => (target.Location, target.Length, target.Width) = (linear.Location, linear.Length, linear.Width),
            rectangularLight: static (target, rectangular) => (target.Location, target.Length, target.Width, target.Direction) =
                (rectangular.Location, rectangular.Length, rectangular.Width, rectangular.Direction),
            ambientLight: static (_, _) => { });

    public sealed record PointLight(Point3d Location, double Radius, bool CameraRelative) : LightShape;

    public sealed record SpotLight(Point3d Location, Vector3d Direction, Angle Angle, double HotSpot, double Radius, bool CameraRelative) : LightShape;

    public sealed record DirectionalLight(Point3d Location, Vector3d Direction, Angle Angle, bool CameraRelative) : LightShape;

    public sealed record LinearLight(Point3d Location, Vector3d Length, Vector3d Width) : LightShape;

    public sealed record RectangularLight(Point3d Location, Vector3d Length, Vector3d Width, Vector3d Direction) : LightShape;

    public sealed record AmbientLight : LightShape;

    public static Option<LightShape> Of(Light light)
        => light.LightStyle switch {
            LightStyle.CameraPoint or LightStyle.WorldPoint => new PointLight(light.Location, light.Radius, light.CoordinateSystem is CoordinateSystem.Camera),
            LightStyle.CameraSpot or LightStyle.WorldSpot => new SpotLight(
                light.Location, light.Direction, Angle.FromRadians(Quantities.Exact(light.SpotAngleRadians)), light.HotSpot, light.Radius, light.CoordinateSystem is CoordinateSystem.Camera),
            LightStyle.CameraDirectional or LightStyle.WorldDirectional =>
                new DirectionalLight(light.Location, light.Direction, Angle.FromDegrees(Quantities.Exact(light.Radius)), light.CoordinateSystem is CoordinateSystem.Camera),
            LightStyle.WorldLinear => new LinearLight(light.Location, light.Length, light.Width),
            LightStyle.WorldRectangular => new RectangularLight(light.Location, light.Length, light.Width, light.Direction),
            LightStyle.Ambient => new AmbientLight(),
            LightStyle.None => None,
        };
}

[AdHocUnion<Color, UnitsNet.Temperature, ColorFilter>(T1Name = "Rgb", T2Name = "Blackbody", T3Name = "Linear")]
public sealed partial class LightColor {
    internal (Color Diffuse, double Gain) Emitted(float gamma)
        => Switch(
            gamma,
            rgb: static (_, diffuse) => (diffuse, 1d),
            blackbody: static (exponent, temperature) => Lights.Emitted(Lights.Peaked(new Unicolour(temperature.Kelvins.ToDouble())), exponent),
            linear: static (exponent, filter) => Lights.Emitted(filter.Light, exponent));
}

[AdHocUnion<Power, LuminousFlux, LuminousIntensity>]
public sealed partial class LightPower {
    internal void Write(Light light)
        => Switch(
            light,
            power: static (target, power) => target.PowerWatts = power.Watts.ToDouble(),
            luminousFlux: static (target, flux) => target.PowerLumens = flux.Lumens.ToDouble(),
            luminousIntensity: static (target, intensity) => target.PowerCandela = intensity.Candela.ToDouble());

    public static Option<LightPower> Of(Light light)
        => Some(light.PowerWatts).Filter(static watts => watts > 0d).Map<LightPower>(static watts => Power.FromWatts(Quantities.Exact(watts)));
}

public sealed record LightSpec(Option<string> Name, bool Enabled, LightShape Shape, LightColor Color, double Intensity, Option<LightPower> Power, double ShadowIntensity, Vector3d AttenuationVector);

public sealed record LightState(Guid Id, LightSpec Spec);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Lights {

    // --- [EMISSION]

    public static Unicolour Peaked(Unicolour light) => Scaled(Scaled(light).MapToRgbGamut());

    private static Unicolour Scaled(Unicolour light) {
        double peak = double.Abs(double.MaxMagnitude(light.RgbLinear.R, double.MaxMagnitude(light.RgbLinear.G, light.RgbLinear.B)));
        return peak is 0d ? light : new Unicolour(light.Configuration, ColourSpace.RgbLinear, light.RgbLinear.R / peak, light.RgbLinear.G / peak, light.RgbLinear.B / peak);
    }

    internal static (Color Diffuse, double Gain) Emitted(Unicolour light, float gamma)
        => (Color4f.ApplyGamma(new Color4f((float)light.RgbLinear.R, (float)light.RgbLinear.G, (float)light.RgbLinear.B, 1f), 1f / gamma).AsSystemColor(),
            light.Xyz.Y is > 0d and var luminance ? 1d / luminance : 1d);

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

    // --- [STAGES]

    public static Step<Light> Written(LightSpec spec, float gamma)
        => Step.Then<Light>(light => {
            (light.Diffuse, double gain) = spec.Color.Emitted(gamma);
            (light.LightStyle, light.Name, light.IsEnabled, light.Intensity, light.PowerWatts, light.ShadowIntensity, light.AttenuationVector) =
                (spec.Shape.Style, Conversions.Unset(spec.Name), spec.Enabled, spec.Intensity * gain, 0d, spec.ShadowIntensity, spec.AttenuationVector);
            spec.Shape.Write(light);
            spec.Power.Iter(power => power.Write(light));
            return light;
        });

    // --- [READS]

    public static Fin<LightState> State(Light light)
        => Conversions.Required(LightShape.Of(light)).Map(shape => new LightState(light.Id, new LightSpec(
            Conversions.Present(light.Name), light.IsEnabled, shape, light.Diffuse, light.Intensity, LightPower.Of(light), light.ShadowIntensity, light.AttenuationVector)));

    public static IO<Seq<LightState>> States(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted).Map(static row => row.LightGeometry).Strict().Traverse(State).As());

    public static IO<(Seq<Error> Fails, Seq<(LightState Light, bool Solo, string Description)> Succs)> Managed(RhinoDoc doc)
        => (from client in use(() => new LightManagerSupportClient(doc.RuntimeSerialNumber))
            from lights in use(client.GetLights)
            select toSeq(Range(0, lights.Count())).Map(lights.ElementAt)
                .Map(light => State(light).Map(state => (Light: state, Solo: client.GetLightSolo(light), Description: client.LightDescription(light)))).Strict().Partition()).Bracket();

    // --- [WRITES]

    public static IO<Guid> Add(RhinoDoc doc, LightSpec spec, Option<ObjectAttributes> attributes) => PreProcessGamma(doc).Bind(gamma => Added(doc, spec, gamma, attributes));

    public static IO<Unit> Modify(RhinoDoc doc, Guid id, LightSpec spec)
        => (from gamma in PreProcessGamma(doc)
            from live in Found(doc, id)
            from modified in Modified(doc, live, spec, gamma)
            select modified).OnUiThread();

    private static IO<Guid> Added(RhinoDoc doc, LightSpec spec, float gamma, Option<ObjectAttributes> attributes)
        => (from staged in use(static () => new Light())
            from written in Written(spec, gamma).Run(staged)
            from index in Products.Accepted(() => doc.Lights.Add(written, attributes.ValueUnsafe()) switch { var added => (added >= 0, added) })
            select doc.Lights[index].Id).Bracket();

    private static IO<Unit> Modified(RhinoDoc doc, LightObject live, LightSpec spec, float gamma)
        => (from original in IO.lift(() => live.LightGeometry)
            let stage = RhinoObjects.Replacement<Light>(valid => Products.Accepted(() => doc.Lights.Modify(live.Id, valid)))
            from modified in Edits.Retained(original, Edits.Apply(stage, original, Seq(Written(spec, gamma))))
            select unit).Bracket();

    public static IO<LightObject> Found(RhinoDoc doc, Guid id)
        => Products.Accepted(() => doc.Lights.Find(id, ignoreDeleted: true) switch { var index => (index >= 0, index) }).Map(index => doc.Lights[index]);

    // --- [RECONCILIATION]

    public static IO<Seq<(string Slot, Guid Id, bool Created)>> Reconcile(RhinoDoc doc, KeyName group, Seq<(string Slot, LightSpec Spec)> lights)
        => (from unique in IO.lift(Conversions.Unique(lights, static light => light.Slot, StringComparer.Ordinal))
            let key = $"{Session.PlugIn.Id:N}.{group}"
            from gamma in PreProcessGamma(doc)
            from held in IO.lift(() => toHashMap(Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted)
                .Choose(row => Conversions.Present(row.Attributes.GetUserString(key)).Map(slot => (slot, row)))))
            from placed in lights.TraverseM(light => held.Find(light.Slot).Match(
                Some: live => Modified(doc, live, light.Spec, gamma).Map(_ => (light.Slot, live.Id, Created: false)),
                None: () => (from attributes in use(doc.CreateDefaultAttributes)
                             from keyed in Products.Accepted(() => attributes.SetUserString(key, light.Slot))
                             from id in Added(doc, light.Spec, gamma, Some(attributes))
                             select (light.Slot, Id: id, Created: true)).Bracket())).As()
            from removed in toSeq(held.Except(lights.Map(static light => light.Slot)).Values).TraverseM(live => Products.Accepted(() => doc.Lights.Delete(live))).As()
            select placed).OnUiThread();
}
