using System.Globalization;
using System.Numerics;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Check {
    public static readonly Check Off = new(None);
    public static readonly Check On = new(Some(StyleState.Chosen));
    public static readonly Check Mixed = new(Some(StyleState.Mixed));

    internal Option<StyleState> State { get; }

    internal static Check Of(Option<bool> value)
        => value.Match(
            Some: static on => on switch {
                true => On,
                false => Off,
            },
            None: static () => Mixed);
}

public closed record AccessValue {
    public string Spoken(CultureInfo culture)
        => this switch {
            Text { Value: var text } => text,
            Ranged ranged => ranged.Axis.Match(
                Some: axis => axis.Spoken((float)ranged.Value, new QuantityFormat(culture)),
                None: () => string.Create(culture, $"{ranged.Share:P0}")),
            Point { Plane: var plane, At: var at } => plane.Spoken(at, culture),
        };

    public sealed record Text(string Value) : AccessValue;

    public sealed record Ranged(double Value, double Min, double Max) : AccessValue {
        public Ranged(Axis axis, double value) : this(value, axis.Domain.Low, axis.Domain.High) => Axis = axis;

        public Option<Axis> Axis { get; private init; }

        internal double Share
            => (Max - Min, double.IsFinite(Value)) switch {
                ( > 0d, true) => (Value - Min) / (Max - Min),
                _ => 0d,
            };
    }

    public sealed record Point(PlotPlane Plane, Vector2 At) : AccessValue;
}
