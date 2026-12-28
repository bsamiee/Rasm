using System.ComponentModel;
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
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CanvasCommand {
    public Nomen Nomen { get; init; }
    internal CanvasAction Action { get; init; }
    public Keys Shortcut { get; init; }
    public Option<IIcon> Icon { get; init; }
    public bool Menu { get; init; }
    public Option<Func<SelectionResult, bool>> Context { get; init; }
    public Func<CanvasActions, bool> Requires { get; init; } = static _ => true;
    public Func<Canvas, bool> Enabled { get; init; } = static _ => true;
    public Func<SelectionResult, bool> EnabledAt { get; init; } = static _ => true;

    private CanvasCommand(Nomen nomen, CanvasAction action) => (Nomen, Action) = (nomen, action);

    // --- [KINDS]

    public static CanvasCommand Run(Nomen nomen, Func<Canvas, IO<Unit>> body) => new(nomen, new CanvasAction.Run(body));

    public static CanvasCommand Run(Nomen nomen, Func<Canvas, SelectionResult, IO<Unit>> body) => new(nomen, new CanvasAction.Picked(body));

    [Description("Runs the edits as one undo step named after the command")]
    public static CanvasCommand Edit(Nomen nomen, params Seq<DocumentEdit> edits)
        => Run(nomen, canvas => canvas.Document.Edit(nomen.Name, edits).Map(unit)) with { Enabled = static canvas => canvas.Document is not null };

    public static CanvasCommand Toggle(Nomen nomen, Preference<bool> state) => new(nomen, new CanvasAction.Toggle(state));

    public static CanvasCommand Number(Nomen nomen, Preference<UiNumber> state, GripShape grip = GripShape.Label,
        Option<Color> gripColour = default, Option<string> format = default, Option<string> iconState = default)
        => new(nomen, new CanvasAction.Number(state, grip, gripColour, format, iconState));

    public static CanvasCommand Choose<T>(Nomen nomen, Preference<T> state, params Seq<(Nomen Nomen, T Value)> choices) where T : notnull
        => Choose(nomen, choices.Map(choice => (choice.Nomen, state.Write(choice.Value))).Strict(),
            new(state.Read.Map(held => fun((int index) => Conversions.Same(held, choices[index].Value))), state.State.Changed));

    public static CanvasCommand Choose(Nomen nomen, Seq<(Nomen Nomen, IO<Unit> Select)> choices, StateReading<Func<int, bool>> chosen)
        => new(nomen, new CanvasAction.Choice(choices, chosen));

    public static CanvasCommand Group(Nomen nomen, params Seq<CanvasCommand> commands) => new(nomen, new CanvasAction.Group(commands));

    // --- [EXECUTION]

    public bool Available(Canvas canvas, Option<SelectionResult> pick = default)
        => Requires(canvas.AllowedActions) && Enabled(canvas)
            && Action switch {
                CanvasAction.Picked => pick.IsSome,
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

    // --- [GROUPS]

    [Description("What a command inside a group takes from the group: its conditions, and its place unless it states one")]
    internal CanvasCommand Under(CanvasCommand parent)
        => this with {
            Menu = Menu || (Context.IsNone && parent.Menu),
            Context = Menu ? Context : Context || parent.Context,
            Requires = actions => parent.Requires(actions) && Requires(actions),
            Enabled = canvas => parent.Enabled(canvas) && Enabled(canvas),
            EnabledAt = pick => parent.EnabledAt(pick) && EnabledAt(pick),
        };

    internal Seq<CanvasCommand> Children => Action is CanvasAction.Group group ? group.Commands.Map(child => child.Under(this)).Strict() : [];

    internal Seq<CanvasCommand> Leaves => Action is CanvasAction.Group ? Children.Bind(static child => child.Leaves).Strict() : [this];

    internal Option<CanvasCommand> Placed(Func<CanvasCommand, bool> included)
        => (Action, Children.Choose(child => child.Placed(included)).Strict()) switch {
            (CanvasAction.Group, []) => None,
            (CanvasAction.Group, var children) => Some(this with { Action = new CanvasAction.Group(children) }),
            (CanvasAction.Run or CanvasAction.Picked or CanvasAction.Toggle or CanvasAction.Number or CanvasAction.Choice, _) => Conversions.Present(included(this), this),
        };

    // --- [EFFECT]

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

    // --- [READY]

    public static Seq<CanvasCommand> Arrangement
        => ObjectPlacement.Usual.Map(static place => Edit(place.Nomen, DocumentEdit.Arrange(ObjectQuery.Selected(), place)) with {
            Menu = true,
            Requires = static actions => actions.AllowDrag,
            Enabled = static canvas => canvas.Document is { Objects.SelectedCount: > 0 },
        }).Strict();

    public static Seq<CanvasCommand> Selection
        => toSeq(Enum.GetValues<SelectionMode>()).Map(static mode => {
            (string verb, string info) = mode switch {
                SelectionMode.Promote => ("Select", "Replaces the selection with"),
                SelectionMode.Include => ("Add", "Adds to the selection"),
                SelectionMode.Exclude => ("Remove", "Removes from the selection"),
                SelectionMode.Inverse => ("Toggle", "Toggles in the selection"),
            };
            return Group(new Nomen($"{verb} Related Objects", $"{info} objects related to the selection"),
                (toSeq(Relationship.Items).Map(static relation => (Name: relation.Noun, Relation: relation, Depth: 1)) + Seq(
                    (Name: "All Upstream Objects", Relation: Relationship.Inputs, Depth: int.MaxValue),
                    (Name: "All Downstream Objects", Relation: Relationship.Outputs, Depth: int.MaxValue)))
                .Map(item => Run(new Nomen($"{verb} {item.Name}", $"{info} the {item.Name} of the selected objects"), canvas =>
                    ObjectQuery.Selected().Related(item.Relation, item.Depth).Select(canvas.Document, mode).Map(unit))).Strict()) with {
                Menu = true,
                Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect && canvas.Document is { Objects.SelectedCount: > 0 },
            };
        }).Strict() + Seq(
            Run(new Nomen("Select Connected Objects", "Selects both objects connected by this wire"), static (canvas, hit) =>
                new ObjectQuery(ObjectQuery.Picked(hit).Find(canvas.Document).Map(Connectivity.GetConnectiveId).Strict()).Select(canvas.Document, SelectionMode.Include).Map(unit)) with {
                Context = Some<Func<SelectionResult, bool>>(static hit => hit.Kind is Pick.Wire),
                Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect,
            },
            Run(new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"), Searching) with {
                Shortcut = Application.Instance.CommonModifier | Keys.F,
                Menu = true,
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
            CanvasAction.Group =>
                from parent in IO.lift(() => new SubMenuItem { Text = Nomen.Name, ToolTip = Nomen.Info, Image = Image })
                from nested in Children.MapM(command => command.Items(canvas, pick, menu.Map(_ => parent), refresh))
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
                from command in Toggled(toggle, canvas, pick, (active, choose) => {
                    CheckCommand check = new() { MenuText = Nomen.Name, ToolTip = Nomen.Info, Checked = active };
                    check.Executed += (_, _) => choose(check.Checked);
                    return check;
                }, static (check, active) => check.Checked = active, menu.IsSome, Accelerator(menu))
                from item in Item(command, canvas, pick, menu, refresh, Accelerator(menu))
                select Seq(item),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Number =>
                IO.lift(() => Cmd.Create(Nomen.Name, Nomen.Info, (_, _) => Ran(canvas, pick, () => Effect(canvas, pick), None, Accelerator(menu)), canvas))
                    .Bind(command => Item(command, canvas, pick, menu, refresh, Accelerator(menu)))
                    .Map(static item => Seq(item)),
        };

    internal IO<T> Toggled<T>(CanvasAction.Toggle toggle, Canvas canvas, Option<SelectionResult> pick,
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

internal closed record CanvasAction {
    internal sealed record Run(Func<Canvas, IO<Unit>> Body) : CanvasAction;

    internal sealed record Picked(Func<Canvas, SelectionResult, IO<Unit>> Body) : CanvasAction;

    internal sealed record Toggle(Preference<bool> State) : CanvasAction {
        internal StateReading<bool> Reading => new(State.Read, State.State.Changed);
    }

    internal sealed record Number(Preference<UiNumber> State, GripShape Grip, Option<Color> GripColour, Option<string> Format, Option<string> IconState) : CanvasAction {
        internal StateReading<UiNumber> Reading => new(State.Read, State.State.Changed);
        internal IO<Unit> Set(decimal value) => State.Read.Bind(current => State.Write(current.WithValue(value)));
    }

    internal sealed record Choice(Seq<(Nomen Nomen, IO<Unit> Select)> Items, StateReading<Func<int, bool>> Checked) : CanvasAction;

    internal sealed record Group(Seq<CanvasCommand> Commands) : CanvasAction;
}
