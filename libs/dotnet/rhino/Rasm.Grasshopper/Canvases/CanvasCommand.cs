using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Forms;
using Grasshopper2.Extensions;
using Grasshopper2.Parsing;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Slider;
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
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

    internal Seq<CanvasCommand> Leaves => Action is CanvasAction.Group group ? group.Commands.Bind(static child => child.Leaves).Strict() : [this];

    public Seq<CanvasCommand> Options => Action is CanvasAction.Choice choice
        ? choice.Items.Map((item, index) => this with {
            Nomen = item.Nomen,
            Action = new CanvasAction.Toggle(Preference.Of(choice.Checked.Read.Map(selected => selected(index)),
                active => when(active, item.Select).As(), HostEvent.Of(choice.Checked.Changed))),
            Shortcut = Keys.None,
        }).Strict()
        : [];

    // --- [KINDS]

    public static CanvasCommand Run(Nomen nomen, Func<Canvas, IO<Unit>> body) => new(nomen, new CanvasAction.Run(body));
    public static CanvasCommand Run(Nomen nomen, Func<Canvas, SelectionResult, IO<Unit>> body) => new(nomen, new CanvasAction.Picked(body));

    public static CanvasCommand Edit(Nomen nomen, params Seq<DocumentEdit> edits)
        => Run(nomen, canvas => canvas.Document.Edit(nomen.Name, edits).Map(unit)) with { Enabled = static canvas => canvas.Document is not null };

    public static CanvasCommand Toggle(Nomen nomen, Preference<bool> state) => new(nomen, new CanvasAction.Toggle(state));

    public static CanvasCommand Number(Nomen nomen, Preference<UiNumber> state, GripShape grip = GripShape.Label,
        Option<Color> gripColour = default, Option<string> format = default, Option<string> iconState = default)
        => new(nomen, new CanvasAction.Number(state, grip, gripColour, format, iconState));

    public static CanvasCommand Choose<T>(Nomen nomen, Preference<T> state, params Seq<(Nomen Nomen, T Value)> choices) where T : notnull
        => Choose(nomen, choices.Map(choice => (choice.Nomen, state.Write(choice.Value))).Strict(),
            new(state.Read.Map(held => fun((int index) => Conversions.Same(held, choices[index].Value))), state.Signal.Feed));

    public static CanvasCommand Choose(Nomen nomen, Seq<(Nomen Nomen, IO<Unit> Select)> choices, StateReading<Func<int, bool>> chosen)
        => new(nomen, new CanvasAction.Choice(choices, chosen));

    public static CanvasCommand Group(Nomen nomen, params Seq<CanvasCommand> commands) => new(nomen, new CanvasAction.Group(commands));

    // --- [GROUPS]

    internal CanvasCommand Under(CanvasCommand parent)
        => this with {
            Menu = Menu || (Context.IsNone && parent.Menu),
            Context = Menu ? Context : Context || parent.Context,
            Requires = actions => parent.Requires(actions) && Requires(actions),
            Enabled = canvas => parent.Enabled(canvas) && Enabled(canvas),
            EnabledAt = pick => parent.EnabledAt(pick) && EnabledAt(pick),
        };

    internal CanvasCommand Resolved()
        => Action is CanvasAction.Group group
            ? this with { Action = new CanvasAction.Group(group.Commands.Map(child => child.Under(this).Resolved()).Strict()) }
            : this;

    internal Option<CanvasCommand> Placed(Option<SelectionResult> pick = default)
        => Action is CanvasAction.Group group
            ? group.Commands.Choose(child => child.Placed(pick)).Strict() switch { [] => None, var children => Some(this with { Action = new CanvasAction.Group(children) }) }
            : Conversions.Present(pick.Match(Some: hit => Context.Exists(matches => matches(hit)), None: () => Menu), this);

    // --- [EFFECT]

    public bool Available(Canvas canvas, Option<SelectionResult> pick = default)
        => Requires(canvas.AllowedActions) && Enabled(canvas)
            && (Action is not CanvasAction.Picked || pick.IsSome)
            && pick.ForAll(hit => ReferenceEquals(hit.Document, canvas.Document) && EnabledAt(hit) && hit.Kind switch {
                Pick.None => true,
                Pick.ForegroundObject or Pick.BackgroundObject => hit.Document.Objects.Find(hit.ObjectUnderPick) is not null,
                Pick.Inlet => hit.Document.Objects.FindParameter(hit.InletUnderPick)?.Attributes is IParameterAttributes { HasInlet: true },
                Pick.Outlet => hit.Document.Objects.FindParameter(hit.OutletUnderPick)?.Attributes is IParameterAttributes { HasOutlet: true },
                Pick.Wire => WireRoute.Sockets(hit.Document, hit.WireUnderPick).IsSome,
                _ => false,
            });

    public IO<Unit> Apply(Canvas canvas, Option<SelectionResult> pick = default)
        => IO.lift(() => Fault.Unless(Available(canvas, pick), RhinoReason.Declined, Nomen.Name)).Bind(_ => Effect(canvas, pick)).OnMainThread;

    internal Unit Execute(Canvas canvas, Option<SelectionResult> pick, Keys accelerator = default)
        => Ran(canvas, pick, () => Effect(canvas, pick), None, accelerator);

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
        bool consumed = CanvasOperations.Forwarded(canvas, accelerator);
        IO<Unit> command = IO.lift(() => !consumed && ReferenceEquals(document, canvas.Document) && Available(canvas, pick))
            .Bind(allowed => when(allowed, IO.lift(effect).Flatten()).As())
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
                (toSeq(Relationship.Items).Map(static relation => (Name: relation.Noun, Relation: relation, Depth: Some(1))) + Seq(
                    (Name: "All Upstream Objects", Relation: Relationship.Inputs, Depth: Option<int>.None),
                    (Name: "All Downstream Objects", Relation: Relationship.Outputs, Depth: Option<int>.None)))
                .Map(item => Run(new Nomen($"{verb} {item.Name}", $"{info} the {item.Name} of the selected objects"), canvas =>
                    ObjectQuery.Selected().Related(item.Relation, item.Depth).Select(canvas.Document, mode).Map(unit))).Strict()) with {
                Menu = true,
                Requires = static actions => actions.AllowObjectSelect,
                Enabled = static canvas => canvas.Document is { Objects.SelectedCount: > 0 },
            };
        }).Strict() + Seq(
            Run(new Nomen("Select Connected Objects", "Selects both objects connected by this wire"), static (canvas, hit) =>
                new ObjectQuery(ObjectQuery.Picked(hit).Find(canvas.Document).Map(Connectivity.GetConnectiveId).Strict()).Select(canvas.Document, SelectionMode.Include).Map(unit)) with {
                Context = Some<Func<SelectionResult, bool>>(static hit => hit.Kind is Pick.Wire),
                Requires = static actions => actions.AllowObjectSelect,
            },
            Run(new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"), Searching) with {
                Shortcut = Application.Instance.CommonModifier | Keys.F,
                Menu = true,
                Requires = static actions => actions.AllowObjectSelect,
                Enabled = static canvas => canvas.Document is not null,
            });

    private static IO<Unit> Searching(Canvas canvas)
        => IO.lift(() => {
            Document document = canvas.Document;
            ObjectQuery prior = ObjectQuery.Selected(secondary: true).Find(document).Map(static member => member.InstanceId).Strict();
            RectangleF frame = canvas.VisibleFrame;
            float screenScale = canvas.Projection.ZoomInverse;
            SizeF size = new(StandardLayout.LargeObjectWidth * screenScale, StandardLayout.ParameterMinHeight * screenScale);
            canvas.ShowInlineEditor(
                new RectangleF(new PointF(frame.MiddleX - size.Width / 2f, frame.Top + size.Height), size),
                "",
                text => Session.Run(Found(text.Trim()))
                    .Match(count => (IResult)Result<int>.Succeed(count, text), error => Result<int>.Fail(error.Message, text)),
                () => ignore(Session.Run(when(ReferenceEquals(document, canvas.Document), prior.Select(document, SelectionMode.Promote).Map(unit)).As())));

            IO<int> Found(string pattern)
                => IO.lift(() =>
                    from current in Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity)
                    let found = (pattern.Length is 0 ? prior : ObjectQuery.Matching(pattern)).Find(document)
                    from matched in Fault.Unless(pattern.Length is 0 || !found.IsEmpty, RhinoReason.Missing, pattern)
                    select ObjectQuery.Changed(document, SelectionMode.Promote, found)).OnMainThread;
        });

    // --- [MENUS]

    internal IO<Seq<MenuItem>> Items(Canvas canvas, Option<SelectionResult> pick, Option<HostEvent<Unit>> menu = default) {
        Keys shortcut = menu.IsSome ? Shortcut : Keys.None;
        return Icon.Traverse(icon => Rendered(canvas, icon)).As().Bind(image => Action switch {
            CanvasAction.Group { Commands: var children } =>
                from parent in Scopes.Acquired(IO.lift(() => new SubMenuItem { Text = Nomen.Name, ToolTip = Nomen.Info, Image = image.ValueUnsafe() }))
                let changed = menu.Map(source => source + Opening(parent))
                from nested in children.MapM(command => command.Items(canvas, pick, changed))
                from added in IO.lift(() => parent.Items.AddRange(nested.Flatten()))
                from watched in EnabledOn(value => parent.Enabled = value)
                select Seq<MenuItem>(parent),
            CanvasAction.Choice choice =>
                from radios in Radios(choice, canvas, pick, static (name, active, choose) => Cmd.CreateRadio(name.Name, name.Info, active, (_, _) => choose(true)),
                    static (radio, active) => radio.Checked = active, menu.IsSome)
                from grouped in IO.lift(() => radios.Skip(1).Iter(radio => radio.Controller = radios[0]))
                from items in radios.MapM(radio => Item(radio, Keys.None, image))
                select items,
            CanvasAction.Toggle toggle =>
                from command in Toggled(toggle, canvas, pick,
                    (active, choose) => Cmd.CreateCheck(Nomen.Name, Nomen.Info, active, (sender, _) => choose(sender is CheckCommand { Checked: true })),
                    static (check, active) => check.Checked = active, menu.IsSome, shortcut)
                from item in Item(command, shortcut, image)
                select Seq(item),
            CanvasAction.Run or CanvasAction.Picked or CanvasAction.Number =>
                IO.lift(() => Cmd.Create(Nomen.Name, Nomen.Info, (_, _) => Execute(canvas, pick, shortcut), canvas))
                    .Bind(command => Item(command, shortcut, image))
                    .Map(static item => Seq(item)),
        });

        IO<MenuItem> Item(Command command, Keys accelerator, Option<Icon> image)
            => from shown in IO.lift(() => (command.Image, command.Shortcut) = (image.ValueUnsafe(), accelerator))
               from item in Scopes.Acquired(IO.lift(command.CreateMenuItem))
               from watched in EnabledOn(value => command.Enabled = value)
               select item;

        IO<Unit> EnabledOn(Action<bool> set) {
            IO<Unit> update = IO.lift(() => set(Available(canvas, pick)));
            return update >> menu.Map(source => source.Within(_ => update)).IfNone(unitIO);
        }
    }

    internal static HostEvent<Unit> Opening(SubMenuItem menu)
        => HostEvent.Of<EventArgs>(handler => menu.Opening += handler, handler => menu.Opening -= handler).Signal().Shared();

    internal IO<T> Toggled<T>(CanvasAction.Toggle toggle, Canvas canvas, Option<SelectionResult> pick,
        Func<bool, Action<bool>, T> create, Action<T, bool> show, bool follow = false, Keys accelerator = default) where T : notnull
        => Bound(toggle.State.Read, canvas, pick, (active, set) => create(active, value => set(toggle.State.Write(value))), show,
            follow ? Some(toggle.State.Signal) : None, accelerator);

    internal IO<Seq<T>> Radios<T>(CanvasAction.Choice choice, Canvas canvas, Option<SelectionResult> pick,
        Func<Nomen, bool, Action<bool>, T> create, Action<T, bool> show, bool follow = false)
        => Bound(choice.Checked.Read, canvas, pick, (selected, set) => choice.Items.Map((item, index) =>
                create(item.Nomen, selected(index), active => ignore(Conversions.Present(active || choice.Items.Count is 1, item.Select)
                    .Iter(change => set(active ? change : unitIO))))).Strict(),
            (radios, selected) => toSeq(radios.AsEnumerable().Index()).Iter(row => show(row.Item, selected(row.Index))),
            follow ? Some(HostEvent.Of(choice.Checked.Changed)) : None);

    internal IO<T> Bound<T, TValue>(IO<TValue> read, Canvas canvas, Option<SelectionResult> pick,
        Func<TValue, Action<IO<Unit>>, T> create, Action<T, TValue> show, Option<HostEvent<Unit>> changes = default, Keys accelerator = default) where T : notnull where TValue : notnull
        => from initial in read
           from control in IO.lift(static () => Ref(Option<T>.None))
           let refresh = read.Bind(current => control.Exchange(static _ => None).Bind(held =>
               IO.lift(() => held.Iter(item => show(item, current))).Ensuring(control.Exchange(_ => held).Map(unit))))
           from item in IO.lift(() => create(initial, change => control.Value.Iter(_ => Ran(canvas, pick, () => change, Some(refresh), accelerator))))
           from held in control.Exchange(_ => Some(item))
           from followed in changes.Map(changed => changed.Within(_ => refresh)).IfNone(unitIO)
           select item;

    private static IO<Icon> Rendered(Canvas canvas, IIcon icon) {
        float side = float.Ceiling(SystemFonts.Menu().LineHeight);
        return toSeq(Screen.Screens).Map(static screen => screen.LogicalPixelSize).Add(1f).Distinct().MapM(scale => {
            int pixels = int.CreateSaturating(float.Ceiling(side * scale));
            return Scopes.Acquired(icon.Raster(canvas.Skin, new Size(pixels, pixels), SystemColors.ControlBackground))
                .Map(bitmap => new IconFrame(scale, bitmap));
        }).Bind(frames => Scopes.Acquired(IO.lift(() => new Icon(frames))));
    }
}

internal closed record CanvasAction {
    internal sealed record Run(Func<Canvas, IO<Unit>> Body) : CanvasAction;
    internal sealed record Picked(Func<Canvas, SelectionResult, IO<Unit>> Body) : CanvasAction;

    internal sealed record Toggle(Preference<bool> State) : CanvasAction;

    internal sealed record Number(Preference<UiNumber> State, GripShape Grip, Option<Color> GripColour, Option<string> Format, Option<string> IconState) : CanvasAction {
        internal IO<Unit> Set(decimal value) => State.Read.Bind(current => State.Write(current.WithValue(value)));
    }

    internal sealed record Choice(Seq<(Nomen Nomen, IO<Unit> Select)> Items, StateReading<Func<int, bool>> Checked) : CanvasAction;
    internal sealed record Group(Seq<CanvasCommand> Commands) : CanvasAction;
}
