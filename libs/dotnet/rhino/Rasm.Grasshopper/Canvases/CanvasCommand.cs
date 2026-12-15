using System.Collections.Generic;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasCommand(Nomen Nomen, CanvasAction Action) {
    public Keys Shortcut { get; init; }
    public Option<IIcon> Icon { get; init; }
    public Seq<CommandPlace> Places { get; init; }
    public Func<Canvas, bool> Enabled { get; init; } = static _ => true;

    // --- [LOWERING]

    internal Seq<MenuItem> Items(Canvas canvas, Option<SelectionResult> pick)
        => Action switch {
            CanvasAction.Group { Commands: var commands } => [Grouped(commands.Bind(command => command.Items(canvas, pick)))],
            CanvasAction.Toggle { State: var state } => [new CheckCommand((_, _) => Ran(state.Read.Bind(active => state.Write(!active)))) {
                MenuText = Nomen.Name,
                ToolTip = Nomen.Info,
                Shortcut = Shortcut,
                Image = Image,
                Checked = Read(state),
                Tag = state,
                Enabled = Enabled(canvas),
            }.CreateMenuItem()],
            CanvasAction.Choice { Items: var items } => Radios(canvas, items).Map(static radio => radio.CreateMenuItem()),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Edit => [new Command {
                MenuText = Nomen.Name,
                ToolTip = Nomen.Info,
                Shortcut = Shortcut,
                Image = Image,
                CommandParameter = canvas,
                DelegatedCommand = new RelayCommand<Canvas>(held => Ran(Effect(held, pick)), held => Optional(held).Exists(ready => Enabled(ready) && (Action is not CanvasAction.Picked || pick.IsSome))),
            }.CreateMenuItem()],
        };

    private IO<Unit> Effect(Canvas canvas, Option<SelectionResult> pick)
        => Action switch {
            CanvasAction.Run { Body: var body } => body(canvas),
            CanvasAction.Picked { Body: var body } => pick.Map(held => body(canvas, held)).IfNone(unitIO),
            CanvasAction.Edit { Body: var body } =>
                from document in IO.lift(() => Conversions.Required(canvas.Document, subject: Nomen.Name))
                from edits in body(canvas)
                from applied in DocumentEdit.Apply(document, (Nomen.Name, "Objects"), edits)
                select unit,
            CanvasAction.Toggle or CanvasAction.Choice or CanvasAction.Group => unitIO,
        };

    private Seq<RadioCommand> Radios(Canvas canvas, Seq<(Nomen Nomen, Preference<bool> State)> items)
        => items.Head.Map(head => Radio(canvas, head, None))
            .Map(first => first.Cons(items.Tail.Map(item => Radio(canvas, item, Some(first)))))
            .IfNone(Seq<RadioCommand>());

    private RadioCommand Radio(Canvas canvas, (Nomen Nomen, Preference<bool> State) item, Option<RadioCommand> controller)
        => new((_, _) => Ran(item.State.Write(true))) {
            MenuText = item.Nomen.Name,
            ToolTip = item.Nomen.Info,
            Checked = Read(item.State),
            Tag = item.State,
            Controller = controller.IfNoneUnsafe(() => null),
            Enabled = Enabled(canvas),
        };

    private SubMenuItem Grouped(Seq<MenuItem> items) {
        SubMenuItem menu = new() { Text = Nomen.Name, ToolTip = Nomen.Info, Image = Image };
        menu.Items.AddRange(items);
        return menu;
    }

    private Image? Image => Icon.Map(Drawn).IfNoneUnsafe(() => null);

    private static Image Drawn(IIcon icon) {
        int side = (int)MathF.Ceiling(SystemFonts.Default().LineHeight);
        return icon.DrawToBitmap(new Size(side, side), 0, Colors.Transparent);
    }

    private static bool Read(Preference<bool> state) => Session.Run(state.Read).IfFail(false);

    private Unit Ran(IO<Unit> effect)
        => ignore(Session.Run(
            effect | @catch(
                static error => !error.Is(Errors.Cancelled),
                error => IO.lift(() => (error.IsExceptional
                        ? new Grasshopper2.UI.ErrorFeedback.Error("Unhandled Error", error.ToException()) { Origin = Nomen.Name }
                        : new Grasshopper2.UI.ErrorFeedback.Error("Command Failed") { Origin = Nomen.Name, Message = error.Message })
                    .ShowModal()) >> IO.fail<Unit>(error)),
            Nomen.Name));
}

public closed record CommandPlace {
    public sealed record Menu : CommandPlace;

    public sealed record Context(Pick Kind) : CommandPlace {
        public Func<SelectionResult, bool> Shown { get; init; } = static _ => true;
    }
}

public closed record CanvasAction {

    // --- [CASES]

    public sealed record Run(Func<Canvas, IO<Unit>> Body) : CanvasAction;

    public sealed record Picked(Func<Canvas, SelectionResult, IO<Unit>> Body) : CanvasAction;

    public sealed record Edit(Func<Canvas, IO<Seq<DocumentEdit>>> Body) : CanvasAction;

    public sealed record Toggle(Preference<bool> State) : CanvasAction;

    public sealed record Choice(Seq<(Nomen Nomen, Preference<bool> State)> Items) : CanvasAction;

    public sealed record Group(params Seq<CanvasCommand> Commands) : CanvasAction;

    // --- [CHOICES]

    public static CanvasAction Choose<T>(Preference<T> state, Seq<(Nomen Nomen, T Value)> choices) where T : notnull
        => new Choice(choices.Map(choice => (choice.Nomen, Preference.Of(
            state.Read.Map(held => EqualityComparer<T>.Default.Equals(held, choice.Value)),
            chosen => when(chosen, state.Write(choice.Value)).As(),
            Some(HostEvent.Of(state.State.Changed))))).Strict());
}
