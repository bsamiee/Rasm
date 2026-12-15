using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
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
            Commands { Items: var items } => Placed(editor, items),
            Attached { Body: var body } => body(editor),
        }).Map(static _ => unit);

    public static IO<Unit> Opened(Func<Editor, IO<Unit>> attach)
        => IO.lift(static () => Optional(Editor.Instance)).Bind(present => present.Match(
            Some: attach,
            None: () =>
                from scope in IO.env
                from armed in IO.lift(static () => Atom(true))
                from revealed in ActiveCommands.Changed.Choose(static _ => Optional(Editor.Instance)).Within(editor =>
                    when(IO.lift(() => armed.Value), IO.lift(() => armed.Swap(static _ => false)).Bind(_ => attach(editor).Scoped(Some(scope)))).As())
                select unit));

    // --- [PLACES]

    private static IO<Unit> Placed(Editor editor, Seq<CanvasCommand> commands)
        => from canvas in IO.lift(() => editor.Canvas)
           from menu in Menued(editor, canvas, commands.Filter(static command => command.Places.Exists(static place => place is CommandPlace.Menu)))
           from context in HostEvent.Of<PopulateContextMenuEventArgs>(handler => canvas.PopulateContextMenu += handler, handler => canvas.PopulateContextMenu -= handler)
               .Within(args => IO.lift(() => Contextual(canvas, commands, args)))
           from shortcuts in IO.lift(() => Flattened(commands.Filter(static command => !command.Places.Exists(static place => place is CommandPlace.Menu)).Bind(command => command.Items(canvas, None)))
               .Filter(static item => item.Shortcut is not Keys.None))
           from keyed in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
               .Within(args => IO.lift(() => Struck(canvas, shortcuts, args)))
           select unit;

    private static IO<Unit> Menued(Editor editor, Canvas canvas, Seq<CanvasCommand> commands)
        => when(!commands.IsEmpty,
            from host in IO.lift(() => (EditorMainMenu)editor.Menu)
            from named in IO.lift(static () => Session.PlugIn.Map(static plugIn => new Nomen(plugIn.Name, plugIn.Description))
                | Session.Assembly.Bind(static assembly => Conversions.Required(assembly.GetName().Name)).Map(static name => new Nomen(name, name)))
            from items in IO.lift(() => new CanvasCommand(named, new CanvasAction.Group(commands)).Items(canvas, None))
            from placed in Products.Acquired(
                IO.lift(() => items.Iter(item => host.Items.Insert(host.Items.IndexOf(host.Help), item))),
                _ => IO.lift(() => items.Iter(item => host.Items.Remove(item))))
            from opened in items.MapM(static item => item switch {
                SubMenuItem menu => HostEvent.Of<EventArgs>(handler => menu.Opening += handler, handler => menu.Opening -= handler)
                    .Within(_ => IO.lift(() => Flattened(toSeq(menu.Items)).Iter(static held => Optional(held.Command as Command).Bind(static command => Optional(command.DelegatedCommand as RelayCommand<Canvas>)).Iter(static relay => relay.UpdateCanExecute())))),
                _ => unitIO,
            })
            from followed in Flattened(items).MapM(static item => item.Command switch {
                CheckCommand { Tag: Preference<bool> state } check => state.Changed(value => IO.lift(() => check.Checked = value)).Map(static _ => unit),
                RadioCommand { Tag: Preference<bool> state } radio => state.Changed(value => IO.lift(() => radio.Checked = value)).Map(static _ => unit),
                _ => unitIO,
            })
            select unit).As();

    private static Unit Contextual(Canvas canvas, Seq<CanvasCommand> commands, PopulateContextMenuEventArgs args)
        => (from document in Optional(canvas.Document)
            let pick = canvas.ResolvePick(canvas.Map(args.MouseEvent.Location, CoordinateSystem.Control, CoordinateSystem.Content), includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true)
            where !canvas.AllowedActions.AllowObjectMenu || document.Objects.Find(pick.ObjectUnderPick) is null
            let items = commands
                .Filter(command => command.Places.Exists(place => place is CommandPlace.Context { Kind: var kind } context && kind == pick.Kind && context.Shown(pick)))
                .Bind(command => command.Items(canvas, Some(pick)))
            where !items.IsEmpty
            select items).Iter(items => {
                args.Menu.AddSeparator();
                args.Menu.Items.AddRange(items);
            });

    private static Unit Struck(Canvas canvas, Seq<MenuItem> shortcuts, KeyEventArgs args)
        => shortcuts.Find(item => args is { Handled: false, KeyData: not Keys.None } && item.Shortcut == args.KeyData && (item.Command?.CanExecute(canvas) ?? item.Enabled)).Iter(item => {
            item.PerformClick();
            args.Handled = true;
        });

    private static Seq<MenuItem> Flattened(Seq<MenuItem> items)
        => items.Bind(static item => item switch {
            SubMenuItem menu => Flattened(toSeq(menu.Items)),
            _ => Seq(item),
        });
}
