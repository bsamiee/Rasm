using System.Drawing;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.Traversals;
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
    internal static void Write(Light light, Option<LightPower> power) {
        light.PowerWatts = 0d;
        power.Iter(held => held.Switch(
            light,
            power: static (target, stated) => target.PowerWatts = stated.Watts.ToDouble(),
            luminousFlux: static (target, flux) => target.PowerLumens = flux.Lumens.ToDouble(),
            luminousIntensity: static (target, intensity) => target.PowerCandela = intensity.Candela.ToDouble()));
        _ = light.SetUserString(nameof(LightPower), power.Map(static held => held.Map(power: nameof(Light.PowerWatts), luminousFlux: nameof(Light.PowerLumens), luminousIntensity: nameof(Light.PowerCandela))).ValueUnsafe());
    }

    public static Option<LightPower> Of(Light light)
        => Conversions.Present(light.PowerWatts > 0d, light.GetUserString(nameof(LightPower)) switch {
            nameof(Light.PowerLumens) => (LightPower)LuminousFlux.FromLumens(Quantities.Exact(light.PowerLumens)),
            nameof(Light.PowerCandela) => LuminousIntensity.FromCandela(Quantities.Exact(light.PowerCandela)),
            _ => Power.FromWatts(Quantities.Exact(light.PowerWatts)),
        });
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
        => Step.Write<Light>(light => IO.lift(() => Write(light, spec, gamma))) with {
            Holds = Some<Func<Light, bool>>(light => {
                using Light staged = Copy(light);
                Write(staged, spec, gamma);
                return Edits.Archived<Light>(Copy)(light, staged);
            }),
        };

    private static Light Copy(Light light) => (Light)light.Duplicate();

    private static void Write(Light light, LightSpec spec, float gamma) {
        (light.Diffuse, double gain) = spec.Color.Emitted(gamma);
        (light.LightStyle, light.Name, light.IsEnabled, light.Intensity, light.ShadowIntensity, light.AttenuationVector) =
            (spec.Shape.Style, Conversions.Unset(spec.Name), spec.Enabled, spec.Intensity * gain, spec.ShadowIntensity, spec.AttenuationVector);
        spec.Shape.Write(light);
        LightPower.Write(light, spec.Power);
    }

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
        => PreProcessGamma(doc).Bind(gamma => Modified(doc, id, spec, gamma));

    private static IO<Guid> Added(RhinoDoc doc, LightSpec spec, float gamma, Option<ObjectAttributes> attributes)
        => (from staged in use(static () => new Light())
            from written in Written(spec, gamma).Run(staged)
            from index in Products.Accepted(() => {
                int added = doc.Lights.Add(written, attributes.ValueUnsafe());
                return (added >= 0, added);
            })
            select doc.Lights[index].Id).Bracket();

    private static IO<Unit> Modified(RhinoDoc doc, Guid id, LightSpec spec, float gamma) => RhinoObjects.Edit(doc, id, ObjectModes.Respected, [Written(spec, gamma)]);

    public static IO<LightObject> Found(RhinoDoc doc, Guid id)
        => Products.Accepted(() => {
            int index = doc.Lights.Find(id, ignoreDeleted: true);
            return (index >= 0, index);
        }).Map(index => doc.Lights[index]);

    // --- [RECONCILIATION]

    public static IO<Seq<(string Slot, LightObject Light)>> Slotted(RhinoDoc doc, KeyName owner)
        => IO.lift(() => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted)
            .Choose(row => Conversions.Present(row.Attributes.GetUserString(SlotKey(owner))).Map(slot => (Slot: slot, Light: row))).Strict());

    public static IO<RowChanges> Reconcile(RhinoDoc doc, KeyName owner, Seq<(string Slot, LightSpec Spec)> lights)
        => (from gamma in PreProcessGamma(doc)
            from held in Slotted(doc, owner)
            from plan in IO.lift(() => Rows.Plan(held, lights, static row => row.Slot, static light => light.Slot, StringComparer.Ordinal, Some(Prune.Delete)))
            from changes in plan.MapM(step => step.Switch(
                (Document: doc, Owner: owner, Gamma: gamma),
                create: static (state, create) =>
                    (from attributes in use(state.Document.CreateDefaultAttributes)
                     from keyed in Products.Accepted(() => attributes.SetUserString(SlotKey(state.Owner), create.Spec.Slot))
                     from id in Added(state.Document, create.Spec.Spec, state.Gamma, Some(attributes))
                     from added in Found(state.Document, id)
                     select new RowChanges { Created = [ComponentIdentity.Of(added)] }).Bracket(),
                change: static (state, change) => IO.lift(() => Edits.Held(change.Row.Light.LightGeometry, [Written(change.Spec.Spec, state.Gamma)])).Bind(same => same
                    ? IO.pure(new RowChanges())
                    : Modified(state.Document, change.Row.Light.Id, change.Spec.Spec, state.Gamma).Map(_ => new RowChanges { Changed = [ComponentIdentity.Of(change.Row.Light)] })),
                remove: static (state, remove) =>
                    from identity in IO.lift(() => ComponentIdentity.Of(remove.Row.Light))
                    from removed in Products.Accepted(() => state.Document.Lights.Delete(remove.Row.Light))
                    select new RowChanges { Removed = [identity] },
                order: static (_, _) => IO.pure(new RowChanges())))
            select RowChanges.All(changes)).OnUiThread();

    private static string SlotKey(KeyName owner) => $"{Session.PlugIn.Id:N}.{owner}";
}
