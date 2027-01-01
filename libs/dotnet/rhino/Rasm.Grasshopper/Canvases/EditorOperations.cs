using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditorOperations {
    private static readonly ConditionalWeakTable<Canvas, Atom<Seq<CanvasCommand>>> s_panels = [];

    // --- [EDITOR]

    extension(Editor) {
        public static IO<Editor> Open(bool visible = true, Option<string> layout = default)
            => InstalledPlugins.Attainable(LoadState.Editor).Bind(static attainable => IO.lift(Fault.Unless(attainable, RhinoReason.Unavailable, nameof(Editor))))
                >> InstalledPlugins.Reached(LoadState.Plugins)
                >> IO.lift(Fin<Editor> () => Editor.Instance switch {
                    { IsDisposed: true } => Fault.Of(RhinoReason.Unavailable, nameof(Editor)),
                    var live => Conversions.Required(visible || live is null ? Editor.ShowEditor(visible) : live, subject: nameof(Editor))
                        .Map(editor => layout.Iter(editor.Tabs.ApplyLayout).Return(editor)),
                }).OnMainThread;
    }

    extension(Editor editor) {
        public IO<Unit> Add(params Seq<CanvasCommand> commands)
            => Scopes.Attached(
                from live in Scopes.Acquired(atomIO(value: true), static active => active.SwapIO(static _ => false).Map(unit))
                let canvas = editor.Canvas
                let items = commands.Map(command => (command with { Requires = actions => live.Value && command.Requires(actions) }).Resolved()).Strict()
                let menu = items.Choose(static command => command.Placed()).Strict()
                let leaves = items.Bind(static command => command.Leaves).Strict()
                let shortcuts = leaves.Filter(static command => command.Shortcut is not Keys.None
                    && command.Action is not CanvasAction.Choice && (command.Action is CanvasAction.Picked || !command.Menu)).ToLookup(static command => command.Shortcut)
                from added in when(!menu.IsEmpty, Menued(editor, canvas, menu)).As()
                from contextual in when(leaves.Exists(static command => command.Context.IsSome),
                    from panels in IO.lift(() => s_panels.GetValue(canvas, static _ => Atom(Seq<CanvasCommand>())))
                    from listed in Scopes.Acquired(panels.SwapIO(held => held + items),
                        _ => panels.SwapIO(held => toSeq(held.Except<CanvasCommand>(items, ReferenceEqualityComparer.Instance)).Strict()).Map(unit))
                    from opened in HostEvent.Of<PopulateContextMenuEventArgs>(handler => canvas.PopulateContextMenu += handler, handler => canvas.PopulateContextMenu -= handler)
                        .Within(args => Contextual(canvas, items, args))
                    select unit).As()
                from keyed in when(shortcuts.Count > 0,
                    HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
                        .Within(args => unless(args.Handled, IO.lift(() => Keyed(canvas, shortcuts[args.KeyData], args)).Flatten()).As())).As()
                select unit).OnMainThread;

        public IO<Seq<(Option<string> Key, Seq<MenuItem> Parents, MenuItem Item)>> Shortcuts {
            get {
                static Seq<(Option<string> Key, Seq<MenuItem> Parents, MenuItem Item)> Walk(Seq<MenuItem> parents, MenuItemCollection items)
                    => toSeq(items).Bind(item => item switch {
                        ISubmenu { Items.Count: > 0 } branch => Walk(parents.Add(item), branch.Items),
                        SeparatorMenuItem => [],
                        _ => Seq((parents.Add(item).Traverse(static member => Conversions.Present(member.Text)).As().Map(static names => string.Join('/', names)), parents, item)),
                    }).Strict();

                return IO.lift(() => Conversions.Required(editor.Menu, subject: nameof(editor.Menu)).Map(static menu => Walk([], menu.Items))).OnMainThread;
            }
        }

        public IO<Unit> Rebind(Map<string, Keys> shortcuts)
            => editor.Shortcuts.Bind(items => {
                Seq<(MenuItem Item, Seq<string> Names)> rows = items.Map(static entry =>
                    (entry.Item, (entry.Key.ToSeq() + Conversions.Present(entry.Item.Text).ToSeq()).Distinct())).Strict();
                Dictionary<string, int> counts = rows.Bind(static row => row.Names).CountBy(static name => name, StringComparer.Ordinal).ToDictionary(StringComparer.Ordinal);
                return rows.Choose(entry => entry.Names.Filter(name => counts[name] is 1).Choose(shortcuts.Find).Head
                        .Map(shortcut => Scopes.Changed(entry.Item, static item => item.Shortcut, _ => shortcut)))
                    .IterM(identity);
            }).OnMainThread;
    }

    // --- [ATTACHMENT]

    internal static IO<Unit> Opened(Func<Editor, IO<Unit>> attach)
        => InstalledPlugins.Reached(LoadState.Editor) >> (
            from editor in IO.lift(static () => Optional(Editor.Instance).Filter(static host => !host.IsDisposed)
                .ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Editor))))
            from opened in UntilClosed(HostEvent.Of<EventArgs>(handler => editor.Closed += handler, handler => editor.Closed -= handler), attach(editor))
            select unit).OnMainThread;

    private static IO<Unit> UntilClosed(HostEvent<EventArgs> closed, IO<Unit> open)
        => Scopes.Owned(open).Bind(held => Scopes.Restoring(closed.Within(_ => held.Release, Delivery.Posted).Scoped(Some(held.Scope)), held.Release));

    // --- [PANELS]

    internal static IO<Unit> Panelled(IDocumentObject owner, InputPanel panel)
        => IO.lift(() => {
            Canvas? canvas = Editor.Instance?.Canvas;
            return canvas is { AllowedActions.AllowObjectMenu: true, Document: { } document } && ReferenceEquals(owner.Document, document)
                && ReferenceEquals(document.Objects.Find(owner.InstanceId), owner) && s_panels.TryGetValue(canvas, out Atom<Seq<CanvasCommand>>? panels)
                ? Append(canvas, panels.Value) : unitIO;

            IO<Unit> Append(Canvas target, Seq<CanvasCommand> commands) {
                SelectionResult hit = CanvasOperations.Pick(owner, target.Map(Mouse.Position, CoordinateSystem.Screen, CoordinateSystem.Content));
                return commands.Choose(command => command.Placed(Some(hit))).IterM(command => Appended(target, panel, command, hit));
            }
        }).Flatten();

    private static IO<Unit> Appended(Canvas canvas, InputPanel panel, CanvasCommand command, SelectionResult pick)
        => command.Action switch {
            CanvasAction.Group { Commands: var children } => (
                from category in Scopes.Acquired(IO.lift(() => panel.BeginCategory(command.Nomen.Name)))
                from buttons in children.IterM(child => Appended(canvas, panel, child, pick))
                select unit).Bracket(),
            CanvasAction.Choice choice =>
                from radios in command.Radios(choice, canvas, Some(pick), (name, active, choose) =>
                    new RadioToggle(command.Icon.ValueUnsafe(), name.WithSection(command.Nomen.Name), active, choose) {
                        Enabled = command.Available(canvas, Some(pick)),
                        Style = Styled(command),
                    }, static (radio, active) => radio.SetState(active))
                from added in IO.lift(() => panel.AddBar(drawCategoryLabels: false, [.. radios]))
                select unit,
            CanvasAction.Toggle toggle =>
                command.Toggled(toggle, canvas, Some(pick), (active, choose) =>
                    panel.AddCheck(command.Nomen.Name, active, choose, command.Nomen.Info), static (check, active) => check.Checked = active)
                    .Map(check => ignore(check.Enabled = command.Available(canvas, Some(pick)))),
            CanvasAction.Number number =>
                from control in command.Bound(number.State.Read, canvas, Some(pick), (initial, set) => {
                    NumberSlider slider = new(command.Nomen, initial, value => set(number.Set(value))) { Enabled = command.Available(canvas, Some(pick)) };
                    slider.Slider.GripDisplay = number.Grip;
                    _ = number.GripColour.Iter(colour => slider.Slider.GripColour = colour);
                    _ = number.Format.Iter(format => slider.Slider.Format = format);
                    return slider;
                }, static (control, value) => control.Slider.SetLimits(value))
                from added in IO.lift(() => panel.AddBar(drawCategoryLabels: false, control))
                select unit,
            CanvasAction.Run or CanvasAction.Picked =>
                IO.lift(() => panel.AddBar(drawCategoryLabels: false, new PushButton(command.Icon.ValueUnsafe(), command.Nomen, () => command.Execute(canvas, Some(pick))) {
                    Enabled = command.Available(canvas, Some(pick)),
                    Style = Styled(command),
                })).Map(unit),
        };

    private static IconTextStyle Styled(CanvasCommand command) => command.Icon.IsSome ? IconTextStyle.Both : IconTextStyle.Text;

    // --- [MENUS]

    private static IO<Unit> Menued(Editor editor, Canvas canvas, Seq<CanvasCommand> commands)
        => from host in IO.lift(() => Conversions.Cast<EditorMainMenu>(editor.Menu))
           from name in IO.lift(static () => Session.PlugIn.Map(static plugIn => new Nomen(plugIn.Name, plugIn.Description))
               | Session.Assembly.Bind(static assembly => Conversions.Required(assembly.GetName().Name)).Map(static name => new Nomen(name, name)))
           from menu in Scopes.Acquired(IO.lift(() => new SubMenuItem { Text = name.Name, ToolTip = name.Info }))
           let refresh = CanvasCommand.Opening(menu) + CanvasOperations.Changed(canvas).Shared()
           from items in commands.MapM(command => command.Items(canvas, None, Some(refresh)))
           from added in IO.lift(() => menu.Items.AddRange(items.Flatten()))
           from placed in Scopes.Acquired(
               IO.lift(() => host.Items.Insert(Conversions.Present(host.Items.IndexOf(host.Help)).IfNone(host.Items.Count), menu)),
               _ => IO.lift(() => host.Items.Remove(menu)).Map(unit))
           select unit;

    private static IO<Unit> Contextual(Canvas canvas, Seq<CanvasCommand> commands, PopulateContextMenuEventArgs args)
        => Picked(canvas, args.MouseEvent.Location)
            .Filter(hit => !canvas.AllowedActions.AllowObjectMenu || hit.Document.Objects.Find(hit.ObjectUnderPick) is null)
            .Map(pick => commands.Choose(command => command.Placed(Some(pick))).Strict() switch {
                [] => unitIO,
                var placed => UntilClosed(HostEvent.Of<EventArgs>(handler => args.Menu.Closed += handler, handler => args.Menu.Closed -= handler),
                    from rows in placed.MapM(command => command.Items(canvas, Some(pick)))
                    let items = rows.Flatten().Strict()
                    let menu = args.Menu
                    let prior = menu.Items.Count
                    from split in when(args.IsMenu && !items.IsEmpty, IO.lift(() => menu.AddSeparator())).As()
                    from separator in Scopes.Acquired(IO.lift(() => menu.Items.Count > prior ? Some(menu.Items[prior]) : None))
                    let added = separator.ToSeq() + items
                    from removed in Scopes.Released(IO.lift(() => added.Iter(item => menu.Items.Remove(item))).OnMainThread)
                    from listed in IO.lift(() => menu.Items.AddRange(items))
                    select unit),
            }).IfNone(unitIO);

    // --- [SHORTCUTS]

    private static IO<Unit> Keyed(Canvas canvas, IEnumerable<CanvasCommand> commands, KeyEventArgs args) {
        Lazy<Option<SelectionResult>> hovered = new(() => Hovered(canvas));
        return toSeq(commands).Choose(command => {
            Option<SelectionResult> pick = command.Context.Match(
                Some: matches => hovered.Value.Filter(matches),
                None: () => command.Action is CanvasAction.Picked ? hovered.Value.Filter(static hit => hit.Kind is not Pick.None) : None);
            return Conversions.Present((command.Context.IsNone || pick.IsSome) && command.Available(canvas, pick), (Command: command, Pick: pick));
        }).Head.Traverse(chosen => IO.lift(() => args.Handled = true) >> IO.lift(() => chosen.Command.Execute(canvas, chosen.Pick))).As().Map(unit);
    }

    private static Option<SelectionResult> Hovered(Canvas canvas) {
        PointF point = canvas.PointFromScreen(Mouse.Position);
        return Conversions.Present(new RectangleF(canvas.Size).Contains(point), point).Bind(inside => Picked(canvas, inside));
    }

    // --- [PLACES]

    private static Option<SelectionResult> Picked(Canvas canvas, PointF control)
        => Optional(canvas.Document).Map(_ => canvas.ResolvePick(canvas.Map(control, CoordinateSystem.Control, CoordinateSystem.Content),
            includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true));
}
