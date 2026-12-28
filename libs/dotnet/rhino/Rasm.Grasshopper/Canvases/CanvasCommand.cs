using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Forms;
using Grasshopper2.Extensions;
using Grasshopper2.Parsing;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Slider;
using Grasshopper2.Undo;
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CanvasCommand(Nomen Nomen, CanvasAction Action) {
    public Keys Shortcut { get; init; }
    public Option<IIcon> Icon { get; init; }
    public Seq<CommandPlace> Places { get; init; }
    public Seq<CanvasAllowance> Requires { get; init; }
    public Func<Canvas, bool> Enabled { get; init; } = static _ => true;
    public Func<SelectionResult, bool> EnabledAt { get; init; } = static _ => true;
    public Option<VerbNoun> Undo { get; init; }

    // --- [EXECUTION]

    public bool Available(Canvas canvas, Option<SelectionResult> pick = default)
        => Requires.ForAll(allowance => allowance.Allowed(canvas.AllowedActions)) && Enabled(canvas)
            && Action switch {
                CanvasAction.Picked => pick.IsSome,
                CanvasAction.Edit => canvas.Document is not null,
                CanvasAction.Run or CanvasAction.Number or CanvasAction.Toggle or CanvasAction.Group or CanvasAction.Choice => true,
            }
            && pick.ForAll(hit => ReferenceEquals(hit.Document, canvas.Document) && EnabledAt(hit) && hit.Kind switch {
                Pick.None => true,
                Pick.ForegroundObject or Pick.BackgroundObject => hit.Document.Objects.Find(hit.ObjectUnderPick) is not null,
                Pick.Inlet => hit.Document.Objects.FindParameter(hit.InletUnderPick)?.Attributes is IParameterAttributes { HasInlet: true },
                Pick.Outlet => hit.Document.Objects.FindParameter(hit.OutletUnderPick)?.Attributes is IParameterAttributes { HasOutlet: true },
                Pick.Wire => WireRoute.Sockets(hit.Document, hit.WireUnderPick).IsSome,
                _ => false,
            });

    internal CanvasCommand Under(CanvasCommand parent)
        => this with {
            Requires = parent.Requires + Requires,
            Enabled = canvas => parent.Enabled(canvas) && Enabled(canvas),
            EnabledAt = pick => parent.EnabledAt(pick) && EnabledAt(pick),
        };

    public IO<Unit> Apply(Canvas canvas, Option<SelectionResult> pick = default)
        => IO.lift(() => Fault.Unless(Available(canvas, pick), RhinoReason.Declined, Nomen.Name)).Bind(_ => Effect(canvas, pick)).OnMainThread;

    public Seq<CanvasCommand> Options => Action is CanvasAction.Choice choice
        ? choice.Items.Map((item, index) => this with {
            Nomen = item.Nomen,
            Action = new CanvasAction.Toggle(Preference.Of(choice.Checked.Read.Map(selected => selected(index)),
                active => when(active, item.Select).As(), HostEvent.Of(choice.Checked.Changed))),
            Shortcut = Keys.None,
        }).Strict()
        : [];

    internal Unit Execute(Canvas canvas, Option<SelectionResult> pick, Option<IO<Unit>> refresh = default)
        => Ran(canvas, pick, () => Effect(canvas, pick), refresh, Keys.None);

    private IO<Unit> Effect(Canvas canvas, Option<SelectionResult> pick)
        => Action switch {
            CanvasAction.Run run => run.Body(canvas),
            CanvasAction.Picked picked => IO.lift(pick.ToFin(Fault.Of(RhinoReason.Missing, Nomen.Name))).Bind(hit => picked.Body(canvas, hit)),
            CanvasAction.Edit edit =>
                from document in IO.lift(() => Conversions.Required(canvas.Document, subject: Nomen.Name))
                from edits in edit.Body(canvas)
                from edited in document.Edit(Undo.IfNone(() => (Nomen.Name, "Objects")), IO.lift(() =>
                    Fault.Unless(ReferenceEquals(document, canvas.Document) && Available(canvas, pick), RhinoReason.Declined, document.Identity).Map(_ => edits)))
                select unit,
            CanvasAction.Toggle toggle => toggle.State.Read.Bind(active => toggle.State.Write(!active)),
            CanvasAction.Number number =>
                from document in IO.lift(() => canvas.Document)
                from initial in number.State.Read
                from shown in IO.lift(() => SliderControl.ShowForm(Nomen.Name, initial, number.Grip, number.GripColour.IfNone(SystemColors.ControlBackground),
                    number.Format.ValueUnsafe(), changed: value => ignore(ReferenceEquals(document, canvas.Document)
                        ? Ran(canvas, pick, () => number.Set(value), None, Keys.None) : unit))).OnMainThread
                select unit,
            CanvasAction.Choice or CanvasAction.Group => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Action)),
        };

    private Unit Ran(Canvas canvas, Option<SelectionResult> pick, Func<IO<Unit>> effect, Option<IO<Unit>> refresh, Keys accelerator) {
        Document? document = canvas.Document;
        bool consumed = accelerator is not Keys.None && Optional(document).Bind(current =>
            Optional(current.Objects.Forwards.Select(static item => item.Attributes).OfType<IResponsive>().FirstOrDefault(static item => item.Responder.HasFocus)))
            .Exists(target => {
                KeyEventArgs args = new(accelerator, KeyEventType.KeyDown);
                Response response = target.Responder.KeyDown(args);
                _ = Conversions.Present(response is Response.Release, target).Iter(canvas.PopFocus);
                return args.Handled || response is Response.Handled or Response.Capture;
            });
        IO<Unit> command = IO.lift(() => !consumed && ReferenceEquals(document, canvas.Document) && Available(canvas, pick))
            .Bind(allowed => when(allowed, IO.lift(effect).Bind(static body => body)).As())
            .Ensuring(refresh.IfNone(unitIO).OnMainThread);
        return ignore(Session.StartAsync((command | @catch(
            static error => !error.Is(Errors.Cancelled),
            error => IO.lift(() => (error.IsExceptional
                    ? new Grasshopper2.UI.ErrorFeedback.Error("Unhandled Error", error.ToException()) { Origin = Nomen.Name }
                    : new Grasshopper2.UI.ErrorFeedback.Error("Command Failed") { Origin = Nomen.Name, Message = error.Message })
                .ShowModal()).OnMainThread >> IO.fail<Unit>(error))).OnMainThread, Nomen.Name));
    }

    // --- [SELECTION]

    public static Seq<CanvasCommand> Selection
        => toSeq(Enum.GetValues<SelectionMode>()).Map(static mode => {
            (string verb, string info) = mode switch {
                SelectionMode.Promote => ("Select", "Replaces the selection with"),
                SelectionMode.Include => ("Add", "Adds to the selection"),
                SelectionMode.Exclude => ("Remove", "Removes from the selection"),
                SelectionMode.Inverse => ("Toggle", "Toggles in the selection"),
            };
            return new CanvasCommand(new Nomen($"{verb} Related Objects", $"{info} objects related to the selection"), new CanvasAction.Group(
                (toSeq(Relationship.Items).Map(static relation => (Name: relation.Noun, Relation: relation, Depth: 1)) + Seq(
                    (Name: "All Upstream Objects", Relation: Relationship.Inputs, Depth: int.MaxValue),
                    (Name: "All Downstream Objects", Relation: Relationship.Outputs, Depth: int.MaxValue)))
                .Map(item => new CanvasCommand(new Nomen($"{verb} {item.Name}", $"{info} the {item.Name} of the selected objects"), new CanvasAction.Run(canvas =>
                    ObjectQuery.Selected().Related(item.Relation, item.Depth).Select(canvas.Document, mode).Map(unit)))).Strict())) {
                Places = [new CommandPlace.Menu()],
                Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect && canvas.Document is { Objects.SelectedCount: > 0 },
            };
        }).Strict() + Seq(
            new CanvasCommand(new Nomen("Select Connected Objects", "Selects both objects connected by this wire"), new CanvasAction.Picked(static (canvas, hit) =>
                new ObjectQuery(ObjectQuery.Picked(hit).Find(canvas.Document).Map(Connectivity.GetConnectiveId).Strict()).Select(canvas.Document, SelectionMode.Include).Map(unit))) {
                Places = [new CommandPlace.Context(Pick.Wire)],
                Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect,
            },
            new CanvasCommand(new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"), new CanvasAction.Run(Searching)) {
                Shortcut = Application.Instance.CommonModifier | Keys.F,
                Places = [new CommandPlace.Menu()],
                Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect && canvas.Document is not null,
            });

    private static IO<Unit> Searching(Canvas canvas)
        => IO.lift(() => {
            Document document = canvas.Document;
            ObjectQuery prior = ObjectQuery.Selected(secondary: true).Find(document).Map(static member => member.InstanceId).Strict();
            RectangleF frame = canvas.VisibleFrame;
            float screenScale = 1f / canvas.Projection.Zoom;
            SizeF size = new(StandardLayout.LargeObjectWidth * screenScale, StandardLayout.ParameterMinHeight * screenScale);
            canvas.ShowInlineEditor(
                new RectangleF(new PointF(frame.MiddleX - size.Width / 2f, frame.Top + size.Height), size),
                "",
                text => Session.Run(Found(text.Trim()))
                    .Match(count => (IResult)Result<int>.Succeed(count, text), error => Result<int>.Fail(error.Message, text)),
                () => ignore(Session.Run(when(ReferenceEquals(document, canvas.Document), prior.Select(document, SelectionMode.Promote).Map(unit)).As())));

            IO<int> Found(string pattern) {
                ObjectQuery sought = pattern.Length is 0 ? prior : ObjectQuery.Matching(pattern);
                return IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity)
                        .Bind(_ => Fault.Unless(pattern.Length is 0 || !sought.Find(document).IsEmpty, RhinoReason.Missing, pattern)))
                    .Bind(_ => sought.Select(document, SelectionMode.Promote));
            }
        });

    // --- [MENUS]

    internal IO<Seq<MenuItem>> Items(Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh = default)
        => Action switch {
            CanvasAction.Group submenu =>
                from parent in IO.lift(() => new SubMenuItem { Text = Nomen.Name, ToolTip = Nomen.Info, Image = Image })
                from nested in submenu.Commands.MapM(command => command.Under(this).Items(canvas, pick, menu.Map(_ => parent), refresh))
                from added in IO.lift(() => parent.Items.AddRange(nested.Flatten()))
                from watched in EnabledOn(value => parent.Enabled = value, canvas, pick, menu, refresh)
                select Seq<MenuItem>(parent),
            CanvasAction.Choice choice =>
                from radios in Radios(choice, canvas, pick, (name, active, choose) => {
                    RadioCommand radio = new() { MenuText = name.Name, ToolTip = name.Info, Checked = active };
                    radio.Executed += (_, _) => choose(true);
                    return radio;
                }, static (radio, active) => radio.Checked = active, menu.IsSome)
                from grouped in IO.lift(() => radios.Skip(1).Iter(radio => radio.Controller = radios[0]))
                from items in radios.MapM(radio => Item(radio, canvas, pick, menu, refresh, Keys.None))
                select items,
            CanvasAction.Toggle toggle =>
                from command in Toggle(toggle, canvas, pick, (active, choose) => {
                    CheckCommand check = new() { MenuText = Nomen.Name, ToolTip = Nomen.Info, Checked = active };
                    check.Executed += (_, _) => choose(check.Checked);
                    return check;
                }, static (check, active) => check.Checked = active, menu.IsSome, Accelerator(menu))
                from item in Item(command, canvas, pick, menu, refresh, Accelerator(menu))
                select Seq(item),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Edit or CanvasAction.Number =>
                IO.lift(() => Cmd.Create(Nomen.Name, Nomen.Info, (_, _) => Ran(canvas, pick, () => Effect(canvas, pick), None, Accelerator(menu)), canvas))
                    .Bind(command => Item(command, canvas, pick, menu, refresh, Accelerator(menu)))
                    .Map(static item => Seq(item)),
        };

    internal IO<T> Toggle<T>(CanvasAction.Toggle toggle, Canvas canvas, Option<SelectionResult> pick,
        Func<bool, Action<bool>, T> create, Action<T, bool> show, bool follow = false, Keys accelerator = default) where T : notnull
        => Bound(toggle.Reading, canvas, pick, (active, set) => create(active, value => set(toggle.State.Write(value))), show, follow, accelerator);

    internal IO<Seq<T>> Radios<T>(CanvasAction.Choice choice, Canvas canvas, Option<SelectionResult> pick,
        Func<Nomen, bool, Action<bool>, T> create, Action<T, bool> show, bool follow = false)
        => Bound(choice.Checked, canvas, pick, (selected, set) => choice.Items.Map((item, index) =>
                create(item.Nomen, selected(index), active => ignore(Conversions.Present(active || choice.Items.Count is 1, item.Select)
                    .Iter(change => set(active ? change : unitIO))))).Strict(),
            (radios, selected) => toSeq(radios.AsEnumerable().Index()).Iter(row => show(row.Item, selected(row.Index))), follow, Keys.None);

    internal IO<T> Bound<T, TValue>(StateReading<TValue> state, Canvas canvas, Option<SelectionResult> pick,
        Func<TValue, Action<IO<Unit>>, T> create, Action<T, TValue> show, bool follow = false, Keys accelerator = default) where T : notnull where TValue : notnull
        => from initial in state.Read
           from control in IO.lift(static () => Ref(Option<T>.None))
           let refresh = state.Read.Bind(current => control.Exchange(static _ => None).Bind(held =>
               IO.lift(() => held.Iter(item => show(item, current))).Ensuring(control.Exchange(_ => held).Map(unit))))
           from item in IO.lift(() => create(initial, change => control.Value.Iter(_ => Ran(canvas, pick, () => change, Some(refresh), accelerator))))
           from held in control.Exchange(_ => Some(item))
           from followed in when(follow, HostEvent.Of(state.Changed).Within(_ => refresh)).As()
           select item;

    private IO<MenuItem> Item(Command command, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh, Keys accelerator)
        => from shown in IO.lift(() => (command.Image, command.Shortcut) = (Image, accelerator))
           from item in IO.lift(command.CreateMenuItem)
           from watched in EnabledOn(value => command.Enabled = value, canvas, pick, menu, refresh)
           select item;

    private Keys Accelerator(Option<SubMenuItem> menu) => menu.IsSome ? Shortcut : Keys.None;

    private IO<Unit> EnabledOn(Action<bool> set, Canvas canvas, Option<SelectionResult> pick, Option<SubMenuItem> menu, Option<HostEvent<Unit>> refresh) {
        IO<Unit> update = IO.lift(() => set(Available(canvas, pick)));
        return update >> menu.Map(parent => HostEvent.Of<EventArgs>(handler => parent.Opening += handler, handler => parent.Opening -= handler)
            .Within(_ => update)).IfNone(unitIO) >> refresh.Map(notice => notice.Within(_ => update)).IfNone(unitIO);
    }

    private Image? Image => Icon.Map<Image>(Rendered).ValueUnsafe();

    private static Icon Rendered(IIcon icon) {
        float side = float.Ceiling(SystemFonts.Default().LineHeight);
        return new Icon(toSeq(Screen.Screens).Map(static screen => screen.LogicalPixelSize).Add(1f).Distinct().Map(scale => {
            int pixels = int.CreateSaturating(float.Ceiling(side * scale));
            return new IconFrame(scale, icon.DrawToBitmap(new Size(pixels, pixels), 0, Colors.Transparent));
        }));
    }
}

