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
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public closed record EditorExtension {
    public sealed record Commands(params Seq<CanvasCommand> Items) : EditorExtension;

    public sealed record Attached(Func<Editor, IO<Unit>> Body) : EditorExtension;

    private static readonly ConditionalWeakTable<Canvas, Ref<Seq<PanelCommands>>> s_panels = [];

    private sealed record PanelCommands(Seq<CanvasCommand> Items);

    public static IO<Unit> Attach(Editor editor, params Seq<EditorExtension> extensions)
        => (from commands in IO.lift(() => Registered(editor, toSeq(extensions.OfType<Commands>()).Bind(static batch => batch.Items).Strict())).Flatten()
            from attached in toSeq(extensions.OfType<Attached>()).MapM(extension => extension.Body(editor))
            select unit).BracketFail().OnMainThread;

    public static IO<Unit> Opened(Func<Editor, IO<Unit>> attach)
        => Readiness.Reached(LoadState.Editor) >> (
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

    private static IO<Unit> Registered(Editor editor, Seq<CanvasCommand> commands) {
        Canvas canvas = editor.Canvas;
        Seq<CanvasCommand> menu = commands.Choose(static command => Placed(command, static place => place is CommandPlace.Menu)).Strict();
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

    private static IO<Unit> RegisteredPanels(Canvas canvas, PanelCommands batch)
        => from panels in IO.lift(() => s_panels.GetValue(canvas, static _ => Ref(Seq<PanelCommands>())))
           from added in Scopes.Acquired(panels.SwapIO(held => held.Add(batch)),
               _ => panels.SwapIO(held => held.Filter(item => !ReferenceEquals(item, batch)).Strict()).Map(unit))
           select unit;

    internal static IO<Unit> Panelled(IDocumentObject owner, InputPanel panel)
        => from target in IO.lift(() => Optional(Editor.Instance?.Canvas).Filter(canvas => canvas.AllowedActions.AllowObjectMenu
               && owner.Document is { } document && ReferenceEquals(canvas.Document, document) && ReferenceEquals(document.Objects.Find(owner.InstanceId), owner)))
           from added in target.Traverse(canvas =>
               from hit in IO.lift(() => CanvasEvents.Pick(owner, canvas.Map(Mouse.Position, CoordinateSystem.Screen, CoordinateSystem.Content)))
               from registrations in IO.lift(() => s_panels.GetValue(canvas, static _ => Ref(Seq<PanelCommands>())))
               from appended in registrations.Value.Bind(batch => batch.Items.Choose(command => Placed(command, place => Matches(place, hit)))
                       .Map(command => command with { Enabled = held => registrations.Value.Exists(live => ReferenceEquals(live, batch)) && command.Enabled(held) }))
                   .MapM(command => Appended(canvas, panel, command, hit))
               select unit).As()
           select unit;

    private static IO<Unit> Appended(Canvas canvas, InputPanel panel, CanvasCommand command, SelectionResult pick)
        => command.Action switch {
            CanvasAction.Group categoryAction => (
                from category in Scopes.Acquired(IO.lift(() => panel.BeginCategory(command.Nomen.Name)))
                from buttons in categoryAction.Commands.MapM(child => Appended(canvas, panel, child.Under(command), pick))
                select unit).Bracket(),
            CanvasAction.Choice choice =>
                from checkedAt in choice.Checked.Read
                from shown in IO.lift(static () => Ref(Seq<RadioToggle>()))
                let refresh = shown.ValueIO.Bind(radios => choice.Checked.Read.Map(current => radios.Map(static (radio, index) => (Radio: radio, Index: index))
                    .Filter(row => row.Radio.State != current(row.Index)).Iter(row => row.Radio.SetState(current(row.Index)))))
                from radios in IO.lift(() => choice.Items.Map((item, index) => new RadioToggle(command.Icon.ValueUnsafe(), item.Nomen.WithSection(command.Nomen.Name),
                    checkedAt(index), active => Selected(command, choice, index, active).Execute(canvas, Some(pick), Some(refresh))) {
                    Enabled = command.Available(canvas, Some(pick)),
                    Style = Styled(command),
                }).Strict())
                from held in shown.SwapIO(_ => radios)
                from added in IO.lift(() => panel.AddBar(drawCategoryLabels: false, [.. radios]))
                select unit,
            CanvasAction.Toggle toggle =>
                from active in toggle.State.Read
                from check in IO.lift(() => new CheckBox { Text = command.Nomen.Name, ToolTip = command.Nomen.Info, Checked = active, Enabled = command.Available(canvas, Some(pick)) })
                let refresh = toggle.State.Read.Bind(current => when(check.Checked != current, IO.lift(() => check.Checked = current).Map(unit)).As())
                from hooked in IO.lift(() => check.CheckedChanged += (_, _) => Optional(check.Checked).Iter(chosen =>
                    (command with { Action = new CanvasAction.Run(_ => toggle.State.Read.Bind(current => when(current != chosen, toggle.State.Write(chosen)).As())) })
                        .Execute(canvas, Some(pick), Some(refresh))))
                from added in IO.lift(() => panel.Add(check))
                select unit,
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Edit =>
                IO.lift(() => panel.AddBar(drawCategoryLabels: false, new PushButton(command.Icon.ValueUnsafe(), command.Nomen, () => command.Execute(canvas, Some(pick))) {
                    Enabled = command.Available(canvas, Some(pick)),
                    Style = Styled(command),
                })).Map(unit),
        };

    private static CanvasCommand Selected(CanvasCommand command, CanvasAction.Choice choice, int index, bool active)
        => command with { Action = new CanvasAction.Run(_ => when(active, choice.Checked.Read.Bind(current => when(!current(index), choice.Items[index].Select).As())).As()) };

    private static IconTextStyle Styled(CanvasCommand command) => command.Icon.IsSome ? IconTextStyle.Both : IconTextStyle.Text;

    private static bool HasContext(CanvasCommand command)
        => command.Places.Exists(static place => place is CommandPlace.Context)
            || command.Action is CanvasAction.Group group && group.Commands.Exists(HasContext);

    private static Option<CanvasCommand> Placed(CanvasCommand command, Func<CommandPlace, bool> include, bool inherited = false) {
        bool present = command.Places.IsEmpty ? inherited : command.Places.Exists(include);
        return command.Action switch {
            CanvasAction.Group group => group.Commands.Choose(child => Placed(child, include, present)).Strict() switch {
                [] => None,
                var children => Some(command with { Action = new CanvasAction.Group(children) }),
            },
            _ => Conversions.Present(present, command),
        };
    }

    private static Seq<CanvasCommand> Shortcuts(CanvasCommand command, Seq<CommandPlace> inherited = default) {
        Seq<CommandPlace> places = command.Places.IsEmpty ? inherited : command.Places;
        return command.Action switch {
            CanvasAction.Group group => group.Commands.Bind(child => Shortcuts(child.Under(command), places)),
            CanvasAction.Choice => [],
            CanvasAction.Run or CanvasAction.Edit or CanvasAction.Picked or CanvasAction.Toggle
                => command.Shortcut is Keys.None || (command.Action is not CanvasAction.Picked && places.Exists(static place => place is CommandPlace.Menu))
                    ? [] : [command with { Places = places }],
        };
    }

    private static IO<Unit> Keyed(Canvas canvas, IEnumerable<CanvasCommand> commands, KeyEventArgs args) {
        Lazy<Option<SelectionResult>> hovered = new(() => Hovered(canvas));
        return toSeq(commands).Choose(command => Targeted(command, hovered).Filter(pick => command.Available(canvas, pick)).Map(pick => (Command: command, Pick: pick))).Head
            .Traverse(chosen => IO.lift(() => args.Handled = true) >> IO.lift(() => chosen.Command.Execute(canvas, chosen.Pick))).As().Map(unit);
    }

    private static Option<Option<SelectionResult>> Targeted(CanvasCommand command, Lazy<Option<SelectionResult>> hovered)
        => (command.Action, command.Places.Exists(static place => place is CommandPlace.Context)) switch {
            (_, true) => hovered.Value.Filter(hit => command.Places.Exists(place => Matches(place, hit))).Map(static hit => Some(hit)),
            (CanvasAction.Picked, false) => Some(hovered.Value.Filter(static hit => hit.Kind is not Pick.None)),
            _ => Some(Option<SelectionResult>.None),
        };

    private static Option<SelectionResult> Hovered(Canvas canvas) {
        PointF point = canvas.PointFromScreen(Mouse.Position);
        return Conversions.Present(new RectangleF(canvas.Size).Contains(point), point).Bind(inside => Picked(canvas, inside));
    }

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
           from switched in CanvasEvents.DocumentChanged(canvas).Within(_ => publish)
           from watched in CanvasEvents.InDocument(canvas, document => CanvasEvents.ModelChanged(canvas, document).PerTurn().Within(_ => publish))
           select unit;

    private static IO<Unit> Contextual(Canvas canvas, Seq<CanvasCommand> commands, PopulateContextMenuEventArgs args)
        => from found in IO.lift(() => Picked(canvas, args.MouseEvent.Location).Filter(hit => hit.Kind switch {
            Pick.ForegroundObject or Pick.BackgroundObject => !canvas.AllowedActions.AllowObjectMenu,
            _ => !canvas.AllowedActions.AllowObjectMenu || hit.Document.Objects.Find(hit.ObjectUnderPick) is null,
        }))
           from items in found.Traverse(pick => commands.Choose(command => Placed(command, place => Matches(place, pick)))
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
            Application.Instance.AsyncInvoke(() => items.Iter(item => menu.Items.Remove(item)).Return(items.Iter(static item => item.Dispose())));
        }
        menu.Closed += Closed;
        return unit;
    }

    private static bool Matches(CommandPlace place, SelectionResult pick)
        => place is CommandPlace.Context context && context.Kind == pick.Kind && context.Shown(pick);

    private static Option<SelectionResult> Picked(Canvas canvas, PointF control)
        => Optional(canvas.Document).Map(_ => canvas.ResolvePick(canvas.Map(control, CoordinateSystem.Control, CoordinateSystem.Content),
            includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true));
}
