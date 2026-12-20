using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Presentation;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Styling;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Interface;

internal sealed record SceneLightPanel(DarkroomState Room, Snapshot<DarkroomState> State) {
    private static readonly Seq<LightStyle> s_styles = [
        LightStyle.WorldPoint, LightStyle.WorldSpot, LightStyle.WorldRectangular, LightStyle.WorldLinear, LightStyle.WorldDirectional,
    ];
    private static readonly Scale s_length = Scale.Length.Above(0d);
    private static readonly Scale s_cone = Scale.Angle.Within(double.BitIncrement(0d), double.Pi);
    private static readonly Scale s_temperature = new Scale(new Notation.Physical(UnitsNet.Units.TemperatureUnit.Kelvin)).Within(1000d, 20000d);
    private static readonly Scale s_watts = new Scale(new Notation.Physical(UnitsNet.Units.PowerUnit.Watt)).Above(0d);

    private string Word(string key) => SceneLighting.Word(State.Format.Culture, key);
    private bool Writable => SceneLighting.CanEdit(Room);

    internal View Drawn() {
        Option<LightState> selected = SceneLighting.Focused(Room);
        View title = new View.Text(Word("Title")) { Role = TypeRole.Heading, Spoken = Accessible.Derived with { Role = AccessRole.Heading } };
        Seq<View> actions = !Writable ? [] : [
            Menu("Add", s_styles.Map<Row<DarkroomState>>(style => Action(style.ToString(), room => SceneLighting.Add(room, style)))),
            .. Room.SceneLights.Exists(static lamp => lamp.Editable)
                ? Seq(Button("Pick", SceneLighting.Find))
                : [],
        ];
        return new View.Flex(PhysicalAxis.Vertical, [
            DarkroomInterface.Rule(PhysicalAxis.Horizontal),
            new View.Flex(PhysicalAxis.Horizontal, Seq(title.Grown()) + actions) { Align = UnitPoint.Center, Gap = Gap.Inner },
            .. Room.SceneLights.IsEmpty
                ? Seq<View>(new View.Text(Word("Empty")) { Role = TypeRole.Note })
                : Seq(Selector(selected)),
            .. !Writable && !SceneLighting.InModel(Room.Document)
                ? Seq<View>(new View.Text(Word("ModelOnly")) { Role = TypeRole.Note })
                : [],
            .. selected.Map(Details).ToSeq(),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
    }

    private View.Flex Selector(Option<LightState> selected)
        => new View.Flex(PhysicalAxis.Horizontal, [
            new View.Opening(new View.Text(selected.Map(Title).IfNone(() => Word("Choose"))),
                new Lazy<View>(() => new Menu<DarkroomState>(Room.SceneLights.Map(lamp =>
                    (Row<DarkroomState>)Row.Run<DarkroomState>(Title(lamp), room => SceneLighting.Focus(room.Document, Some(lamp.Id))) with {
                        Key = DarkroomInterface.KeyOf(lamp.Id),
                    }), State))) {
                Key = new Key.Named(nameof(Selector)),
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Word("Title") },
            }.Stretched(PhysicalAxis.Horizontal),
            .. selected.Map(_ => Button("Close", static room => SceneLighting.Focus(room.Document, None))).ToSeq(),
        ]) { Gap = Gap.Inner };

    private string Title(LightState lamp) {
        string kind = Word(lamp.Spec.Shape.Style.ToString());
        string title = lamp.Spec.Name.Filter(name => !string.Equals(kind, name, StringComparison.OrdinalIgnoreCase))
            .Map(name => DarkroomWords.Write(State.Format.Culture, "SceneLight.Entry", ("name", name), ("type", kind))).IfNone(kind);
        return lamp.Spec.Enabled ? title : DarkroomWords.Write(State.Format.Culture, "SceneLight.EntryOff", ("name", title));
    }

    private View Details(LightState lamp) {
        LightSpec spec = lamp.Spec;
        Color diffuse = SceneLighting.Hue(lamp);
        string color = $"#{diffuse.R:X2}{diffuse.G:X2}{diffuse.B:X2}";
        View patch = ColorBar.Patch(new Unicolour(ColourSpace.Rgb255, diffuse.R, diffuse.G, diffuse.B)) with {
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(16f), DarkroomInterface.Fixed(16f)),
        };
        View status = new View.Text(Word(!lamp.Editable ? "ReadOnly" : lamp.Solo ? "Solo" : "Live")) { Role = TypeRole.Note };
        return new View.Flex(PhysicalAxis.Vertical, Writable && lamp.Editable ? [
            status,
            .. SceneLighting.ShowsLighting(Room.Document) ? [] : Seq(Button("RenderedPreview", SceneLighting.Preview)),
            new View.Flex(PhysicalAxis.Horizontal, [
                Button(spec.Enabled ? "Disable" : "Enable", room => SceneLighting.Change(room, lamp, spec.Enabled ? "Disable" : "Enable",
                    Rasm.RhinoCommon.Documents.Editing.Step.Set(static (Light light) => light.IsEnabled, static (light, enabled) => light.IsEnabled = enabled, !spec.Enabled))),
                .. spec.Shape.Center.IsSome ? Seq(
                    Button("Move", room => SceneLighting.Edit(room, lamp, "Move", SceneLighting.Move)),
                    Button("Duplicate", room => SceneLighting.Duplicate(room, lamp))) : [],
                Menu("More", [
                    Action("Rename", room => SceneLighting.Rename(room, lamp)),
                    Action("Temperature", room => SceneLighting.Number(room, lamp, "Temperature", s_temperature,
                        ColorTemperature(diffuse), SceneLighting.Temperature)),
                    Action("Remove", room => SceneLighting.Remove(room, lamp)),
                ]),
            ]) { Gap = Gap.Inner, Wraps = true },
            .. spec.Shape.Aim.Map(_ => Button("Aim", room => SceneLighting.Edit(room, lamp, "Aim", SceneLighting.Aim))).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, patch, Value("Color", color, room => SceneLighting.SetColor(room, lamp, diffuse)).Grown()) {
                Align = UnitPoint.Center, Gap = Gap.Inset,
            },
            Number(lamp, "Intensity", Scale.Percent.Above(0d) with { High = double.PositiveInfinity }, spec.Intensity,
                static light => light.Intensity, static (light, value) => light.Intensity = value),
            .. PowerRows(lamp),
            .. ShapeRows(lamp),
            .. FalloffRows(lamp),
        ] : [
            status,
            new View.Flex(PhysicalAxis.Horizontal, patch, new View.Text(color) { Role = TypeRole.Value }) { Align = UnitPoint.Center, Gap = Gap.Inset },
            new View.Text(State.Format.Write(Scale.Percent.Notation, spec.Intensity)) { Role = TypeRole.Value },
        ]) { Key = DarkroomInterface.KeyOf(lamp.Id), Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
    }