public closed record CommandPlace {
    public sealed record Menu : CommandPlace;

    public sealed record Context(Pick Kind) : CommandPlace {
        public Func<SelectionResult, bool> Shown { get; init; } = static _ => true;
    }
}

public closed record CanvasAction {
    public sealed record Run(Func<Canvas, IO<Unit>> Body) : CanvasAction;

    public sealed record Picked(Func<Canvas, SelectionResult, IO<Unit>> Body) : CanvasAction;

    public sealed record Edit(Func<Canvas, IO<Seq<DocumentEdit>>> Body) : CanvasAction;

    public sealed record Toggle(Preference<bool> State) : CanvasAction {
        internal StateReading<bool> Reading => new(State.Read, State.State.Changed);
    }

    public sealed record Number(Preference<UiNumber> State) : CanvasAction {
        public GripShape Grip { get; init; } = GripShape.Label;
        public Option<Color> GripColour { get; init; }
        public Option<string> Format { get; init; }
        public Option<string> IconState { get; init; }
        internal StateReading<UiNumber> Reading => new(State.Read, State.State.Changed);
        internal IO<Unit> Set(decimal value) => State.Read.Bind(current => State.Write(current.WithValue(value)));
    }

    public sealed record Choice(Seq<(Nomen Nomen, IO<Unit> Select)> Items, StateReading<Func<int, bool>> Checked) : CanvasAction;

    public sealed record Group(params Seq<CanvasCommand> Commands) : CanvasAction;

    public static CanvasAction Choose<T>(Preference<T> state, Seq<(Nomen Nomen, T Value)> choices) where T : notnull
        => new Choice(choices.Map(choice => (choice.Nomen, state.Write(choice.Value))).Strict(),
            new(state.Read.Map(held => fun((int index) => Conversions.Same(held, choices[index].Value))), state.State.Changed));

    public static CanvasAction Choose(Seq<(Nomen Nomen, Preference<bool> State)> choices)
        => new Group(choices.Map(static choice => new CanvasCommand(choice.Nomen, new Toggle(choice.State))).Strict());
}
