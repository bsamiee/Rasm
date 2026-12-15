using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RampBar(Bound<ColorRamp> Value) : View.Component {
    public Option<Bound<Selection>> Chosen { get; init; }
    public Seq<(string Name, ColorRamp Value)> Presets { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<(string Name, ColorRamp Value)> offered = Presets + (Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item<ColorRamp>.Named(unit, ramp).Name, ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        });
        View bar = Value.Value.Map(ramp => new Part.Drag<ColorRamp>(Value, Grips.Ramp) {
            Chosen = Chosen,
            Face = (key, _) => Stopped(key),
        }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), Painted(ramp))).IfNone(Reading.Dash) with {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
        return new View.Stack(PhysicalAxis.Horizontal, Seq(bar) + (offered.IsEmpty ? [] : Seq<View>(new Choice<ColorRamp>(new Chosen<ColorRamp>.One(Value)) {
            Form = ControlForm.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(offered.Find(preset => preset.Value.Equals(ramp)).Map(static preset => preset.Name).IfNone(() => Item<ColorRamp>.Named(unit, ramp).Name)) {
                Picture = new ItemPicture.Drawn(Painted(ramp)),
            },
        }))) {
            Gap = Gap.Row,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Value.Name, Help = Value.Help },
        };
    }

    private View Stopped(Key key)
        => new View.Opening(
            new View.Layers { Style = new(StyleRole.Stop) { States = Chosen.Bind(static chosen => chosen.Value).Exists(held => held.Holds(key)) ? [StyleState.Chosen] : [] } },
            new Lazy<View>(() => new ColorBar(Form.Focused(Value, key.Under(Value.Key), Value.Name,
                ramp => ramp.Stops.At(key).Bind(static stop => stop.Color.Literal),
                (ramp, color) => FinSucc(ramp.WithStops(ramp.Stops.Map((stop, index) => Grips.Keyed(index) == key ? stop with { Color = new ColorValue.Fixed(color) } : stop))))) {
                Form = ControlForm.Wheel,
            })) {
            Trigger = new Trigger.Press(),
        };

    private static View Painted(ColorRamp ramp) => ColorBar.Patched([new Material.Gradient(ramp, new GradientShape.Linear(0f))]);
}
