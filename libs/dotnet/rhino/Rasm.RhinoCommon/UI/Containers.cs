using Eto.Forms;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino.UI.Controls;
using SuperLinq;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TabRow(string Caption, IterableNE<Child> Body) {
    public Option<IconResource> Icon { get; init; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record ContainerRow {
    public sealed record Split(string Name, IterableNE<Child> First, IterableNE<Child> Second) : ContainerRow {
        public double Position { get; init; } = 0.5d;
        public Option<Action<Splitter>> Configure { get; init; }
    }

    public sealed record Tabs(IterableNE<TabRow> Pages) : ContainerRow;

    public sealed record Disclosure(string Caption, IterableNE<Child> Body) : ContainerRow {
        public bool Expanded { get; init; } = true;
    }

    public sealed record Tiles(IterableNE<Command<Invoke>> Cells) : ContainerRow;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Containers {

    // --- [FRAMES]

    public static IO<T> Frame<T>(Func<T> create) where T : Container => use(IO.lift(create), Emptied);

    private static IO<Unit> Emptied(Container frame)
        => IO.lift(frame is StackLayout stack ? stack.Items.Clear : frame.RemoveAll).Finally(IO.lift(frame.Dispose));

    public static IO<Control> Grid(params Seq<TableRow> rows)
        => Frame(() => new TableLayout(rows) { Padding = 0, Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Table) }).Map(static Control (grid) => grid);

    public static IO<Control> Stacked(RhinoLayout.SpacingType spacing, params Seq<StackLayoutItem> items)
        => Frame(() => new StackLayout([.. items]) { Spacing = RhinoLayout.StackedSpacing(Orientation.Vertical, spacing), HorizontalContentAlignment = HorizontalAlignment.Stretch }).Map(static Control (stack) => stack);

    // --- [REALIZATION]

    public static IO<Control> Realize(ContainerRow row, RowScope scope)
        => row.Switch(
            scope,
            split: static (held, split) => Split(split, held),
            tabs: static (held, tabs) => Tabs(tabs, held),
            disclosure: static (held, disclosure) => SectionHolder.Disclose(disclosure, held).Map(static holder => (Control)holder),
            tiles: static (held, tiles) => Tiles(tiles, held));

    // --- [SPLITS]

    private static IO<Control> Split(ContainerRow.Split split, RowScope scope)
        => from splitter in use(() => new Splitter { ID = split.Name, FixedPanel = SplitterFixedPanel.None, SplitterWidth = RhinoLayout.SplitterWidth })
           let stored = scope.Settings.Map(node => Preference.Setting(node, "Position", split.Position, hidden: true))
           from position in stored.Map(static held => held.Read).IfNone(IO.pure(split.Position))
           from first in ViewOps.Realize(toSeq(split.First), scope)
           from second in ViewOps.Realize(toSeq(split.Second), scope)
           from configured in IO.lift(() => {
               split.Configure.Iter(configure => configure(splitter));
               (splitter.Panel1, splitter.Panel2, splitter.RelativePosition) = (first, second, position);
           })
           from attached in Subscriptions.On<EventArgs>(h => splitter.PositionChangeCompleted += h, h => splitter.PositionChangeCompleted -= h)
               .Attach(_ => stored.Traverse(held => IO.lift(() => splitter.RelativePosition).Bind(held.Write)).As().Map(static _ => unit))
           select (Control)splitter;

    // --- [TABS]

    private static IO<Control> Tabs(ContainerRow.Tabs tabs, RowScope scope)
        => from control in use(static () => new TabControl())
           from pages in toSeq(tabs.Pages.IndexBy(static page => page.Caption, StringComparer.Ordinal)).MapM(held =>
               from tab in use(static () => new TabPage())
               let page = held.item
               let paged = scope.Within(page.Caption, held.index).Separated(visible: false)
               from body in ViewOps.Realize(toSeq(page.Body), paged)
               from placed in IO.lift(() => {
                   (tab.Text, tab.Content) = (LocalText.Of(page.Caption).Local, body);
                   control.Pages.Add(tab);
               })
               from themed in page.Icon.Traverse(icon => Icons.Themed(icon, IconSlot.Small, control, frames => tab.Image = frames)).As()
               from sections in paged.OnVisibility(visible => SectionHolder.HolderVisible(body, visible))
               select (Tab: tab, Scope: paged))
           let shown = scope.Visibility.Bind(visible => Products.Each(pages.Map(page => page.Scope.Shown(visible && ReferenceEquals(page.Tab, control.SelectedPage)))).Map(static _ => unit))
           from enclosing in scope.OnVisibility(_ => shown)
           from selected in Subscriptions.On<EventArgs>(h => control.SelectedIndexChanged += h, h => control.SelectedIndexChanged -= h).Attach(_ => shown)
           select (Control)control;

    // --- [TILES]

    private static IO<Control> Tiles(ContainerRow.Tiles tiles, RowScope scope)
        => from row in use(static () => new TopRowButtonLayout { ItemPadding = RhinoLayout.Padding(RhinoLayout.PaddingType.ButtonRow) })
           from cells in toSeq(tiles.Cells).MapM(command => CommandHost.Open([[command]], scope).Bind(static host => host.Buttons(IconSlot.PanelButton)))
           from configured in IO.lift(() => cells.Iter(cell => row.Items.Add(cell)))
           select (Control)row;
}
