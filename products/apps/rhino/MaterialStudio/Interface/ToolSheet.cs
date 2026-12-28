using MaterialStudio.Library;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace MaterialStudio.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ToolSheet {
    internal static View Drawn(SessionView session, Tool<StudioState> tool, Option<View> tabs, Option<TextField> search, Form<StudioState> form) {
        bool docked = session.Panel == PanelState.Docked;
        Seq<Row<StudioState>> actions = tool.Actions.Filter(action => form.State.Targets.Head.Exists(action.Shown)).Map(static Row<StudioState> (action) => action);
        View sheet = new View.Flex(PhysicalAxis.Vertical, [
            .. tabs.Filter(_ => docked).Map(static view => view with { BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new StyleLength { Controls = 1f })) }).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, [
                .. tool.Key == StudioTools.Find ? MaterialGallery.Chips(form.State) : [],
                .. search.Map(field => Searched(field, tool)).ToSeq(),
                .. form.State.Targets.Head.Map(state => Docking(state, docked)).ToSeq(),
            ]) { Align = UnitPoint.Center, Gap = Gap.Cell }.Stretched(PhysicalAxis.Horizontal),
            new View.Scroll(PhysicalAxis.Vertical, form) { Key = tool.Key }.Grown(),
            .. actions.IsEmpty ? [] : Seq(View.Divider(PhysicalAxis.Vertical), new Toolbar<StudioState>(actions, form.State) {
                Axis = PhysicalAxis.Horizontal,
            }.Styled(new ToolbarStyle { Labels = LabelPresentation.Labeled, Gap = Some<StyleLength>(Gap.Cell), Align = UnitPoint.Center }).Stretched(PhysicalAxis.Horizontal)),
        ]) {
            Gap = Gap.Inset,
            Style = StyleRole.Panel,
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
        };
        return docked ? sheet.Grown() : sheet with { BoxSizing = Floating(session) };
    }

    private static BoxSizing Floating(SessionView session) {
        SKRect view = session.Stage.Active.Map(static region => region.Frame).IfNone(session.Stage.Bounds);
        return new(new Sizing.Fixed(new StyleLength(float.Clamp(view.Width * 0.45f, 240f, 300f))), Sizing.Content with {
            Limits = new Limits(None, Some(new StyleLength(float.Max(0f, float.Min(view.Height * 2f / 3f, view.Height - 4f * StudioTheme.Control))))),
        });
    }

    private static View Searched(TextField search, Tool<StudioState> tool) {
        string prompt = tool.Help.IfNone(tool.Name);
        return search with {
            Value = search.Value with { Name = prompt, Domain = new Domain<string>.Text(new TextRules { Placeholder = prompt }) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
    }

    private static View Docking(StudioState state, bool docked) {
        string label = docked ? "Float Over the View" : "Dock in Rhino’s Panels";
        return new View.Layers(new View.Layers { Style = new(StyleRole.Pin) { States = docked ? [StyleState.Chosen] : [] } }) {
            Key = new Key.Named(nameof(PanelState.Docked)),
            Style = StyleRole.Button,
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => StudioPanel.Dock(state.Document, !docked)),
                Help = Some<View>(new View.Text(label) { Role = TypeRole.Note }),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
        };
    }
}
