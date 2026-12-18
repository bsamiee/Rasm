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
        => (from commands in IO.lift(() => Registered(editor, toSeq(extensions.OfType<Commands>()).Bind(static group => group.Items).Strict())).Flatten()
            from attached in toSeq(extensions.OfType<Attached>()).MapM(extension => extension.Body(editor))
            select unit).BracketFail().OnMainThread;

    public static IO<Unit> Opened(Func<Editor, IO<Unit>> attach)
        => Readiness.Reached(LoadState.Editor)
            >> IO.lift(static () => Conversions.Required(Editor.Instance, subject: nameof(Editor))).Bind(attach).OnMainThread;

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
                       .Within(args => when(!args.Handled, IO.lift(() => Keyed(canvas, shortcuts[args.KeyData], args))).As())).As()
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
           from added in target.Traverse(canvas => IO.lift(() => {
                   SelectionResult hit = CanvasEvents.Pick(owner, canvas.Map(Mouse.Position, CoordinateSystem.Screen, CoordinateSystem.Content));
                   return s_panels.TryGetValue(canvas, out Ref<Seq<PanelCommands>>? registrations)
                       ? (Pick: hit, Commands: registrations.Value.Bind(batch => batch.Items.Choose(command => Placed(command, place => Matches(place, hit)))
                           .Map(command => Guarded(command, _ => registrations.Value.Exists(held => ReferenceEquals(held, batch)), static _ => true))).Strict())
                       : (Pick: hit, Commands: Seq<CanvasCommand>());
               }).Bind(rows => rows.Commands.MapM(command => Appended(canvas, panel, command, rows.Pick))).Map(unit)).As()
           select unit;

    private static IO<Unit> Appended(Canvas canvas, InputPanel panel, CanvasCommand command, SelectionResult pick)
        => command.Action switch {
            CanvasAction.Group group => (
                from category in Scopes.Acquired(IO.lift(() => panel.BeginCategory(command.Nomen.Name)))
                from buttons in group.Commands.MapM(child => Appended(canvas, panel, Guarded(child, command.Enabled, command.EnabledAt), pick))
                select unit).Bracket(),
            CanvasAction.Choice choice => choice.Checked.Read.Bind(checkedAt => IO.lift(() => {
                bool refreshing = false;
                Seq<RadioToggle> radios = [];
                IO<Unit> refresh = choice.Checked.Read.Map(current => {
                    refreshing = true;
                    try {
                        return radios.Map(static (radio, index) => (radio, index)).Iter(row => row.radio.SetState(current(row.index)));
                    } finally {
                        refreshing = false;
                    }
                });
                radios = choice.Items.Map((item, index) => {
                    CanvasCommand option = command with { Action = new CanvasAction.Run(_ => item.Select) };
                    return new RadioToggle(command.Icon.ValueUnsafe(), item.Nomen.WithSection(command.Nomen.Name), checkedAt(index),
                        active => { if (active && !refreshing) option.Execute(canvas, Some(pick), refresh); }) {
                        Enabled = option.Available(canvas, Some(pick)),
                        Style = command.Icon.IsSome ? IconTextStyle.Both : IconTextStyle.Text,
                    };
                }).Strict();
                _ = panel.AddBar(drawCategoryLabels: false, [.. radios]);
            })),
            CanvasAction.Toggle toggle => toggle.State.Read.Bind(active => IO.lift(() => {
                CheckBox check = new() { Text = command.Nomen.Name, ToolTip = command.Nomen.Info, Checked = active, Enabled = command.Available(canvas, Some(pick)) };
                bool refreshing = false;
                IO<Unit> refresh = toggle.State.Read.Map(current => {
                    refreshing = true;
                    try {
                        check.Checked = current;
                    } finally {
                        refreshing = false;
                    }
                    return unit;
                });
                check.CheckedChanged += (_, _) => {
                    if (!refreshing && check.Checked is { } chosen)
                        _ = (command with { Action = new CanvasAction.Run(_ => toggle.State.Write(chosen)) }).Execute(canvas, Some(pick), refresh);
                };
                panel.Add(check);
            })),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Edit => IO.lift(() => {
                _ = panel.AddBar(drawCategoryLabels: false, new PushButton(command.Icon.ValueUnsafe(), command.Nomen, () => command.Execute(canvas, Some(pick))) {
                    Enabled = command.Available(canvas, Some(pick)),
                    Style = command.Icon.IsSome ? IconTextStyle.Both : IconTextStyle.Text,
                });
            }),
        };

    private static CanvasCommand Guarded(CanvasCommand command, Func<Canvas, bool> enabled, Func<SelectionResult, bool> enabledAt)
        => command with {
            Enabled = canvas => enabled(canvas) && command.Enabled(canvas),
            EnabledAt = pick => enabledAt(pick) && command.EnabledAt(pick),
        };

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
            CanvasAction.Group group => group.Commands.Bind(child => Shortcuts(Guarded(child, command.Enabled, command.EnabledAt), places)),
            CanvasAction.Choice => [],
            CanvasAction.Run or CanvasAction.Edit or CanvasAction.Picked or CanvasAction.Toggle
                => command.Shortcut is Keys.None || (command.Action is not CanvasAction.Picked && places.Exists(static place => place is CommandPlace.Menu))
                    ? [] : [command with { Places = places }],
        };
    }

    private static Unit Keyed(Canvas canvas, IEnumerable<CanvasCommand> commands, KeyEventArgs args) {
        Lazy<Option<SelectionResult>> hovered = new(() => {
            PointF point = canvas.PointFromScreen(Mouse.Position);
            return new RectangleF(canvas.Size).Contains(point) ? Picked(canvas, point) : None;
        });
        return toSeq(commands).Choose(command => {
            bool contextual = command.Places.Exists(static place => place is CommandPlace.Context);
            Option<SelectionResult> pick = command.Action is CanvasAction.Picked || contextual
                ? hovered.Value.Filter(hit => contextual ? command.Places.Exists(place => Matches(place, hit)) : hit.Kind is not Pick.None)
                : None;
            return Conversions.Present((!contextual || pick.IsSome) && command.Available(canvas, pick), (command, pick));
        }).Head.Iter(chosen => {
            args.Handled = true;
            chosen.command.Execute(canvas, chosen.pick);
        });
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
           from added in IO.lift(() => items.Filter(static held => !held.IsEmpty).Iter(held => {
               ContextMenu menu = args.Menu;
               if (args.IsMenu) menu.AddSeparator();
               menu.Items.AddRange(held);
               void Closed(object? sender, EventArgs e) {
                   menu.Closed -= Closed;
                   Application.Instance.AsyncInvoke(() => held.Iter(item => {
                       menu.Items.Remove(item);
                       item.Dispose();
                   }));
               }
               menu.Closed += Closed;
           }))
           select unit;

    private static bool Matches(CommandPlace place, SelectionResult pick)
        => place is CommandPlace.Context context && context.Kind == pick.Kind && context.Shown(pick);

    private static Option<SelectionResult> Picked(Canvas canvas, PointF control)
        => Optional(canvas.Document).Map(_ => canvas.ResolvePick(canvas.Map(control, CoordinateSystem.Control, CoordinateSystem.Content),
            includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true));
}
