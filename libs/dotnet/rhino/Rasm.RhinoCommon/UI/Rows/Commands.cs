using Eto.Forms;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandAppearance(string Name, string Caption) {
    public Option<string> Help { get; init; }
    public Option<IconResource> Icon { get; init; }
    public Option<ButtonDisplay> Display { get; init; }
    public RuiPlatforms Platforms { get; init; } = RuiPlatforms.Both;

    public Option<ButtonDisplay> Presented => Icon.IsSome ? Display : ButtonDisplay.Text;

    internal string Text => LocalText.Of(Caption).Local;

    internal Option<IconResource> Drawn => Presented.Exists(static display => display == ButtonDisplay.Text) ? None : Icon;

    internal bool Labeled => Presented.Exists(static display => display != ButtonDisplay.Icon);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record Invoke {
    public Option<Keys> Shortcut { get; init; }

    public sealed record Script(Macro Macro) : Invoke;

    public sealed record Effect(Func<RowScope, IO<Unit>> Run) : Invoke;

    public sealed record Popup(Func<RowScope, IO<Seq<Seq<Command<Invoke>>>>> Groups) : Invoke;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Command<TInvoke> where TInvoke : notnull {
    private Command(CommandAppearance appearance) => Appearance = appearance;

    public CommandAppearance Appearance { get; }
    public Option<RowRule> Enabled { get; init; }

    public sealed record Run(CommandAppearance Appearance, TInvoke Invoke) : Command<TInvoke>(Appearance) {
        public Option<RowRule> Marked { get; init; }
        public Option<Run> Alternate { get; init; }

        internal Run Within(Option<RowRule> outer)
            => this with { Enabled = (from gate in outer from own in Enabled select gate & own) | outer | Enabled };
    }

    public sealed record Choice(CommandAppearance Appearance, Seq<Run> Members) : Command<TInvoke>(Appearance);

    public sealed record Menu(CommandAppearance Appearance, Seq<Seq<Command<TInvoke>>> Groups) : Command<TInvoke>(Appearance) {
        public Option<Run> Primary { get; init; }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CommandHost {

    // --- [STATE]

    private readonly RowScope _scope;
    private readonly IO<Seq<Seq<Command<Invoke>>>> _latest;
    private readonly EnvIO _environment;
    private readonly Listeners<Unit> _reshapes = new();
    private readonly Listeners<Unit> _refreshes = new();
    private readonly Ref<HashSet<string>> _running = Ref(HashSet<string>());
    private readonly Ref<Option<Owned<ContextMenu>>> _popped = Ref(Option<Owned<ContextMenu>>.None);

    private CommandHost(IO<Seq<Seq<Command<Invoke>>>> latest, RowScope scope, EnvIO environment) => (_latest, _scope, _environment) = (latest, scope, environment);

    public static IO<CommandHost> Open(Seq<Seq<Command<Invoke>>> groups, RowScope scope) => Open(IO.pure(groups), scope);

    public static IO<CommandHost> Open(IO<Seq<Seq<Command<Invoke>>>> latest, RowScope scope)
        => from environment in IO.env
           from host in IO.lift(() => new CommandHost(latest, scope, environment))
           from heard in scope.Listen(_ => host.Refresh)
           select host;

    // --- [REFRESHING]

    public IO<Unit> Refresh => _reshapes.Raise(unit) >> _refreshes.Raise(unit);

    private IO<Unit> Refreshed(IO<Unit> refresh, Seq<RowRule> rules)
        => from shown in refresh
           from heard in _refreshes.Listen(_ => refresh)
           from watched in unless(rules.IsEmpty, Subscriptions.Merged(rules.Bind(rule => rule.Changes(_scope))).Attach(_ => refresh.OnUiThread())).As()
           select unit;

    private IO<Unit> Followed(Func<Seq<Seq<Command<Invoke>>>, IO<Unit>> realize)
        => from environment in IO.env
           from shaped in IO.lift(static () => Ref(Option<Owned<Seq<Seq<CommandFace>>>>.None))
           let reshape =
               (from groups in _latest
                let faces = groups.Map(static cluster => cluster.Map(CommandFace.Of).Strict()).Strict()
                from held in shaped.ValueIO
                from replaced in unless(held.Exists(owned => owned.Value == faces),
                    Products.Clear(shaped).Bind(_ => Products.Replace(shaped, realize(groups).Map(_ => faces))).Map(unit)).As()
                select unit).Scoped(environment)
           from first in reshape
           from heard in _reshapes.Listen(_ => reshape)
           select unit;

    // --- [PRESSES]

    public IO<Unit> Press
        => _latest.Bind(groups => groups.Flatten().Head.Traverse(command => command.Switch(
            this,
            run: static (host, run) => host.Started(run).Map(unit),
            choice: static (host, choice) => host.Gated(choice.Enabled, host.Popped([[choice]])),
            menu: static (host, menu) => host.Gated(menu.Enabled, host.Popped(menu.Groups)))).As()).Map(unit);

    public IO<Unit> Keyed(KeyEventArgs args)
        => from groups in _latest
           from started in Runs(groups).Find(run => run.Invoke.Shortcut.Exists(keys => keys == args.KeyData)).Traverse(Started).As()
           from handled in IO.lift(() => { args.Handled = started.IfNone(noneValue: false); })
           select unit;

    private IO<bool> Started(Command<Invoke>.Run run)
        => from holds in _scope.Holds(run.Enabled)
           from prior in holds ? _running.Exchange(held => held.TryAdd(run.Appearance.Name)) : _running.ValueIO
           let starts = holds && !prior.Contains(run.Appearance.Name)
           from started in when(starts, Refresh >> IO.lift(() => Session.Start(
               Delivered(run).Finally(_running.Exchange(held => held.Remove(run.Appearance.Name)).Bind(_ => Refresh.OnUiThread())), run.Appearance.Name))).As()
           select holds;

    private IO<Unit> Delivered(Command<Invoke>.Run run)
        => run.Invoke.Switch(
            (Host: this, Run: run),
            script: static (at, script) => at.Host._scope.DocumentIO.Bind(document => Documents.RunScript(document, script.Macro.Text, echo: false, Some(at.Run.Appearance.Text))),
            effect: static (at, effect) => effect.Run(at.Host._scope),
            popup: static (at, popup) => popup.Groups(at.Host._scope).Bind(at.Host.Popped));

    private IO<Unit> Popped(Seq<Seq<Command<Invoke>>> groups)
        => Products.Replace(_popped,
                from menu in use(static () => new ContextMenu())
                from filled in Filled(menu.Items, groups, IO.pure(groups))
                select menu).Scoped(_environment)
            .Bind(static menu => IO.lift(menu.Show));

    private IO<Unit> Gated(Option<RowRule> gate, IO<Unit> effect) => _scope.Holds(gate).Bind(holds => when(holds, effect).As());

    private static Seq<Command<Invoke>.Run> Runs(Seq<Seq<Command<Invoke>>> groups)
        => groups.Flatten().Bind(static command => command.Switch(
            run: static run => Seq(run),
            choice: static choice => choice.Members.Map(member => member.Within(choice.Enabled)),
            menu: static menu => (menu.Primary.ToSeq() + Runs(menu.Groups)).Map(run => run.Within(menu.Enabled))));

    // --- [COMMANDS]

    private IO<Command> Commanded(Command<Invoke>.Run run, IO<Command<Invoke>.Run> latest)
        => Bound(run, latest, run.Marked.IsSome ? new CheckCommand() : new Command());

    private IO<TCommand> Bound<TCommand>(Command<Invoke>.Run run, IO<Command<Invoke>.Run> latest, TCommand command) where TCommand : Command
        => from applied in Applied(run.Appearance, command, run.Invoke.Shortcut.IfNone(Keys.None))
           from pressed in Subscriptions.On<EventArgs>(h => command.Executed += h, h => command.Executed -= h).Attach(_ => latest.Bind(Started).Map(static _ => unit))
           from refreshed in Refreshed(
               from current in latest
               from holds in _scope.Holds(current.Enabled)
               from marked in current.Marked.Traverse(mark => mark.Holds(_scope)).As()
               from running in _running.ValueIO
               from shown in IO.lift(() => {
                   command.Enabled = holds && !running.Contains(current.Appearance.Name);
                   (from check in Optional(command as CheckCommand) from mark in marked select (check, mark)).Iter(static held => held.check.Checked = held.mark);
               })
               select unit,
               run.Enabled.ToSeq() + run.Marked.ToSeq())
           select command;

    private IO<Command> Gated(CommandAppearance appearance, Option<RowRule> gate, IO<Option<RowRule>> latest)
        => from command in IO.lift(static () => new Command())
           from applied in Applied(appearance, command, Keys.None)
           from refreshed in Refreshed(latest.Bind(_scope.Holds).Bind(holds => IO.lift(() => { command.Enabled = holds; })), gate.ToSeq())
           select command;

    private static IO<Unit> Applied(CommandAppearance appearance, Command command, Keys shortcut)
        => IO.lift(() => {
            (command.ID, command.MenuText, command.ToolBarText, command.ToolTip, command.Shortcut) =
                (appearance.Name, appearance.Text, appearance.Labeled ? appearance.Text : "", LocalText.Of(appearance.Help.IfNone(appearance.Caption)).Local, shortcut);
        });

    private IO<Seq<RadioCommand>> Radios(Command<Invoke>.Choice choice, IO<Command<Invoke>.Choice> latest)
        => choice.Members.Map(static (member, at) => (Member: member, At: at)).FoldM(Seq<RadioCommand>(), (made, held) =>
            from radio in IO.lift(() => new RadioCommand { Controller = made.Head.ValueUnsafe() })
            from bound in Bound(held.Member.Within(choice.Enabled), latest.Map(current => current.Members[held.At].Within(current.Enabled)), radio)
            select made.Add(bound)).As();

    // --- [MENUS]

    public IO<ContextMenu> Menu
        => from menu in use(static () => new ContextMenu())
           from filled in Fill(menu.Items)
           from opening in Subscriptions.On<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h).Within(_ => Refresh)
           select menu;

    public IO<Unit> Fill(MenuItemCollection items) => Followed(groups => Filled(items, groups, _latest));

    private IO<ContextMenu> Opening(IO<Seq<Seq<Command<Invoke>>>> groups)
        => from menu in use(static () => new ContextMenu())
           from populated in Populated(menu.Items, groups, Subscriptions.On<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h))
           select menu;

    private IO<Unit> Populated(MenuItemCollection items, IO<Seq<Seq<Command<Invoke>>>> read, HostEvent<EventArgs> opening)
        => from environment in IO.env
           from shown in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from attached in opening.Within(_ =>
               (from groups in read
                from cleared in Products.Clear(shown)
                from filled in Products.Replace(shown, Filled(items, groups, IO.pure(groups)))
                select unit).Scoped(environment))
           select unit;

    private IO<Unit> Filled(MenuItemCollection items, Seq<Seq<Command<Invoke>>> groups, IO<Seq<Seq<Command<Invoke>>>> latest)
        => from placed in groups.Map(static (cluster, at) => (Cluster: cluster, At: at)).MapM(listed =>
            from separator in use(static () => (MenuItem)new SeparatorMenuItem())
            from made in listed.Cluster.Map(static (command, at) => (Command: command, At: at)).MapM(held => Items(held.Command, latest.Map(current => current[listed.At][held.At])))
            from added in separator.Cons(made.Flatten()).MapM(item => Added(items, item))
            select unit)
           from trimmed in IO.lift(items.Trim)
           select unit;

    private static IO<Unit> Added(MenuItemCollection items, MenuItem item)
        => IO.lift(() => items.Add(item)).Bind(_ => Products.Released(() => items.Remove(item)));

    private IO<Seq<MenuItem>> Items(Command<Invoke> command, IO<Command<Invoke>> latest)
        => command.Switch(
            (Host: this, Latest: latest),
            run: static (at, run) => run.Invoke.SwitchPartially(
                (at.Host, Run: run, Latest: at.Latest.Map(static held => (Command<Invoke>.Run)held)),
                @default: static (held, _) =>
                    from made in held.Host.Commanded(held.Run, held.Latest)
                    from item in use(made.CreateMenuItem)
                    from drawn in Drawn(held.Run.Appearance, item)
                    select Seq(item),
                popup: static (held, _) =>
                    from sub in held.Host.Submenu(held.Run.Appearance, held.Run.Enabled, held.Latest.Map(static run => run.Enabled))
                    from populated in held.Host.Populated(sub.Items, held.Latest.Bind(held.Host.Offered), Subscriptions.On<EventArgs>(h => sub.Opening += h, h => sub.Opening -= h))
                    select Seq<MenuItem>(sub)),
            choice: static (at, choice) => at.Host.Radios(choice, at.Latest.Map(static held => (Command<Invoke>.Choice)held)).Bind(static radios => radios.MapM(static radio => use(radio.CreateMenuItem))),
            menu: static (at, menu) =>
                from sub in at.Host.Submenu(menu.Appearance, menu.Enabled, at.Latest.Map(static held => ((Command<Invoke>.Menu)held).Enabled))
                from trimmed in IO.lift(() => { sub.Trim = true; })
                from filled in at.Host.Filled(sub.Items, menu.Groups, at.Latest.Map(static held => ((Command<Invoke>.Menu)held).Groups))
                select Seq<MenuItem>(sub));

    private IO<Seq<Seq<Command<Invoke>>>> Offered(Command<Invoke>.Run run)
        => run.Invoke.SwitchPartially(_scope, @default: static (_, _) => IO.pure(Seq<Seq<Command<Invoke>>>()), popup: static (scope, popup) => popup.Groups(scope));

    private IO<SubMenuItem> Submenu(CommandAppearance appearance, Option<RowRule> gate, IO<Option<RowRule>> latest)
        => from command in Gated(appearance, gate, latest)
           from sub in use(() => new SubMenuItem { Text = command.MenuText, ToolTip = command.ToolTip, Trim = false, Command = command })
           from drawn in Drawn(appearance, sub)
           select sub;

    private static IO<Unit> Drawn(CommandAppearance appearance, MenuItem item)
        => (from icon in appearance.Drawn
            from button in Optional(item as ButtonMenuItem)
            select Icons.Themed(icon, IconSlot.Small, None, frames => button.Image = frames)).IfNone(IO.pure(unit));

    // --- [BUTTONS]

    public IO<Control> Buttons(IconSlot slot)
        => from frame in use(static () => new Panel())
           from followed in Followed(groups =>
               from content in groups is [[var only]]
                   ? Presented(only, _latest.Map(static current => current[0][0]), slot)
                   : Strip(groups, slot)
               from placed in Products.Changed(() => frame.Content, held => frame.Content = held, content)
               select unit)
           select (Control)frame;

    public IO<Control> AddRemove(IO<(Command<Invoke>.Run Add, Command<Invoke>.Run Remove)> latest)
        => from first in latest
           from adding in Commanded(first.Add, latest.Map(static pair => pair.Add))
           from removing in Commanded(first.Remove, latest.Map(static pair => pair.Remove))
           from pair in use(() => new AddRemoveButton {
               AddToolTip = adding.ToolTip, AddCommand = adding, AddEnabled = adding.Enabled,
               RemoveToolTip = removing.ToolTip, RemoveCommand = removing, RemoveEnabled = removing.Enabled,
           })
           select (Control)pair;

    private IO<Control> Strip(Seq<Seq<Command<Invoke>>> groups, IconSlot slot)
        => from rows in groups.Map(static (cluster, at) => (Cluster: cluster, At: at)).Filter(static listed => !listed.Cluster.IsEmpty).MapM(listed =>
            from presented in listed.Cluster.Map(static (command, at) => (Command: command, At: at)).MapM(held => Presented(held.Command, _latest.Map(current => current[listed.At][held.At]), slot))
            from row in Containers.Frame(static () => new RhinoButtonRow { VerticalContentAlignment = VerticalAlignment.Center })
            from filled in IO.lift(() => presented.Iter(control => row.Items.Add(control)))
            select row)
           from strip in Containers.Frame(() => new StackLayout([.. rows.Map(static row => (StackLayoutItem)row)]) {
               Orientation = Orientation.Horizontal,
               Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Panel).Width,
               VerticalContentAlignment = VerticalAlignment.Center,
           })
           select (Control)strip;

    private IO<Control> Presented(Command<Invoke> command, IO<Command<Invoke>> latest, IconSlot slot)
        => command.Switch(
            (Host: this, Latest: latest, Slot: slot),
            run: static (at, run) =>
                from control in at.Host.Presented(run, at.Latest.Map(static held => (Command<Invoke>.Run)held), at.Slot)
                from alternate in unless(run.Alternate.IsNone,
                    at.Host.Opening(at.Latest.Map(static held => Seq(((Command<Invoke>.Run)held).Alternate.Map<Command<Invoke>>(alternate => alternate.Within(held.Enabled)).ToSeq())))
                        .Bind(menu => IO.lift(() => { control.ContextMenu = menu; }))).As()
                select control,
            choice: static (at, choice) =>
                from radios in at.Host.Radios(choice, at.Latest.Map(static held => (Command<Invoke>.Choice)held))
                from strip in Segmented(SegmentedSelectionMode.Single, at.Slot, choice.Members.Zip(radios, static (member, radio) => ((Command)radio, member.Appearance.Drawn, Option<ContextMenu>.None)))
                select (Control)strip,
            menu: static (at, menu) =>
                from opened in at.Host.Opening(at.Latest.Map(static held => ((Command<Invoke>.Menu)held).Groups))
                from dropped in at.Host.Gated(menu.Appearance, menu.Enabled, at.Latest.Map(static held => held.Enabled))
                from control in menu.Primary.Match(
                    Some: primary => at.Host.Split(menu, primary, at.Latest.Map(static held => (Command<Invoke>.Menu)held), dropped, opened, at.Slot),
                    None: () => Segmented(SegmentedSelectionMode.None, at.Slot, (dropped, menu.Appearance.Drawn, opened)).Map(static strip => (Control)strip))
                select control);

    private IO<Control> Presented(Command<Invoke>.Run run, IO<Command<Invoke>.Run> latest, IconSlot slot)
        => run.Invoke.SwitchPartially(
            (Host: this, Run: run, Latest: latest, Slot: slot),
            @default: static (at, _) =>
                from command in at.Host.Commanded(at.Run, at.Latest)
                from control in at.Run.Marked.IsSome
                    ? Segmented(SegmentedSelectionMode.Multiple, at.Slot, (command, at.Run.Appearance.Drawn, None)).Map(static strip => (Control)strip)
                    : Pushed(at.Run.Appearance, command, at.Slot)
                select control,
            popup: static (at, _) =>
                from menu in at.Host.Opening(at.Latest.Bind(at.Host.Offered))
                from command in at.Host.Gated(at.Run.Appearance, at.Run.Enabled, at.Latest.Map(static run => run.Enabled))
                from strip in Segmented(SegmentedSelectionMode.None, at.Slot, (command, at.Run.Appearance.Drawn, menu))
                select (Control)strip);

    private static IO<Control> Pushed(CommandAppearance appearance, Command command, IconSlot slot)
        => from button in appearance.Labeled
               ? use(() => new Button { Text = command.ToolBarText, ToolTip = command.ToolTip, Command = command }).Map(static held => (Control: (Control)held, Paint: (Action<Eto.Drawing.Icon>)(frames => held.Image = frames)))
               : use(() => new ImageButton { MaskImageWithBackgroundColorWhenDisabled = true, ToolTip = command.ToolTip, Command = command }).Map(static held => (Control: (Control)held, Paint: (Action<Eto.Drawing.Icon>)(frames => held.Image = frames)))
           from themed in appearance.Drawn.Traverse(icon => Icons.Themed(icon, slot, button.Control, button.Paint)).As()
           select button.Control;

    private IO<Control> Split(
        Command<Invoke>.Menu menu, Command<Invoke>.Run primary, IO<Command<Invoke>.Menu> latest, Command dropped, ContextMenu opened, IconSlot slot)
        => from pressed in Commanded(primary.Within(menu.Enabled), latest.Map(held => held.Primary.IfNone(primary).Within(held.Enabled)))
           from strip in Segmented(primary.Marked.IsSome ? SegmentedSelectionMode.Multiple : SegmentedSelectionMode.None, slot, (pressed, None, None), (dropped, None, opened))
           let painted =
               from current in latest
               from marks in Members(current).MapM(member => member.Marked.Traverse(mark => mark.Holds(_scope)).As().Map(holds => Conversions.Present(holds.IfNone(noneValue: false), member.Appearance)))
               from frames in (marks.Somes().Head.Bind(static appearance => appearance.Drawn) | primary.Appearance.Drawn).Traverse(art => Icons.Frames(art, slot)).As()
               from shown in IO.lift(() => { strip.Items[0].Image = frames.ValueUnsafe(); })
               select unit
           from themed in HostTheme.Applied(strip, painted)
           from refreshed in Refreshed(painted, Members(menu).Choose(static member => member.Marked))
           select (Control)strip;

    private static Seq<Command<Invoke>.Run> Members(Command<Invoke>.Menu menu)
        => menu.Groups.Flatten().Bind(static held => held is Command<Invoke>.Choice choice ? choice.Members : []).Strict();

    // --- [SEGMENTS]

    private static IO<SegmentedButton> Segmented(SegmentedSelectionMode mode, IconSlot slot, params Seq<(Command Command, Option<IconResource> Icon, Option<ContextMenu> Menu)> segments)
        => from strip in use(() => new SegmentedButton { SelectionMode = mode })
           from placed in segments.MapM(segment =>
               from item in use(() => segment.Menu.Map<SegmentedItem>(menu => new MenuSegmentedItem(segment.Command) { CanSelect = false, Menu = menu }).IfNone(() => new ButtonSegmentedItem(segment.Command)))
               from added in IO.lift(() => strip.Items.Add(item))
               from themed in segment.Icon.Traverse(icon => Icons.Themed(icon, slot, strip, frames => item.Image = frames)).As()
               select unit)
           select strip;

    // --- [FACES]

    private sealed record CommandFace(CommandAppearance Appearance, Type Kind, Option<Keys> Shortcut, bool Marked, Seq<Seq<CommandFace>> Parts) {
        public static CommandFace Of(Command<Invoke> command)
            => command.Switch(
                run: static run => new CommandFace(run.Appearance, run.Invoke.GetType(), run.Invoke.Shortcut, run.Marked.IsSome, [run.Alternate.ToSeq().Map(Of).Strict()]),
                choice: static choice => new CommandFace(choice.Appearance, choice.GetType(), None, Marked: false, [choice.Members.Map(Of).Strict()]),
                menu: static menu => new CommandFace(menu.Appearance, menu.GetType(), None, Marked: false, menu.Primary.ToSeq().Map(Of).Strict().Cons(menu.Groups.Map(static cluster => cluster.Map(Of).Strict())).Strict()));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CommandRows {
    public static Command<Invoke>.Run Toggle(CommandAppearance appearance, Func<RowScope, RowValue<bool>> value)
        => new(appearance, new Invoke.Effect(scope => RowEditor<bool>.Open(IO.pure(value(scope)))
            .Bind(static editor => editor.Changed(new Edit<Func<Option<bool>, Fin<Option<bool>>>>.Changed(Applies: true, static held => Some(!held.IfNone(noneValue: false))))))) {
            Marked = Holding(value, held: true),
        };

    public static Command<Invoke>.Choice Choices<T>(CommandAppearance appearance, Func<RowScope, RowValue<T>> value, Seq<T> items, Func<T, CommandAppearance> member) where T : notnull
        => new(appearance, items.Map(item => new Command<Invoke>.Run(member(item), new Invoke.Effect(scope => RowEditor<T>.Open(IO.pure(value(scope)))
            .Bind(editor => editor.Edited(new Edit<T>.Changed(Applies: true, item))))) { Marked = Holding(value, item) }));

    private static RowRule Holding<T>(Func<RowScope, RowValue<T>> value, T held) where T : notnull
        => new(scope => value(scope).Shown.Map(shown => shown == Some(held))) { Changes = scope => value(scope).Changes };
}
