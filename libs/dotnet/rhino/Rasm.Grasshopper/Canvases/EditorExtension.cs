using Eto.Forms;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public closed record EditorExtension {

    // --- [CASES]

    public sealed record Commands(params Seq<CanvasCommand> Items) : EditorExtension;

    public sealed record Attached(Func<Editor, IO<Unit>> Body) : EditorExtension;

    // --- [ATTACHMENT]

    public static IO<Unit> Attach(Editor editor, params Seq<EditorExtension> extensions)
        => extensions.MapM(extension => extension switch {
            Commands { Items: var items } =>
                from canvas in IO.lift(() => editor.Canvas)
                let placed = items.ToLookup(static command => command.Places.Exists(static place => place is CommandPlace.Menu))
                let contexts = items.Filter(static command => command.Places.Exists(static place => place is CommandPlace.Context)).Strict()
                let shortcuts = toSeq(placed[false]).Bind(Shortcuts).ToLookup(static command => command.Shortcut)
                from menu in when(placed.Contains(true), Menued(editor, canvas, toSeq(placed[true]))).As()
                from context in when(!contexts.IsEmpty,
                    HostEvent.Of<PopulateContextMenuEventArgs>(handler => canvas.PopulateContextMenu += handler, handler => canvas.PopulateContextMenu -= handler)
                        .Within(args => Contextual(canvas, contexts, args))).As()
                from keyed in when(shortcuts.Count > 0,
                    HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
                        .Within(args => IO.lift(() => toSeq(shortcuts[args.KeyData]).Find(command => !args.Handled && command.Available(canvas, None))
                            .Iter(command => {
                                args.Handled = true;
                                _ = command.Execute(canvas, None);
                            })))).As()
                select unit,
            Attached { Body: var body } => body(editor),
        }).Map(unit);

    public static IO<Unit> Opened(Func<Editor, IO<Unit>> attach)
        => from ready in Readiness.Reached(LoadState.Editor)
           from editor in IO.lift(static () => Conversions.Required(Editor.Instance, subject: nameof(Editor)))
           from attached in attach(editor)
           select unit;

    // --- [PLACES]

    private static Seq<CanvasCommand> Shortcuts(CanvasCommand command)
        => command.Action switch {
            CanvasAction.Group group => group.Commands.Bind(child => Shortcuts(child with { Enabled = canvas => command.Enabled(canvas) && child.Enabled(canvas) })),
            CanvasAction.Choice or CanvasAction.Picked => [],
            CanvasAction.Run or CanvasAction.Edit or CanvasAction.Toggle => command.Shortcut is Keys.None ? [] : [command],
        };

    private static IO<Unit> Menued(Editor editor, Canvas canvas, Seq<CanvasCommand> commands)
        => from host in IO.lift(() => Conversions.Cast<EditorMainMenu>(editor.Menu))
           from name in IO.lift(static () => Session.PlugIn.Map(static plugIn => new Nomen(plugIn.Name, plugIn.Description))
               | Session.Assembly.Bind(static assembly => Conversions.Required(assembly.GetName().Name)).Map(static name => new Nomen(name, name)))
           from menu in Products.Acquired(IO.lift(() => new SubMenuItem { Text = name.Name, ToolTip = name.Info }))
           from items in Products.Acquired(commands.MapM(command => command.Items(canvas, None, Some(menu))).Map(static rows => rows.Flatten().Strict()))
           from added in IO.lift(() => menu.Items.AddRange(items))
           from placed in Products.Acquired(
               IO.lift(() => host.Items.Insert(Conversions.Present(host.Items.IndexOf(host.Help)).IfNone(host.Items.Count), menu)),
               _ => IO.lift(() => host.Items.Remove(menu)).Map(unit))
           select unit;

    private static IO<Unit> Contextual(Canvas canvas, Seq<CanvasCommand> commands, PopulateContextMenuEventArgs args)
        => from found in IO.lift(() => from document in Optional(canvas.Document)
                                       let pick = canvas.ResolvePick(canvas.Map(args.MouseEvent.Location, CoordinateSystem.Control, CoordinateSystem.Content),
                                           includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true)
                                       where !canvas.AllowedActions.AllowObjectMenu || document.Objects.Find(pick.ObjectUnderPick) is null
                                       select pick)
           from items in found.Traverse(pick => commands
               .Filter(command => command.Places.Exists(place => place is CommandPlace.Context context && context.Kind == pick.Kind && context.Shown(pick)))
               .MapM(command => command.Items(canvas, Some(pick), None))
               .Map(static nested => nested.Flatten())).As()
           from added in IO.lift(() => items.Filter(static held => !held.IsEmpty).Iter(held => {
               args.Menu.AddSeparator();
               args.Menu.Items.AddRange(held);
           }))
           select unit;
}
