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
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditorOperations {
    private sealed record PanelCommands(Seq<CanvasCommand> Items);

    private static readonly ConditionalWeakTable<Canvas, Atom<Seq<PanelCommands>>> s_panels = [];

    // --- [EDITOR]

    extension(Editor) {
        public static IO<Editor> Open(bool visible = true, Option<string> layout = default)
            => InstalledPlugins.Attainable(LoadState.Editor).Bind(static attainable => IO.lift(Fault.Unless(attainable, RhinoReason.Unavailable, nameof(Editor))))
                >> InstalledPlugins.Reached(LoadState.Plugins)
                >> IO.lift(() => Conversions.Required(Editor.ShowEditor(visible, layout.ValueUnsafe()), subject: nameof(Editor))).OnMainThread;
    }

    extension(Editor editor) {
        public IO<Unit> Add(params Seq<CanvasCommand> commands) => Scopes.Attached(IO.lift(() => Registered(editor, commands)).Flatten()).OnMainThread;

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
                HashMap<string, MenuItem> unique = toHashMap(toSeq(items.Bind(static entry => (entry.Key.ToSeq() + Conversions.Present(entry.Item.Text).ToSeq()).Distinct()
                    .Map(name => (Name: name, entry.Item))).GroupBy(static entry => entry.Name, StringComparer.Ordinal))
                    .Choose(static group => group.Take(2).ToArray() is [var single] ? Some((group.Key, single.Item)) : None));
                return items.Choose(entry => (entry.Key.Filter(name => unique.ContainsKey(name)).Bind(shortcuts.Find) || Conversions.Present(entry.Item.Text).Filter(name => unique.ContainsKey(name)).Bind(shortcuts.Find))
                        .Map(shortcut => Scopes.Changed(() => entry.Item.Shortcut, value => entry.Item.Shortcut = value, shortcut)))
                    .IterM(identity);
            }).OnMainThread;
    }

    // --- [ATTACHMENT]

    internal static IO<Unit> Opened(Func<Editor, IO<Unit>> attach)
        => InstalledPlugins.Reached(LoadState.Editor) >> (
            from scope in IO.env
            from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            from released in Scopes.Released(Scopes.Clear(slot).OnMainThread)
            from followed in Followed(attach, slot, scope)
            select unit).OnMainThread;

    private static IO<Unit> Followed(Func<Editor, IO<Unit>> attach, Ref<Option<Owned<Unit>>> slot, EnvIO scope) {
        IO<Option<Editor>> current = IO.lift(static () => Optional(Editor.Instance));
        IO<Unit> Watch() => Scopes.Replace(slot, MainLoop.Idle.Within(_ => current.Bind(found => found.Traverse(Mount).As()).Map(unit))).Scoped(Some(scope));
        IO<Unit> Mount(Editor editor)
            => Scopes.Replace(slot, attach(editor)
                >> HostEvent.Of<EventArgs>(handler => editor.Closed += handler, handler => editor.Closed -= handler).Within(_ => Watch())).Scoped(Some(scope));
        return current.Bind(found => found.Match(Some: Mount, None: Watch));
    }

    internal static IO<Unit> Registered(Editor editor, Seq<CanvasCommand> commands) {
        Canvas canvas = editor.Canvas;
        Seq<CanvasCommand> menu = commands.Choose(static command => Placed(command, static placed => placed.Menu)).Strict();
        ILookup<Keys, CanvasCommand> shortcuts = commands.Bind(static command => Shortcuts(command)).ToLookup(static command => command.Shortcut);
        return from added in when(!menu.IsEmpty, Menued(editor, canvas, menu)).As()
               from contextual in when(commands.Exists(HasContext),
                   from listed in RegisteredPanels(canvas, new PanelCommands(commands))
                   from opened in HostEvent.Of<PopulateContextMenuEventArgs>(handler => canvas.PopulateContextMenu += handler, handler => canvas.PopulateContextMenu -= handler)
                       .Within(args => Contextual(canvas, commands, args))
                   select unit).As()
               from keyed in when(shortcuts.Count > 0,
                   HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
                       .Within(args => unless(args.Handled, IO.lift(() => Keyed(canvas, shortcuts[args.KeyData], args)).Bind(static keyed => keyed)).As())).As()
               select unit;
    }

    // --- [PANELS]

    private static IO<Unit> RegisteredPanels(Canvas canvas, PanelCommands batch)
        => from panels in IO.lift(() => s_panels.GetValue(canvas, static _ => Atom(Seq<PanelCommands>())))
           from added in Scopes.Acquired(panels.SwapIO(held => held.Add(batch)),
               _ => panels.SwapIO(held => held.Filter(item => !ReferenceEquals(item, batch)).Strict()).Map(unit))
           select unit;

    internal static IO<Unit> Panelled(IDocumentObject owner, InputPanel panel)
        => from target in IO.lift(() => Optional(Editor.Instance?.Canvas).Filter(canvas => canvas.AllowedActions.AllowObjectMenu
               && owner.Document is { } document && ReferenceEquals(canvas.Document, document) && ReferenceEquals(document.Objects.Find(owner.InstanceId), owner)))
           from added in target.Traverse(canvas =>
               from hit in IO.lift(() => CanvasOperations.Pick(owner, canvas.Map(Mouse.Position, CoordinateSystem.Screen, CoordinateSystem.Content)))
               from registrations in IO.lift(() => s_panels.GetValue(canvas, static _ => Atom(Seq<PanelCommands>())))
               from appended in Contributed(registrations, hit).MapM(command => Appended(canvas, panel, command, hit))
               select unit).As()
           select unit;

    private static Seq<CanvasCommand> Contributed(Atom<Seq<PanelCommands>> registrations, SelectionResult pick)
        => registrations.Value.Bind(batch => batch.Items.Choose(command => Placed(command, placed => Matches(placed, pick)))
            .Map(command => command with { Enabled = held => registrations.Value.Exists(live => ReferenceEquals(live, batch)) && command.Enabled(held) }));

    private static IO<Unit> Appended(Canvas canvas, InputPanel panel, CanvasCommand command, SelectionResult pick)
        => command.Action switch {
            CanvasAction.Group categoryAction => (
                from category in Scopes.Acquired(IO.lift(() => panel.BeginCategory(command.Nomen.Name)))
                from buttons in categoryAction.Commands.MapM(child => Appended(canvas, panel, child.Under(command), pick))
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
                from control in command.Bound(number.Reading, canvas, Some(pick), (initial, set) => {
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
           from changed in IO.lift(static () => Atom(value: false))
           let refresh = HostEvent.Of(changed).Signal()
           from menu in Scopes.Acquired(IO.lift(() => new SubMenuItem { Text = name.Name, ToolTip = name.Info }))
           from items in Scopes.Acquired(commands.MapM(command => command.Items(canvas, None, Some(menu), Some(refresh))).Map(static rows => rows.Flatten().Strict()))
           from added in IO.lift(() => menu.Items.AddRange(items))
           from placed in Scopes.Acquired(
               IO.lift(() => host.Items.Insert(Conversions.Present(host.Items.IndexOf(host.Help)).IfNone(host.Items.Count), menu)),
               _ => IO.lift(() => host.Items.Remove(menu)).Map(unit))
           let publish = changed.SwapIO(static before => !before).Map(unit)
           from watched in CanvasOperations.Follow(canvas, publish)
           select unit;

    private static IO<Unit> Contextual(Canvas canvas, Seq<CanvasCommand> commands, PopulateContextMenuEventArgs args)
        => from found in IO.lift(() => Picked(canvas, args.MouseEvent.Location).Filter(hit => hit.Kind switch {
            Pick.ForegroundObject or Pick.BackgroundObject => !canvas.AllowedActions.AllowObjectMenu,
            _ => !canvas.AllowedActions.AllowObjectMenu || hit.Document.Objects.Find(hit.ObjectUnderPick) is null,
        }))
           from items in found.Traverse(pick => commands.Choose(command => Placed(command, placed => Matches(placed, pick)))
               .MapM(command => command.Items(canvas, Some(pick), None)).Map(static nested => nested.Flatten().Strict())).As()
           from added in items.Filter(static held => !held.IsEmpty).Traverse(held =>
               from separated in when(args.IsMenu, IO.lift(() => args.Menu.AddSeparator()).Map(unit)).As()
               from listed in IO.lift(() => args.Menu.Items.AddRange(held))
               from closing in IO.lift(() => Discarded(args.Menu, held))
               select unit).As()
           select unit;

    private static Unit Discarded(ContextMenu menu, Seq<MenuItem> items) {
        void Closed(object? sender, EventArgs args) {
            menu.Closed -= Closed;
            Application.Instance.AsyncInvoke(() => {
                items.Iter(item => menu.Items.Remove(item));
                items.Iter(static item => item.Dispose());
            });
        }

        menu.Closed += Closed;
        return unit;
    }

    // --- [SHORTCUTS]

    private static Seq<CanvasCommand> Shortcuts(CanvasCommand command, Option<CanvasCommand> parent = default) {
        CanvasCommand placed = Inheriting(command, parent);
        return placed.Action switch {
            CanvasAction.Group group => group.Commands.Bind(child => Shortcuts(child.Under(placed), placed)),
            CanvasAction.Choice => [],
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Toggle or CanvasAction.Number
                => placed.Shortcut is Keys.None || (placed.Action is not CanvasAction.Picked && placed.Menu) ? [] : [placed],
        };
    }

    private static IO<Unit> Keyed(Canvas canvas, IEnumerable<CanvasCommand> commands, KeyEventArgs args) {
        Lazy<Option<SelectionResult>> hovered = new(() => Hovered(canvas));
        return toSeq(commands).Choose(command => Targeted(command, hovered).Filter(pick => command.Available(canvas, pick)).Map(pick => (Command: command, Pick: pick))).Head
            .Traverse(chosen => IO.lift(() => args.Handled = true) >> IO.lift(() => chosen.Command.Execute(canvas, chosen.Pick))).As().Map(unit);
    }

    private static Option<Option<SelectionResult>> Targeted(CanvasCommand command, Lazy<Option<SelectionResult>> hovered)
        => (command.Action, command.Context.IsSome) switch {
            (_, true) => hovered.Value.Filter(hit => Matches(command, hit)).Map(static hit => Some(hit)),
            (CanvasAction.Picked, false) => Some(hovered.Value.Filter(static hit => hit.Kind is not Pick.None)),
            (CanvasAction.Run or CanvasAction.Toggle or CanvasAction.Number or CanvasAction.Choice or CanvasAction.Group, false) => Some(Option<SelectionResult>.None),
        };

    private static Option<SelectionResult> Hovered(Canvas canvas) {
        PointF point = canvas.PointFromScreen(Mouse.Position);
        return Conversions.Present(new RectangleF(canvas.Size).Contains(point), point).Bind(inside => Picked(canvas, inside));
    }

    // --- [PLACES]

    private static bool HasContext(CanvasCommand command)
        => command.Context.IsSome || (command.Action is CanvasAction.Group group && group.Commands.Exists(HasContext));

    private static CanvasCommand Inheriting(CanvasCommand command, Option<CanvasCommand> parent)
        => command.Menu || command.Context.IsSome ? command : parent.Fold(command, static (held, outer) => held with { Menu = outer.Menu, Context = outer.Context });

    private static Option<CanvasCommand> Placed(CanvasCommand command, Func<CanvasCommand, bool> included, Option<CanvasCommand> parent = default) {
        CanvasCommand placed = Inheriting(command, parent);
        return placed.Action switch {
            CanvasAction.Group group => group.Commands.Choose(child => Placed(child, included, placed)).Strict() switch {
                [] => None,
                var children => Some(placed with { Action = new CanvasAction.Group(children) }),
            },
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Toggle or CanvasAction.Number or CanvasAction.Choice => Conversions.Present(included(placed), placed),
        };
    }

    private static bool Matches(CanvasCommand command, SelectionResult pick) => command.Context.Exists(shown => shown(pick));

    private static Option<SelectionResult> Picked(Canvas canvas, PointF control)
        => Optional(canvas.Document).Map(_ => canvas.ResolvePick(canvas.Map(control, CoordinateSystem.Control, CoordinateSystem.Content),
            includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true));
}