    private static double ColorTemperature(Color color) {
        Wacton.Unicolour.Temperature current = new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B).Temperature;
        return current.IsValid && current.Cct >= s_temperature.Low.At && current.Cct <= s_temperature.High.At
            ? current.Cct : new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d).Temperature.Cct;
    }

    private Seq<View> FalloffRows(LightState lamp) => lamp.Spec.Shape switch {
        LightShape.PointLight or LightShape.SpotLight or LightShape.LinearLight or LightShape.RectangularLight => [
            Menu("Falloff", [
                Falloff(lamp, "Constant", Light.ConstantAttenuationVector),
                Falloff(lamp, "InverseDistance", Light.LinearAttenuationVector),
                Falloff(lamp, "InverseSquare", Light.InverseSquaredAttenuationVector),
            ]),
        ],
        LightShape.DirectionalLight or LightShape.AmbientLight => [],
    };

    private Row<DarkroomState> Falloff(LightState lamp, string key, Vector3d attenuation)
        => Action(key, room => SceneLighting.Change(room, lamp, key, Rasm.RhinoCommon.Documents.Editing.Step.Set(static (Light light) => light.AttenuationVector,
            static (light, value) => light.AttenuationVector = value, attenuation)));

    private Seq<View> PowerRows(LightState lamp) => lamp.Spec.Shape switch {
        LightShape.PointLight or LightShape.SpotLight or LightShape.LinearLight or LightShape.RectangularLight => [
            Measure("Power", s_watts, lamp.Watts, room => SceneLighting.Number(room, lamp, "Power", s_watts, lamp.Watts,
                watts => LightPower.Written(watts > 0d ? Some<LightPower>(Power.FromWatts(Quantities.Exact(watts))) : None))),
        ],
        LightShape.DirectionalLight or LightShape.AmbientLight => [],
    };

    private Seq<View> ShapeRows(LightState lamp) => lamp.Spec.Shape switch {
        LightShape.PointLight point => [Radius(lamp, point.Radius)],
        LightShape.SpotLight spot => [
            Measure("Cone", s_cone, 2d * spot.Angle.Radians.ToDouble(), room => SceneLighting.Number(room, lamp, "Cone",
                s_cone, 2d * spot.Angle.Radians.ToDouble(), static angle => Rasm.RhinoCommon.Documents.Editing.Step.Write<Light>(light =>
                    from valid in IO.lift(Fault.Unless(angle is > 0d and <= double.Pi, RhinoReason.OutOfRange, angle))
                    from set in IO.lift(() => light.SpotAngleRadians = angle / 2d)
                    select unit))),
            Number(lamp, "HotSpot", Scale.Percent, spot.HotSpot, static light => light.HotSpot, static (light, value) => light.HotSpot = value),
            Radius(lamp, spot.Radius),
        ],
        LightShape.RectangularLight rect => [Dimension(lamp, "Length", rect.Length, length: true), Dimension(lamp, "Width", rect.Width, length: false)],
        LightShape.LinearLight line => [Dimension(lamp, "Length", line.Length, length: true), Dimension(lamp, "Width", line.Width, length: false)],
        LightShape.DirectionalLight or LightShape.AmbientLight => [],
    };

    private View Radius(LightState lamp, double amount)
        => Number(lamp, "Radius", s_length, amount, static light => light.Radius, static (light, radius) => light.Radius = radius, spatial: true);

    private View Dimension(LightState lamp, string key, Vector3d axis, bool length) {
        double metersPerUnit = LengthUnit.Scale(Room.Document.ModelUnits, in LengthUnit.Meters);
        Scale range = s_length.Above(Room.Document.ModelAbsoluteTolerance * metersPerUnit);
        return Measure(key, range, axis.Length * metersPerUnit, room => SceneLighting.Number(room, lamp, key, range, axis.Length * metersPerUnit,
            value => Rasm.RhinoCommon.Documents.Editing.Step.Then<Light>(light =>
                from shape in IO.lift(() => LightShape.Of(light).Bind(found => found.ToFin(Fault.Of(RhinoReason.Invalid, lamp.Id))))
                from sized in IO.lift(SceneLightHandles.Sized(shape, length, value / metersPerUnit, room.Document.ModelAbsoluteTolerance))
                from applied in sized.Written().Run(light)
                select applied)), spatial: true);
    }

    private View Number(LightState lamp, string key, Scale scale, double amount, Func<Light, double> read, Action<Light, double> write, bool spatial = false) {
        double factor = spatial ? LengthUnit.Scale(Room.Document.ModelUnits, in LengthUnit.Meters) : 1d;
        return Measure(key, scale, amount * factor, room => SceneLighting.Number(room, lamp, key, scale, amount * factor,
            value => Rasm.RhinoCommon.Documents.Editing.Step.Set(read, write, value / factor)), spatial);
    }

    private View Measure(string key, Scale scale, double amount, Func<DarkroomState, IO<Unit>> set, bool spatial = false)
        => Value(key, (spatial ? RhinoQuantities.Of(Room.Document, Space.Model) : State.Format).Write(scale.Notation, amount), set);

    private View Value(string key, string value, Func<DarkroomState, IO<Unit>> set)
        => Form.Button(Action(key, set) with {
            Name = DarkroomWords.Write(State.Format.Culture, "SceneLight.Value", ("name", Word(key)), ("value", value)),
        }, State).Stretched(PhysicalAxis.Horizontal);

    private View Button(string key, Func<DarkroomState, IO<Unit>> run) => Form.Button(Action(key, run), State);

    private Operation<DarkroomState> Action(string key, Func<DarkroomState, IO<Unit>> run)
        => Row.Run<DarkroomState>(Word(key), room => run(room)) with { Key = new Key.Named(key) };

    private View.Opening Menu(string key, Seq<Row<DarkroomState>> rows)
        => new View.Opening(new View.Text(Word(key)) { Role = TypeRole.Label },
            new Lazy<View>(() => new Menu<DarkroomState>(rows, State))) {
            Key = new Key.Named(key),
            Spoken = Accessible.Derived with { Role = AccessRole.MenuButton, Label = Word(key) },
        };
}
