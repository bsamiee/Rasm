using GrasshopperIO;
using Rasm.Editing;
using Rasm.Grasshopper.Components;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record WidgetSeat(string Id, Name Name, string Caption, ViewportWidget Widget) {
    internal static readonly Key Whole = new Key.Path([]);

    internal sealed record Input(Port Port, ViewportWidget Widget) : WidgetSeat(Port.Key.ToString(), Port.Key, Port.Nomen.Name, Widget);

    internal sealed record Argument(string Id, Name Name, string Caption, ViewportWidget Widget, Seq<(Key At, Port Port)> Inputs)
        : WidgetSeat(Id, Name, Caption, Widget);

    internal Option<Port> Origin
        => this switch {
            Input { Port: var port } => Some(port),
            Argument => None,
        };

    internal Option<Name> Last
        => this switch {
            Input { Port: var port } => Some(port.Key),
            Argument { Inputs: var inputs } => inputs.Last.Map(static input => input.Port.Key),
        };
}
