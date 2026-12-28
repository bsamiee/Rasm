using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;

namespace MaterialStudio.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ToolSheet {
    private const float Width = 300f;
    private const float HeightShare = 2f / 3f;

    internal static View Drawn(SessionView session, Tool<StudioState> tool, Option<View> tabs, Option<TextField> search, Form<StudioState> form) {
        bool docked = session.Panel == PanelState.Docked;
        Seq<Row<StudioState>> actions = tool.Actions.Filter(action => form.State.Targets.Head.Exists(action.Shown)).Map(static Row<StudioState> (action) => action);
        View sheet = new View.Flex(PhysicalAxis.Vertical, [
            .. tabs.Filter(_ => docked).Map(static view => view with { BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new StyleLength { Controls = 1f })) }).ToSeq(),
            .. search.Map(field => Searched(field, tool)).ToSeq(),
            new View.Scroll(PhysicalAxis.Vertical, form) { Key = tool.Key }.Grown(),
            .. actions.IsEmpty ? [] : Seq(View.Divider(PhysicalAxis.Vertical), new Toolbar<StudioState>(actions, form.State) {
                Axis = PhysicalAxis.Horizontal, Gap = Gap.Cell, Labels = LabelPresentation.Labeled, Align = UnitPoint.Center,
            }.Stretched(PhysicalAxis.Horizontal)),
        ]) {
            Gap = Gap.Inset,
            Style = StyleRole.Panel,
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
        };
        return docked ? sheet.Grown() : sheet with {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength(Width)), Sizing.Content with {
                Limits = new Limits(None, Some(new StyleLength(session.Stage.Bounds.Height * HeightShare))),
            }),
        };
    }

    private static View Searched(TextField search, Tool<StudioState> tool) {
        string prompt = tool.Help.IfNone(tool.Name);
        return search with {
            Value = search.Value with { Name = prompt, Domain = new Domain<string>.Text(new TextRules { Placeholder = prompt }) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
    }
}
