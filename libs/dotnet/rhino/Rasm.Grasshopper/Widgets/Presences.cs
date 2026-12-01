using Eto.Drawing;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Rhino;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Widgets;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Presences {

    // --- [RULES]

    public static WidgetPresence Of<TState>(IDocumentObject owner, Seq<WidgetInput<TState>> inputs, Seq<DeclaredParameter<TState>> declared, WidgetPresence stated, Option<Color> tint) =>
        (owner.Document?.Display.Guises ?? Defaults.UserDefault) switch {
            var guises => stated with {
                Visible = stated.Visible && Drawn(owner),
                Locked = stated.Locked + declared
                    .Map(static (parameter, position) => (Parameter: parameter, Position: position))
                    .Filter(bound => inputs.Exists(port => port.Driven && Moves(bound.Parameter, port)))
                    .Map(static bound => bound.Position),
                StyleSheet = Tinted((tint | inputs.Choose(static port => Optional(port.Parameter.ColourOverride)).Head.Map(static colour => colour.ToEto())).IfNone(guises.Standard.Curves.Colour))
                    .Combine(stated.StyleSheet)
                    .Combine(owner.Selected && owner.Document?.Display.OnlySelected is false && guises.Selected.Curves.HasColour ? Tinted(guises.Selected.Curves.Colour) : WidgetStyleSheet.Empty),
            },
        };

    private static bool Drawn(IDocumentObject owner) =>
        owner is { Activity: ObjectActivity.Enabled, Document: { State: DocumentState.Active, Display: { Enabled: true } display } }
        && (display.DrawWires || display.DrawMeshes)
        && (display.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);

    private static bool Moves<TState>(DeclaredParameter<TState> parameter, WidgetInput<TState> port) =>
        parameter.Set(parameter.State, parameter.Measure.Components.Map((component, at) => parameter.Values[at].Equals(component.Range.High) ? component.Range.Low : component.Range.High).ToArray())
            .Match(Succ: next => !port.Same(parameter.State, next), Fail: static _ => false);

    private static WidgetStyleSheet Tinted(Color colour) => WidgetStyleSheet.Empty.Tinted(new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, colour.R, colour.G, colour.B, colour.A)));

    // --- [CHANGES]

    public static HostEvent<Unit> Changes(IDocumentObject owner, Document document) =>
        Subscriptions.Merged(
            Subscriptions.Inline<ObjectEventArgs>(h => owner.SelectedChanged += h, h => owner.SelectedChanged -= h).Choose(static _ => Some(unit)),
            Subscriptions.Inline<ObjectEventArgs>(h => owner.ActivityChanged += h, h => owner.ActivityChanged -= h).Choose(static _ => Some(unit)),
            Subscriptions.Inline<ObjectEventArgs>(h => owner.DisplayChanged += h, h => owner.DisplayChanged -= h).Choose(static _ => Some(unit)),
            Subscriptions.Inline<DocumentStateEventArgs>(h => document.StateChanged += h, h => document.StateChanged -= h).Choose(static _ => Some(unit)),
            Subscriptions.Inline<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static handler => handler.Invoke)
                .DistinctUntilChanged(
                    static _ => unit,
                    _ => (document.Display.Enabled, document.Display.OnlySelected, document.Display.DrawWires, document.Display.DrawMeshes, document.Display.Guises, Defaults.UserDefault))
                .Choose(static _ => Some(unit)));
}
