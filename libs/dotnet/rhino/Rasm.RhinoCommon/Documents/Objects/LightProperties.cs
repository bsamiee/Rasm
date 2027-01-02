using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Units;
using Rhino;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LightProperties {
    private static readonly Limit s_positive = new(0d) { Excluded = true };
    private static readonly Seq<(Light.Attenuation Kind, Vector3d Vector)> s_falloffs = [
        (Light.Attenuation.Constant, Light.ConstantAttenuationVector),
        (Light.Attenuation.Linear, Light.LinearAttenuationVector),
        (Light.Attenuation.InverseSquared, Light.InverseSquaredAttenuationVector),
    ];

    private static Property<LightState, T> Of<T>(string name, Domain<T> domain, Func<LightState, Option<T>> read, Func<LightState, T, Fin<LightState>> write) where T : notnull
        => new(new Key.Named(name), name, read) {
            Domain = _ => domain,
            Write = Some<Func<LightState, T, Fin<LightState>>>((light, value) =>
                Fault.Unless(light.Editable, RhinoReason.Unwritable, light.Id).Bind(_ => write(light, value))),
        };

    private static Property<LightState, T> Specified<T>(string name, Domain<T> domain, Func<LightSpec, Option<T>> read, Func<LightSpec, T, LightSpec> write) where T : notnull
        => Of(name, domain, light => read(light.Spec), (light, value) => light with { Spec = write(light.Spec, value) });

    private static Property<LightState, double> Focused(string name, Scale scale,
        Func<LightSpec, LightShape.SpotLight, double> read, Func<LightSpec, LightShape.SpotLight, double, LightSpec> write)
        => Specified(name, new Domain<double>.Measured(scale),
            spec => spec.Shape is LightShape.SpotLight spot ? Some(read(spec, spot)) : None,
            (spec, value) => spec.Shape is LightShape.SpotLight spot ? write(spec, spot, value) : spec);

    private static Property<LightState, double> Spanning(string name, Limit least, Func<LightShape, Option<double>> read, Func<LightShape, double, Fin<LightShape>> write)
        => Of(name, new Domain<double>.Measured(Scale.Length.Above(least)),
            light => read(light.Spec.Shape).Map(span => span * Meters(light)),
            (light, meters) => write(light.Spec.Shape, meters / Meters(light)).Map(light.Shaped));

    private static double Meters(LightState light) => LengthUnit.Scale(light.Unit, in LengthUnit.Meters);
    private static Fin<Vector3d> Sized(Vector3d side, double length) => side.Unitize() ? side * length : Fault.Of(RhinoReason.Invalid, side);

    private static T Lit<T>(LightShape.SpotLight spot, Func<Light, T> read) {
        using Light light = new() { LightStyle = spot.Style, SpotAngleRadians = spot.Angle.Radians.ToDouble(), HotSpot = spot.HotSpot };
        return read(light);
    }

    // --- [EMISSION]

    public static Property<LightState, string> Name { get; } = Specified("Name", new Domain<string>.Text(new TextRules()),
        static spec => Some(Conversions.Unset(spec.Name)), static (spec, name) => spec with { Name = Some(name.Trim()).Filter(static text => text.Length > 0) });

    public static Property<LightState, bool> Enabled { get; } = Specified("On", new Domain<bool>.Any(),
        static spec => spec.Enabled, static (spec, enabled) => spec with { Enabled = enabled });

    public static Property<LightState, bool> Solo { get; } = Of("Solo", new Domain<bool>.Any(),
        static light => light.Solo, static (light, solo) => light with { Solo = solo });

    public static Property<LightState, Unicolour> Color { get; } = Specified("Color", new Domain<Unicolour>.Any(),
        static spec => Some(spec.Color.Light), static (spec, color) => spec with { Color = LightColor.Of(color) });

    public static Property<LightState, double> Temperature { get; } = Specified("Color temperature",
        new Domain<double>.Measured(new Scale(new Notation.Physical(UnitsNet.Units.TemperatureUnit.Kelvin)).Within(1000d, 20000d)),
        static spec => Some(spec.Color.Light.Temperature).Filter(static held => held.IsValid).Map(static held => held.Cct),
        static (spec, kelvin) => spec with {
            Color = LightColor.Of(Lights.Peaked(new Unicolour(Configuration.Default, new Wacton.Unicolour.Temperature(kelvin,
                Some(spec.Color.Light.Temperature).Filter(static held => held.IsValid).Map(static held => held.Duv).IfNone(0d))))),
        });

    public static Property<LightState, double> Intensity { get; } = Specified("Intensity",
        new Domain<double>.Measured(Scale.Percent with { High = double.PositiveInfinity }),
        static spec => spec.Intensity, static (spec, intensity) => spec with { Intensity = intensity });

    public static Property<LightState, double> ShadowIntensity { get; } = Specified("Shadow intensity", new Domain<double>.Measured(Scale.Percent),
        static spec => spec.ShadowIntensity, static (spec, intensity) => spec with { ShadowIntensity = intensity });

    public static Property<LightState, double> Watts { get; } = Of("Power",
        new Domain<double>.Measured(new Scale(new Notation.Physical(UnitsNet.Units.PowerUnit.Watt)).Above(0d)),
        static light => Some(light.Watts).Filter(_ => light.Spec.Shape.Fades),
        static (light, watts) => light with {
            Watts = watts,
            Spec = light.Spec with { Power = watts > 0d ? Some<LightPower>(Power.FromWatts(Quantities.Exact(watts))) : None },
        });

    public static Property<LightState, Light.Attenuation> Falloff { get; } = Specified("Falloff",
        new Domain<Light.Attenuation>.Offered(s_falloffs.Map(static row => row.Kind).Strict()),
        static spec => s_falloffs.Find(row => spec.Shape.Fades && row.Vector == spec.AttenuationVector).Map(static row => row.Kind),
        static (spec, kind) => spec with {
            AttenuationVector = s_falloffs.Find(row => row.Kind == kind).Map(static row => row.Vector).IfNone(spec.AttenuationVector),
        });

    // --- [PLACEMENT]

    public static Property<LightState, Point3d> Position { get; } = Of("Position", new Domain<Point3d>.Any(), static light => light.Spec.Shape.Center,
        static (light, at) => from center in light.Spec.Shape.Center.ToFin(Fault.Of(RhinoReason.Unavailable, light.Id))
                              from _ in Fault.Unless(at.IsValid, RhinoReason.Invalid, at)
                              select light.Shaped(light.Spec.Shape.Translated(at - center)));

    public static Property<LightState, Point3d> Target { get; } = Of("Target", new Domain<Point3d>.Any(),
        static light => light.Spec.Shape.Aim.Map(static aim => aim.Origin + aim.Direction),
        static (light, at) => light.Spec.Shape.AimedAt(at, light.Tolerance).Map(light.Shaped));

    // --- [SHAPE]

    public static Property<LightState, double> Radius { get; } = Spanning("Radius", 0d,
        static shape => shape switch {
            LightShape.PointLight point => point.Radius,
            LightShape.SpotLight spot => spot.Radius,
            LightShape.DirectionalLight or LightShape.LinearLight or LightShape.RectangularLight or LightShape.AmbientLight => None,
        },
        static (shape, radius) => shape switch {
            LightShape.PointLight point => point with { Radius = radius },
            LightShape.SpotLight spot => spot with { Radius = radius },
            LightShape.DirectionalLight or LightShape.LinearLight or LightShape.RectangularLight or LightShape.AmbientLight => shape,
        });

    public static Property<LightState, double> Length { get; } = Spanning(nameof(Length), s_positive,
        static shape => shape.Sides.Map(static sides => sides.Length.Length),
        static (shape, length) => shape.Sides.Match(
            Some: sides => Sized(sides.Length, length).Map(side => shape.Resized(side, sides.Width)),
            None: () => shape));

    public static Property<LightState, double> Width { get; } = Spanning(nameof(Width), s_positive,
        static shape => shape.Sides.Map(static sides => sides.Width.Length),
        static (shape, width) => shape.Sides.Match(
            Some: sides => Sized(sides.Width, width).Map(side => shape.Resized(sides.Length, side)),
            None: () => shape));

    public static Property<LightState, double> BeamAngle { get; } = Focused("Beam angle", Scale.Angle.Within(s_positive, double.Pi),
        static (_, spot) => 2d * spot.Angle.Radians.ToDouble(),
        static (spec, spot, angle) => spec with { Shape = spot with { Angle = Angle.FromRadians(Quantities.Exact(angle / 2d)) } });

    public static Property<LightState, double> HotSpot { get; } = Focused("Hot spot", Scale.Percent,
        static (_, spot) => spot.HotSpot,
        static (spec, spot, share) => spec with { Shape = spot with { HotSpot = share }, SpotExponent = None });

    public static Property<LightState, double> SpotExponent { get; } = Focused("Spot exponent", Scale.Free.Within(0d, 128d),
        static (spec, spot) => spec.SpotExponent.IfNone(() => Lit(spot, static light => light.SpotExponent)),
        static (spec, spot, exponent) => spec with {
            Shape = spot with {
                HotSpot = Lit(spot, light => {
                    light.SpotExponent = exponent;
                    return light.HotSpot;
                }),
            },
            SpotExponent = Some(exponent),
        });
}
