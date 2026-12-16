using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Forms;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasCommand(Nomen Nomen, CanvasAction Action) {
    public Keys Shortcut { get; init; }
    public Option<IIcon> Icon { get; init; }
    public Seq<CommandPlace> Places { get; init; }
    public Func<Canvas, bool> Enabled { get; init; } = static _ => true;

    // --- [EXECUTION]

    internal bool Available(Canvas canvas, Option<SelectionResult> pick) => Enabled(canvas) && (Action is not CanvasAction.Picked || pick.IsSome);

    internal Unit Execute(Canvas canvas, Option<SelectionResult> pick)
        => Ran(canvas, pick, () => Action switch {
            CanvasAction.Run run => run.Body(canvas),
            CanvasAction.Picked picked => IO.lift(pick.ToFin(Fault.Of(RhinoReason.Missing, Nomen.Name))).Bind(hit => picked.Body(canvas, hit)),
            CanvasAction.Edit edit =>
                from document in IO.lift(() => Conversions.Required(canvas.Document, subject: Nomen.Name))
                from edits in edit.Body(canvas)
                from current in IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity))
                from applied in DocumentEdit.Apply(document, (Nomen.Name, "Objects"), edits)
                select unit,
            CanvasAction.Toggle toggle => toggle.State.Read.Bind(active => toggle.State.Write(!active)),
            CanvasAction.Choice or CanvasAction.Group => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Action)),
        });

    // --- [MENUS]

    internal IO<Seq<MenuItem>> Items(Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu)
        => Action switch {
            CanvasAction.Group submenu =>
                from parent in IO.lift(() => new SubMenuItem { Text = Nomen.Name, ToolTip = Nomen.Info, Image = Image })
                from nested in submenu.Commands.MapM(command => (command with { Enabled = held => Enabled(held) && command.Enabled(held) })
                    .Items(canvas, pick, menu.Map(_ => parent)))
                from added in IO.lift(() => parent.Items.AddRange(nested.Flatten()))
                from watched in EnabledOn(value => parent.Enabled = value, canvas, pick, menu)
                select Seq<MenuItem>(parent),
            CanvasAction.Choice choice =>
                from selected in choice.Checked.Read
                let radios = choice.Items.Map((item, index) => Cmd.CreateRadio(item.Nomen.Name, item.Nomen.Info, selected(index),
                    (_, _) => Ran(canvas, pick, () => item.Select))).Strict()
                from items in radios.MapM(radio => {
                    radio.Controller = radios.Head.Filter(first => !ReferenceEquals(first, radio)).ValueUnsafe();
                    return Item(radio, canvas, pick, menu);
                })
                from followed in when(menu.IsSome, HostEvent.Of(choice.Checked.Changed).Within(_ => choice.Checked.Read
                    .Map(current => radios.Map(static (radio, index) => (radio, index)).Iter(row => row.radio.Checked = current(row.index))))).As()
                select items,
            CanvasAction.Toggle toggle => toggle.State.Read
                .Bind(active => Item(Cmd.CreateCheck(Nomen.Name, Nomen.Info, active, (_, _) => Execute(canvas, pick)), canvas, pick, menu))
                .Map(static item => Seq(item)),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Edit =>
                IO.lift(() => Cmd.Create(Nomen.Name, Nomen.Info, (_, _) => Execute(canvas, pick), canvas))
                    .Bind(command => Item(command, canvas, pick, menu)).Map(static item => Seq(item)),
        };

    private IO<MenuItem> Item(Command command, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu)
        => from item in IO.lift(() => {
               command.Image = Image;
               command.Shortcut = command is RadioCommand ? Keys.None : Shortcut;
               return command.CreateMenuItem();
           })
           from watched in EnabledOn(value => command.Enabled = value, canvas, pick, menu)
           from followed in command switch {
               CheckCommand check when menu.IsSome && Action is CanvasAction.Toggle toggle =>
                   toggle.State.Changed(value => IO.lift(() => check.Checked = value).Map(unit)),
               _ => unitIO,
           }
           select item;

    private IO<Unit> EnabledOn(Action<bool> set, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu) {
        IO<Unit> refresh = IO.lift(() => set(Available(canvas, pick)));
        return refresh >> menu.Map(parent => HostEvent.Of<EventArgs>(handler => parent.Opening += handler, handler => parent.Opening -= handler)
            .Within(_ => refresh)).IfNone(unitIO);
    }

    private Image? Image
        => Icon.Map(static icon => {
            int side = int.CreateChecked(float.Ceiling(SystemFonts.Default().LineHeight));
            return (Image)icon.DrawToBitmap(new Size(side, side), 0, Colors.Transparent);
        }).ValueUnsafe();

    private Unit Ran(Canvas canvas, Option<SelectionResult> pick, Func<IO<Unit>> effect)
        => ignore(Session.Run(
            IO.lift(() => Fault.Unless(Available(canvas, pick), RhinoReason.Unavailable, Nomen.Name)).Bind(_ => effect()) | @catch(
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

    public sealed record Choice(Seq<(Nomen Nomen, IO<Unit> Select)> Items, StateReading<Func<int, bool>> Checked) : CanvasAction;

    public sealed record Group(params Seq<CanvasCommand> Commands) : CanvasAction;

    // --- [CHOICES]

    public static CanvasAction Choose<T>(Preference<T> state, Seq<(Nomen Nomen, T Value)> choices) where T : notnull
        => new Choice(choices.Map(choice => (choice.Nomen, state.Write(choice.Value))).Strict(),
            new(state.Read.Map(held => fun((int index) => Conversions.Same(held, choices[index].Value))), state.State.Changed));

    public static CanvasAction Choose(Seq<(Nomen Nomen, Preference<bool> State)> choices)
        => new Choice(choices.Map(static choice => (choice.Nomen, choice.State.Write(value: true))).Strict(),
            new(choices.MapM(static choice => choice.State.Read).Map(static states => fun((int index) => states[index])),
                Monoid.combine(choices.Map(static choice => HostEvent.Of(choice.State.State.Changed))).Feed));
}
