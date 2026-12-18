using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Forms;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Grasshopper2.Undo;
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
    public Func<SelectionResult, bool> EnabledAt { get; init; } = static _ => true;
    public Option<VerbNoun> Undo { get; init; }

    // --- [EXECUTION]

    internal bool Available(Canvas canvas, Option<SelectionResult> pick)
        => Enabled(canvas) && (Action is not CanvasAction.Picked || pick.IsSome)
            && (Action is not CanvasAction.Edit || canvas.Document is not null)
            && pick.ForAll(hit => ReferenceEquals(hit.Document, canvas.Document) && Present(hit) && EnabledAt(hit));

    private static bool Present(SelectionResult hit)
        => hit.Kind switch {
            Pick.None => true,
            Pick.ForegroundObject or Pick.BackgroundObject => hit.Document.Objects.Find(hit.ObjectUnderPick) is not null,
            Pick.Inlet => hit.Document.Objects.FindParameter(hit.InletUnderPick)?.Attributes is IParameterAttributes { HasInlet: true },
            Pick.Outlet => hit.Document.Objects.FindParameter(hit.OutletUnderPick)?.Attributes is IParameterAttributes { HasOutlet: true },
            Pick.Wire => hit.Document.Objects.FindParameter(hit.WireUnderPick.Source) is { } source
                && hit.Document.Objects.FindParameter(hit.WireUnderPick.Target) is { } target
                && WireData.TryCreate(source, target, out _),
            _ => false,
        };

    internal Unit Execute(Canvas canvas, Option<SelectionResult> pick, IO<Unit>? refresh = null)
        => Ran(canvas, pick, () => Effect(canvas, pick), refresh);

    private IO<Unit> Effect(Canvas canvas, Option<SelectionResult> pick)
        => Action switch {
            CanvasAction.Run run => run.Body(canvas),
            CanvasAction.Picked picked => IO.lift(pick.ToFin(Fault.Of(RhinoReason.Missing, Nomen.Name))).Bind(hit => picked.Body(canvas, hit)),
            CanvasAction.Edit edit =>
                from document in IO.lift(() => Conversions.Required(canvas.Document, subject: Nomen.Name))
                from edits in edit.Body(canvas)
                from current in IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity)).OnMainThread
                from applied in DocumentEdit.Apply(document, Undo.IfNone(() => (Nomen.Name, "Objects")), edits)
                select unit,
            CanvasAction.Toggle toggle => toggle.State.Read.Bind(active => toggle.State.Write(!active)),
            CanvasAction.Choice or CanvasAction.Group => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Action)),
        };

    // --- [MENUS]

    internal IO<Seq<MenuItem>> Items(Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh = default)
        => Action switch {
            CanvasAction.Group submenu =>
                from parent in IO.lift(() => new SubMenuItem { Text = Nomen.Name, ToolTip = Nomen.Info, Image = Image })
                from nested in submenu.Commands.MapM(command => (command with {
                    Enabled = held => Enabled(held) && command.Enabled(held),
                    EnabledAt = hit => EnabledAt(hit) && command.EnabledAt(hit),
                })
                    .Items(canvas, pick, menu.Map(_ => parent), refresh))
                from added in IO.lift(() => parent.Items.AddRange(nested.Flatten()))
                from watched in EnabledOn(value => parent.Enabled = value, canvas, pick, menu, refresh)
                select Seq<MenuItem>(parent),
            CanvasAction.Choice choice => Radios(choice, canvas, pick, menu, refresh),
            CanvasAction.Toggle toggle =>
                from active in toggle.State.Read
                from command in IO.lift(() => new CheckCommand { MenuText = Nomen.Name, ToolTip = Nomen.Info, Checked = active })
                let update = toggle.State.Read.Map(current => command.Checked = current).Map(unit)
                from hooked in IO.lift(() => { command.Executed += (_, _) => Ran(canvas, pick, () => Effect(canvas, pick), menu.IsSome ? update : unitIO); })
                from item in Item(command, canvas, pick, menu, refresh)
                from followed in when(menu.IsSome, HostEvent.Of(toggle.State.State.Changed).Within(_ => update)).As()
                select Seq(item),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Edit =>
                IO.lift(() => Cmd.Create(Nomen.Name, Nomen.Info, (_, _) => Execute(canvas, pick), canvas))
                    .Bind(command => Item(command, canvas, pick, menu, refresh)).Map(static item => Seq(item)),
        };

    private IO<Seq<MenuItem>> Radios(CanvasAction.Choice choice, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh)
        => from selected in choice.Checked.Read
           from radios in IO.lift(() => choice.Items.Map((item, index) => new RadioCommand {
               MenuText = item.Nomen.Name, ToolTip = item.Nomen.Info, Checked = selected(index),
           }).Strict())
           let update = choice.Checked.Read.Map(current => radios.Map(static (radio, index) => (radio, index)).Iter(row => row.radio.Checked = current(row.index)))
           from items in radios.Map((radio, index) => (radio, index)).MapM(row =>
               from hooked in IO.lift(() => {
                   row.radio.Controller = row.index == 0 ? null : radios[0];
                   row.radio.Executed += (_, _) => Ran(canvas, pick, () => choice.Items[row.index].Select, menu.IsSome ? update : unitIO);
               })
               from item in Item(row.radio, canvas, pick, menu, refresh)
               select item)
           from followed in when(menu.IsSome, HostEvent.Of(choice.Checked.Changed).Within(_ => update)).As()
           select items;

    private IO<MenuItem> Item(Command command, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh)
        => from item in IO.lift(() => {
            command.Image = Image;
            command.Shortcut = menu.IsSome && command is not RadioCommand ? Shortcut : Keys.None;
            return command.CreateMenuItem();
        })
           from watched in EnabledOn(value => command.Enabled = value, canvas, pick, menu, refresh)
           select item;

    private IO<Unit> EnabledOn(Action<bool> set, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh) {
        IO<Unit> update = IO.lift(() => set(Available(canvas, pick)));
        return update >> menu.Map(parent => HostEvent.Of<EventArgs>(handler => parent.Opening += handler, handler => parent.Opening -= handler)
            .Within(_ => update)).IfNone(unitIO) >> refresh.Map(notice => notice.Within(_ => update)).IfNone(unitIO);
    }

    private Image? Image
        => Icon.Map(static icon => {
            int side = int.CreateChecked(float.Ceiling(SystemFonts.Default().LineHeight));
            return (Image)icon.DrawToBitmap(new Size(side, side), 0, Colors.Transparent);
        }).ValueUnsafe();

    private Unit Ran(Canvas canvas, Option<SelectionResult> pick, Func<IO<Unit>> effect, IO<Unit>? refresh = null) {
        Document? document = canvas.Document;
        IO<Unit> command = IO.lift(() => ReferenceEquals(document, canvas.Document) && Available(canvas, pick))
            .Bind(allowed => allowed ? effect() : unitIO).Ensuring((refresh ?? unitIO).OnMainThread);
        return ignore(Session.StartAsync((command | @catch(
            static error => !error.Is(Errors.Cancelled),
            error => IO.lift(() => (error.IsExceptional
                    ? new Grasshopper2.UI.ErrorFeedback.Error("Unhandled Error", error.ToException()) { Origin = Nomen.Name }
                    : new Grasshopper2.UI.ErrorFeedback.Error("Command Failed") { Origin = Nomen.Name, Message = error.Message })
                .ShowModal()).OnMainThread >> IO.fail<Unit>(error))).OnMainThread, Nomen.Name));
    }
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
        => new Group(choices.Map(static choice => new CanvasCommand(choice.Nomen, new Toggle(choice.State))).Strict());
}
