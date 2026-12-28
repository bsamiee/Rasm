using System.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SceneLightPanel(Workspace Room, Form<Workspace> Editor) {
    private static readonly Seq<LightStyle> s_styles = [
        LightStyle.WorldPoint, LightStyle.WorldSpot, LightStyle.WorldRectangular, LightStyle.WorldLinear, LightStyle.WorldDirectional,
    ];
    private static readonly Scale s_length = Scale.Length.Above(0d);
    private static readonly Scale s_cone = Scale.Angle.Within(double.BitIncrement(0d), double.Pi);
    private static readonly Scale s_temperature = new Scale(new Notation.Physical(UnitsNet.Units.TemperatureUnit.Kelvin)).Within(1000d, 20000d);
    private static readonly Scale s_watts = new Scale(new Notation.Physical(UnitsNet.Units.PowerUnit.Watt)).Above(0d);

    private string Word(string key) => SceneLighting.Word(Editor.State.Format.Culture, key);
    private bool Writable => SceneLighting.CanEdit(Room);

    internal View Drawn() {
        Option<LightState> selected = SceneLighting.Focused(Room);
        View title = new View.Text(Word("Title")) { Role = TypeRole.Heading, Spoken = Accessible.Derived with { Role = AccessRole.Heading } };
        Seq<View> actions = !Writable ? [] : [
            Menu("Add", s_styles.Map<Row<Workspace>>(style => Action(style.ToString(), workspace => SceneLighting.Add(workspace, style)))),
            .. Room.SceneLights.Exists(static lamp => lamp.Editable)
                ? Seq(Button("Pick", SceneLighting.Find))
                : [],
        ];
        return new View.Flex(PhysicalAxis.Vertical, [
            PanelInterface.Rule(PhysicalAxis.Horizontal),
            new View.Flex(PhysicalAxis.Horizontal, Seq(title.Grown()) + actions) { Align = UnitPoint.Center, Gap = Gap.Inner },
            .. Room.SceneLights.IsEmpty
                ? Seq<View>(new View.Text(Word("Empty")) { Role = TypeRole.Note })
                : Seq<View>(Selector(selected)),
            .. !Writable && !SceneLighting.InModel(Room.Document)
                ? Seq<View>(new View.Text(Word("ModelOnly")) { Role = TypeRole.Note })
                : [],
            .. selected.Map(Details).ToSeq(),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
    }

    private View.Flex Selector(Option<LightState> selected)
        => new(PhysicalAxis.Horizontal, [
            new View.Opening(new View.Text(selected.Map(Title).IfNone(() => Word("Choose"))),
                new Lazy<View>(() => new Menu<Workspace>(Room.SceneLights.Map(lamp =>
                    (Row<Workspace>)Row.Run<Workspace>(Title(lamp), workspace => SceneLighting.Focus(workspace.Document, Some(lamp.Id))) with {
                        Key = PanelInterface.KeyOf(lamp.Id),
                    }), Editor.State))) {
                Key = new Key.Named(nameof(Selector)),
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Word("Title") },
            }.Stretched(PhysicalAxis.Horizontal),
            .. selected.Map(_ => Button("Close", static workspace => SceneLighting.Focus(workspace.Document, None))).ToSeq(),
        ]) { Gap = Gap.Inner };

    private string Title(LightState lamp) {
        string kind = Word(lamp.Spec.Shape.Style.ToString());
        string title = lamp.Spec.Name.Filter(name => !string.Equals(kind, name, StringComparison.OrdinalIgnoreCase))
            .Map(name => Wording.Write(Editor.State.Format.Culture, "SceneLight.Entry", ("name", name), ("type", kind))).IfNone(kind);
        return lamp.Spec.Enabled ? title : Wording.Write(Editor.State.Format.Culture, "SceneLight.EntryOff", ("name", title));
    }

    private View Details(LightState lamp) {
        LightSpec spec = lamp.Spec;
        Color diffuse = SceneLighting.Hue(lamp);
        string color = $"#{diffuse.R:X2}{diffuse.G:X2}{diffuse.B:X2}";
        View patch = ColorBar.Patch(new Unicolour(ColourSpace.Rgb255, diffuse.R, diffuse.G, diffuse.B)) with {
            BoxSizing = new BoxSizing(PanelInterface.Fixed(16f), PanelInterface.Fixed(16f)),
        };
        View status = new View.Text(Word(!lamp.Editable ? "ReadOnly" : lamp.Solo ? "Solo" : "Live")) { Role = TypeRole.Note };
        return new View.Flex(PhysicalAxis.Vertical, Writable && lamp.Editable ? [
            status,
            .. SceneLighting.ShowsLighting(Room.Document) ? [] : Seq(Button("RenderedPreview", SceneLighting.Preview)),
            new View.Flex(PhysicalAxis.Horizontal, [
                Button(spec.Enabled ? "Disable" : "Enable", workspace => SceneLighting.Change(workspace, lamp, spec.Enabled ? "Disable" : "Enable",
                    Step.Set(static (Light light) => light.IsEnabled, static (light, enabled) => light.IsEnabled = enabled, !spec.Enabled))),
                Button("Solo", workspace => Lights.Solo(workspace.Document, lamp.Id, !lamp.Solo)),
                .. spec.Shape.Center.IsSome ? Seq(
                    Button("Move", workspace => SceneLighting.Edit(workspace, lamp, "Move", SceneLighting.Move)),
                    Button("Duplicate", workspace => SceneLighting.Duplicate(workspace, lamp))) : [],
                Menu("More", [
                    Action("Rename", workspace => SceneLighting.Rename(workspace, lamp)),
                    Action("Temperature", workspace => SceneLighting.Number(workspace, lamp, "Temperature", s_temperature,
                        ColorTemperature(diffuse), SceneLighting.Temperature)),
                    Action("Remove", workspace => SceneLighting.Remove(workspace, lamp)),
                ]),
            ]) { Gap = Gap.Inner, Wraps = true },
            .. spec.Shape.Aim.Map(_ => Button("Aim", workspace => SceneLighting.Edit(workspace, lamp, "Aim", SceneLighting.Aim))).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, patch, Value("Color", color, workspace => SceneLighting.SetColor(workspace, lamp, diffuse)).Grown()) {
                Align = UnitPoint.Center, Gap = Gap.Inset,
            },
            Control(lamp, "Intensity", Scale.Percent.Above(0d) with { High = double.PositiveInfinity },
                static light => Some(light.Intensity), static (light, value) => light with { Intensity = value }),
            Control(lamp, "Shadow", Scale.Percent, static light => Some(light.ShadowIntensity),
                static (light, value) => light with { ShadowIntensity = value }),
            .. spec.SpotExponent.IsSome && spec.Shape is LightShape.SpotLight ? Seq(
                Control(lamp, "Exponent", Scale.Free.Above(0d) with { Usual = Some((0d, 128d)) },
                    static light => light.SpotExponent, static (light, value) => light with { SpotExponent = value })) : [],
            .. PhysicalRows(lamp),
            .. ShapeRows(lamp),
        ] : [
            status,
            new View.Flex(PhysicalAxis.Horizontal, patch, new View.Text(color) { Role = TypeRole.Value }) { Align = UnitPoint.Center, Gap = Gap.Inset },
            new View.Text(Editor.State.Format.Write(Scale.Percent.Notation, spec.Intensity)) { Role = TypeRole.Value },
        ]) { Key = PanelInterface.KeyOf(lamp.Id), Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
    }

    private View Control(LightState lamp, string field, Scale scale, Func<LightSpec, Option<double>> read, Func<LightSpec, double, LightSpec> write) {
        Key key = new Key.Named(field).Under(PanelInterface.KeyOf(lamp.Id));
        Property<Workspace, double> property = new(key, Word(field), workspace => workspace.SceneLights.Find(light => light.Id == lamp.Id).Bind(light => read(light.Spec))) {
            Domain = _ => new Domain<double>.Measured(scale),
            Write = Some<Func<Workspace, double, Fin<Workspace>>>((workspace, value) =>
                from current in workspace.SceneLights.Find(light => light.Id == lamp.Id && light.Editable)
                    .ToFin(Fault.Of(RhinoReason.Unwritable, lamp.Id))
                select workspace with {
                    SceneLights = workspace.SceneLights.Map(light => light.Id == current.Id
                        ? light with { Spec = write(current.Spec, value) } : light).Strict(),
                }),
        };
        return PanelLayout.Line(Word(field), new Bar<double>(property.In(Editor.State)) { Form = ControlForm.Scrub });
    }

    private static double ColorTemperature(Color color) {
        Wacton.Unicolour.Temperature current = SceneLighting.Correlated(color);
        return current.IsValid && current.Cct >= s_temperature.Low.At && current.Cct <= s_temperature.High.At
            ? current.Cct : new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d).Temperature.Cct;
    }

    private Seq<View> PhysicalRows(LightState lamp) => lamp.Spec.Shape is LightShape.DirectionalLight or LightShape.AmbientLight
        ? [] : [
            Number(lamp, "Power", s_watts, lamp.Watts,
                static watts => LightPower.Written(watts > 0d ? Some<LightPower>(Power.FromWatts(Quantities.Exact(watts))) : None)),
            Menu("Falloff", Seq(
                ("Constant", Light.ConstantAttenuationVector),
                ("InverseDistance", Light.LinearAttenuationVector),
                ("InverseSquare", Light.InverseSquaredAttenuationVector))
                .Map<Row<Workspace>>(entry => Action(entry.Item1, workspace => SceneLighting.Change(workspace, lamp, entry.Item1,
                    Step.Set(static (Light light) => light.AttenuationVector, static (light, value) => light.AttenuationVector = value, entry.Item2))))),
        ];

    private Seq<View> ShapeRows(LightState lamp) => lamp.Spec.Shape switch {
        LightShape.PointLight point => [Radius(lamp, point.Radius)],
        LightShape.SpotLight spot => [
            Number(lamp, "Cone", s_cone, 2d * spot.Angle.Radians.ToDouble(), static angle => Step.Write<Light>(light =>
                IO.lift(Fault.Unless(angle is > 0d and <= double.Pi, RhinoReason.OutOfRange, angle))
                    >> IO.lift(() => ignore(light.SpotAngleRadians = angle / 2d)))),
            Number(lamp, "HotSpot", Scale.Percent, spot.HotSpot, static light => light.HotSpot, static (light, value) => light.HotSpot = value),
            Radius(lamp, spot.Radius),
        ],
        LightShape.RectangularLight or LightShape.LinearLight => SceneLightHandles.Sides(lamp.Spec.Shape).Map(sides =>
            Seq(Dimension(lamp, "Length", sides.Length, length: true), Dimension(lamp, "Width", sides.Width, length: false))).IfNone([]),
        LightShape.DirectionalLight or LightShape.AmbientLight => [],
    };

    private View Radius(LightState lamp, double amount)
        => Number(lamp, "Radius", s_length, amount, static light => light.Radius, static (light, radius) => light.Radius = radius, spatial: true);

    private View Dimension(LightState lamp, string key, Vector3d axis, bool length) {
        double metersPerUnit = LengthUnit.Scale(Room.Document.ModelUnits, in LengthUnit.Meters);
        Scale range = s_length.Above(Room.Document.ModelAbsoluteTolerance * metersPerUnit);
        return Number(lamp, key, range, axis.Length * metersPerUnit, value => Step.Then<Light>(light =>
            from shape in IO.lift(() => LightShape.Of(light).Bind(found => found.ToFin(Fault.Of(RhinoReason.Invalid, lamp.Id))))
            from sized in IO.lift(SceneLightHandles.Sized(shape, length, value / metersPerUnit, Room.Document.ModelAbsoluteTolerance))
            from applied in sized.Written().Run(light)
            select applied), spatial: true);
    }

    private View Number(LightState lamp, string key, Scale scale, double amount, Func<Light, double> read, Action<Light, double> write, bool spatial = false) {
        double factor = spatial ? LengthUnit.Scale(Room.Document.ModelUnits, in LengthUnit.Meters) : 1d;
        return Number(lamp, key, scale, amount * factor, value => Step.Set(read, write, value / factor), spatial);
    }

    private View Number(LightState lamp, string key, Scale scale, double amount, Func<double, Step<Light>> change, bool spatial = false)
        => Value(key, (spatial ? RhinoQuantities.Of(Room.Document, Space.Model) : Editor.State.Format).Write(scale.Notation, amount),
            workspace => SceneLighting.Number(workspace, lamp, key, scale, amount, change));

    private View Value(string key, string value, Func<Workspace, IO<Unit>> set)
        => Form.Button(Action(key, set) with {
            Name = Wording.Write(Editor.State.Format.Culture, "SceneLight.Value", ("name", Word(key)), ("value", value)),
        }, Editor.State).Stretched(PhysicalAxis.Horizontal);

    private View Button(string key, Func<Workspace, IO<Unit>> run) => Form.Button(Action(key, run), Editor.State);

    private Rasm.Skia.Interfaces.Operation<Workspace> Action(string key, Func<Workspace, IO<Unit>> run)
        => Row.Run<Workspace>(Word(key), workspace => run(workspace)) with { Key = new Key.Named(key) };

    private View.Opening Menu(string key, Seq<Row<Workspace>> rows)
        => new(new View.Text(Word(key)) { Role = TypeRole.Label },
            new Lazy<View>(() => new Menu<Workspace>(rows, Editor.State))) {
            Key = new Key.Named(key),
            Spoken = Accessible.Derived with { Role = AccessRole.MenuButton, Label = Word(key) },
        };
}
