using CommunityToolkit.Mvvm.Input;
using Eto.Forms;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.UI.Styling;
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

public sealed record CommandControl(Control Control, IO<Unit> Refresh) {
    public static IO<CommandControl> Button(Command<Invoke> command, IconSlot slot, RowScope scope) => Hosted(scope, host => host.Presented(command, slot));

    public static IO<CommandControl> Strip(Seq<Seq<Command<Invoke>>> groups, IconSlot slot, RowScope scope) => Hosted(scope, host => host.Strip(groups, slot));

    public static IO<CommandControl> AddRemove(Command<Invoke>.Run add, Command<Invoke>.Run remove, RowScope scope) => Hosted(scope, host => host.AddRemove(add, remove));

    private static IO<CommandControl> Hosted(RowScope scope, Func<CommandHost, IO<Control>> present)
        => from host in CommandHost.Open(scope)
           from control in present(host)
           select new CommandControl(control, host.Refresh);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record CommandHost(RowScope Scope) {

    // --- [REFRESHING]

    private Listeners<Unit> Refreshes { get; } = new();

    public IO<Unit> Refresh => Refreshes.Raise(unit);

    public static IO<CommandHost> Open(RowScope scope)
        => from host in IO.lift(() => new CommandHost(scope))
           from heard in scope.Listen(_ => host.Refresh)
           select host;

    private IO<Unit> Refreshed(IO<Unit> refresh, Seq<RowRule> rules)
        => from shown in refresh
           from heard in Refreshes.Listen(_ => refresh)
           from watched in unless(rules.IsEmpty, Subscriptions.Merged(rules.Bind(rule => rule.Changes(Scope))).Attach(_ => refresh.OnUiThread())).As()
           select unit;

    // --- [PRESSES]

    public IO<IO<Unit>> Press(Command<Invoke> command)
        => command.Switch(
            this,
            run: static (host, run) => host.Press(run).Map(static press => press.Map(unit)),
            choice: static (host, choice) => host.Show(choice.Enabled, [[choice]]),
            menu: static (host, menu) => host.Show(menu.Enabled, menu.Groups));

    public IO<IO<bool>> Press(Command<Invoke>.Run run)
        => Commanded(run).Map(command =>
            from refreshed in Refresh
            let enabled = command.Enabled
            from executed in when(enabled, IO.lift(command.Execute)).As()
            select enabled);

    private IO<IO<Unit>> Show(Option<RowRule> gate, Seq<Seq<Command<Invoke>>> groups)
        => Opened(groups).Map(menu => Scope.Holds(gate).Bind(holds => when(holds, IO.lift(menu.Show)).As()));

    // --- [COMMANDS]

    private IO<Command> Commanded(Command<Invoke>.Run run)
        => Bound(run, run.Marked.IsSome ? new CheckCommand() : new Command());

    private IO<TCommand> Bound<TCommand>(Command<Invoke>.Run run, TCommand command) where TCommand : Command
        => from applied in Applied(run.Appearance, command, run.Invoke.Shortcut.IfNone(Keys.None))
           from allowed in atomIO(value: true)
           let marking = (from mark in run.Marked
                          from check in Optional(command as CheckCommand)
                          select mark.Holds(Scope).Bind(holds => IO.lift(() => { check.Checked = holds; }))).IfNone(IO.pure(unit))
           let updated =
               from holds in Scope.Holds(run.Enabled)
               from enabled in writeIO(allowed, holds)
               from marked in marking
               select holds
           from deliver in run.Invoke.Switch(
               (Host: this, Run: run),
               script: static (at, script) => IO.pure(at.Host.Scope.DocumentIO.Bind(document => Documents.RunScript(document, script.Macro.Text, echo: false, Some(at.Run.Appearance.Text)))),
               effect: static (at, effect) => IO.pure(effect.Run(at.Host.Scope)),
               popup: static (at, popup) => at.Host.Popped(popup).Map(static menu => IO.lift(menu.Show)))
           from execute in IO.lift(() => new AsyncRelayCommand(() => Session.StartAsync(updated.Bind(holds => when(holds, deliver).As()).Finally(updated.Map(unit).OnUiThread())), () => allowed.Value))
           from delegated in Products.Changed(() => command.DelegatedCommand, value => command.DelegatedCommand = value, execute)
           from refreshed in Refreshed(updated.Map(unit) >> IO.lift(execute.NotifyCanExecuteChanged), run.Enabled.ToSeq() + run.Marked.ToSeq())
           select command;

    private IO<Command> Gated(CommandAppearance appearance, Option<RowRule> gate)
        => from command in IO.lift(static () => new Command())
           from applied in Applied(appearance, command, Keys.None)
           from refreshed in Refreshed(Scope.Holds(gate).Bind(holds => IO.lift(() => { command.Enabled = holds; })), gate.ToSeq())
           select command;

    private static IO<Unit> Applied(CommandAppearance appearance, Command command, Keys shortcut)
        => IO.lift(() => {
            (command.ID, command.MenuText, command.ToolBarText, command.ToolTip, command.Shortcut) =
                (appearance.Name, appearance.Text, appearance.Labeled ? appearance.Text : "", LocalText.Of(appearance.Help.IfNone(appearance.Caption)).Local, shortcut);
        });

    private IO<Seq<RadioCommand>> Radios(Command<Invoke>.Choice choice)
        => choice.Members.FoldM(Seq<RadioCommand>(), (made, member) =>
            from radio in IO.lift(() => new RadioCommand { Controller = made.Head.ValueUnsafe() })
            from bound in Bound(member.Within(choice.Enabled), radio)
            select made.Add(bound)).As();

    // --- [MENUS]

    public IO<ContextMenu> Opened(Seq<Seq<Command<Invoke>>> groups)
        => from menu in use(static () => new ContextMenu())
           from filled in Filled(menu.Items, groups)
           from opening in Subscriptions.On<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h).Attach(_ => Refresh)
           select menu;

    private IO<ContextMenu> Popped(Invoke.Popup popup)
        => from menu in use(static () => new ContextMenu())
           from populated in Populated(menu.Items, popup, Subscriptions.On<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h))
           select menu;

    private IO<Unit> Populated(MenuItemCollection items, Invoke.Popup popup, HostEvent<EventArgs> opening)
        => from owned in use(static () => EnvIO.New(token: CancellationToken.None))
           from shown in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from attached in opening.Attach(_ =>
               from groups in popup.Groups(Scope)
               from cleared in Products.Clear(shown).Scoped(owned)
               from filled in Products.Replace(shown, IO.lift(() => new CommandHost(Scope)).Bind(host => host.Filled(items, groups))).Scoped(owned)
               select unit)
           select unit;

    public IO<Unit> Filled(MenuItemCollection items, Seq<Seq<Command<Invoke>>> groups)
        => from placed in groups.TraverseM(cluster =>
            from separator in use(static () => (MenuItem)new SeparatorMenuItem())
            from made in cluster.TraverseM(command => Items(command)).As()
            from added in separator.Cons(made.Flatten()).TraverseM(item => Added(items, item)).As()
            select unit).As()
           from trimmed in IO.lift(items.Trim)
           select unit;

    private static IO<Unit> Added(MenuItemCollection items, MenuItem item)
        => IO.lift(() => items.Add(item)).Bind(_ => Products.Released(() => items.Remove(item)));

    private IO<Seq<MenuItem>> Items(Command<Invoke> command)
        => command.Switch(
            this,
            run: static (host, run) => run.Invoke.SwitchPartially(
                (Host: host, Run: run),
                @default: static (at, _) =>
                    from made in at.Host.Commanded(at.Run)
                    from item in Created(made)
                    from drawn in Drawn(at.Run.Appearance, item)
                    select Seq(item),
                popup: static (at, popup) =>
                    from sub in at.Host.Submenu(at.Run.Appearance, at.Run.Enabled, trimmed: false)
                    from populated in at.Host.Populated(sub.Items, popup, Subscriptions.On<EventArgs>(h => sub.Opening += h, h => sub.Opening -= h))
                    select Seq<MenuItem>(sub)),
            choice: static (host, choice) => host.Radios(choice).Bind(static radios => radios.TraverseM(static radio => Created(radio)).As()),
            menu: static (host, menu) =>
                from sub in host.Submenu(menu.Appearance, menu.Enabled, trimmed: true)
                from filled in host.Filled(sub.Items, menu.Groups)
                select Seq<MenuItem>(sub));

    private IO<SubMenuItem> Submenu(CommandAppearance appearance, Option<RowRule> gate, bool trimmed)
        => from command in Gated(appearance, gate)
           from sub in use(() => new SubMenuItem { Text = command.MenuText, ToolTip = command.ToolTip, Trim = trimmed, Command = command })
           from drawn in Drawn(appearance, sub)
           select sub;

    private static IO<MenuItem> Created(Command command)
        => use(IO.lift(command.CreateMenuItem), static held => IO.lift(() => {
            held.Command = null;
            held.Unbind();
            held.Dispose();
        }));

    private static IO<Unit> Drawn(CommandAppearance appearance, MenuItem item)
        => (from icon in appearance.Drawn
            from button in Optional(item as ButtonMenuItem)
            select Icons.Themed(icon, IconSlot.Small, None, frames => button.Image = frames)).IfNone(IO.pure(unit));

    // --- [BUTTONS]

    public IO<Control> Presented(Command<Invoke> command, IconSlot slot)
        => command.Switch(
            (Host: this, Slot: slot),
            run: static (at, run) =>
                from control in at.Host.Presented(run, at.Slot)
                from alternate in run.Alternate.Traverse(held => at.Host.Opened([[held.Within(run.Enabled)]])).As()
                from menu in alternate.Traverse(opened => Products.Changed(() => control.ContextMenu, value => control.ContextMenu = value, opened)).As()
                select control,
            choice: static (at, choice) =>
                from radios in at.Host.Radios(choice)
                from strip in Segmented(SegmentedSelectionMode.Single, at.Slot, choice.Members.Zip(radios, static (member, radio) => new Segment(radio, member.Appearance.Drawn)))
                select (Control)strip,
            menu: static (at, menu) => menu.Primary.Match(
                Some: primary => at.Host.Split(menu, primary, at.Slot),
                None: () => at.Host.Opened(menu.Groups).Bind(opened => at.Host.Dropped(menu.Appearance, menu.Enabled, opened, at.Slot))));

    public IO<Control> Strip(Seq<Seq<Command<Invoke>>> groups, IconSlot slot)
        => from rows in groups.Filter(static cluster => !cluster.IsEmpty).TraverseM(cluster =>
            from presented in cluster.TraverseM(command => Presented(command, slot)).As()
            from row in Containers.Frame(static () => new RhinoButtonRow { VerticalContentAlignment = VerticalAlignment.Center })
            from filled in IO.lift(() => presented.Iter(control => row.Items.Add(control)))
            select row).As()
           from strip in Containers.Frame(() => new StackLayout([.. rows.Map(static row => (StackLayoutItem)row)]) {
               Orientation = Orientation.Horizontal,
               Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Panel).Width,
               VerticalContentAlignment = VerticalAlignment.Center,
           })
           select (Control)strip;

    public IO<Control> AddRemove(Command<Invoke>.Run add, Command<Invoke>.Run remove)
        => from adding in Commanded(add)
           from removing in Commanded(remove)
           from pair in use(static () => new AddRemoveButton())
           from applied in IO.lift(() => { (pair.AddToolTip, pair.RemoveToolTip) = (adding.ToolTip, removing.ToolTip); })
           from added in Products.Changed(() => pair.AddCommand, value => pair.AddCommand = value, adding)
           from removed in Products.Changed(() => pair.RemoveCommand, value => pair.RemoveCommand = value, removing)
           from enabled in IO.lift(() => { (pair.AddEnabled, pair.RemoveEnabled) = (adding.Enabled, removing.Enabled); })
           select (Control)pair;

    private IO<Control> Presented(Command<Invoke>.Run run, IconSlot slot)
        => run.Invoke.SwitchPartially(
            (Host: this, Run: run, Slot: slot),
            @default: static (at, _) => at.Run.Marked.IsSome ? at.Host.Toggled(at.Run, at.Slot) : at.Host.Pushed(at.Run, at.Slot),
            popup: static (at, popup) => at.Host.Popped(popup).Bind(menu => at.Host.Dropped(at.Run.Appearance, at.Run.Enabled, menu, at.Slot)));

    private IO<Control> Pushed(Command<Invoke>.Run run, IconSlot slot)
        => Commanded(run).Bind(command => run.Appearance.Labeled
            ? from button in use(() => new Button { Text = command.ToolBarText, ToolTip = command.ToolTip })
              from bound in Products.Changed(() => button.Command, value => button.Command = value, command)
              from themed in run.Appearance.Drawn.Traverse(icon => Icons.Themed(icon, slot, button, frames => button.Image = frames)).As()
              select (Control)button
            : from button in use(() => new ImageButton { MaskImageWithBackgroundColorWhenDisabled = true, ToolTip = command.ToolTip })
              from bound in Products.Changed(() => button.Command, value => button.Command = value, command)
              from themed in run.Appearance.Drawn.Traverse(icon => Icons.Themed(icon, slot, button, frames => button.Image = frames)).As()
              select (Control)button);

    private IO<Control> Toggled(Command<Invoke>.Run run, IconSlot slot)
        => from command in Commanded(run)
           from strip in Segmented(SegmentedSelectionMode.Multiple, slot, new Segment(command, run.Appearance.Drawn))
           select (Control)strip;

    private IO<Control> Dropped(CommandAppearance appearance, Option<RowRule> gate, ContextMenu menu, IconSlot slot)
        => from command in Gated(appearance, gate)
           from strip in Segmented(SegmentedSelectionMode.None, slot, new Segment(command, appearance.Drawn) { Menu = menu })
           select (Control)strip;

    private IO<Control> Split(Command<Invoke>.Menu menu, Command<Invoke>.Run primary, IconSlot slot)
        => from opened in Opened(menu.Groups)
           from pressed in Commanded(primary.Within(menu.Enabled))
           from dropped in Gated(menu.Appearance, menu.Enabled)
           from strip in Segmented(primary.Marked.IsSome ? SegmentedSelectionMode.Multiple : SegmentedSelectionMode.None, slot, new Segment(pressed, None), new Segment(dropped, None) { Menu = opened })
           let members = menu.Groups.Flatten().Bind(static held => held.Switch(
               run: static _ => Seq<Command<Invoke>.Run>(), choice: static choice => choice.Members, menu: static _ => Seq<Command<Invoke>.Run>())).Strict()
           let painted =
               from marks in members.TraverseM(member => member.Marked.Traverse(mark => mark.Holds(Scope)).As().Map(holds => Conversions.Present(holds.IfNone(noneValue: false), member.Appearance))).As()
               from frames in (marks.Somes().Head.Bind(static appearance => appearance.Drawn) | primary.Appearance.Drawn).Traverse(art => Icons.Frames(art, slot)).As()
               from shown in IO.lift(() => { strip.Items[0].Image = frames.ValueUnsafe(); })
               select unit
           from themed in HostTheme.Applied(strip, painted)
           from refreshed in Refreshed(painted, members.Choose(static member => member.Marked))
           select (Control)strip;

    // --- [SEGMENTS]

    private static IO<SegmentedButton> Segmented(SegmentedSelectionMode mode, IconSlot slot, params Seq<Segment> segments)
        => from strip in use(() => new SegmentedButton { SelectionMode = mode })
           from placed in segments.TraverseM(segment =>
               from item in use(
                   IO.lift(() => segment.Menu.Map<SegmentedItem>(menu => new MenuSegmentedItem(segment.Command) { CanSelect = false, Menu = menu }).IfNone(() => new ButtonSegmentedItem(segment.Command))),
                   static held => IO.lift(() => {
                       held.Unbind();
                       held.Dispose();
                   }))
               from added in IO.lift(() => strip.Items.Add(item))
               from themed in segment.Icon.Traverse(icon => Icons.Themed(icon, slot, strip, frames => item.Image = frames)).As()
               select unit).As()
           select strip;

    private sealed record Segment(Command Command, Option<IconResource> Icon) {
        public Option<ContextMenu> Menu { get; init; }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CommandRows {

    // --- [DECLARATIONS]

    public static Command<Invoke>.Run Toggle(CommandAppearance appearance, RowRule marked, Func<RowScope, bool, IO<Unit>> write)
        => new(appearance, new Invoke.Effect(scope => marked.Holds(scope).Bind(holds => write(scope, !holds)))) { Marked = marked };

    public static Command<Invoke>.Choice Choices<TValue>(
        CommandAppearance appearance, Func<TValue, RowRule> chosen, Func<RowScope, TValue, IO<Unit>> write, Func<TValue, CommandAppearance> member)
        where TValue : class, ISmartEnum<string, TValue, ValidationError>
        => new(appearance, toSeq(TValue.Items).Map(item =>
            new Command<Invoke>.Run(member(item), new Invoke.Effect(scope => write(scope, item))) { Marked = chosen(item) }));

    public static Command<Invoke>.Run Picked(CommandAppearance appearance, bool marked, Func<RowScope, IO<Unit>> run)
        => new(appearance, new Invoke.Effect(run)) { Marked = new RowRule(_ => IO.pure(marked)) };

    // --- [PRESSES]

    public static IO<IO<Unit>> Press(Command<Invoke> command, RowScope scope)
        => IO.lift(() => new CommandHost(scope)).Bind(host => host.Press(command));

    public static IO<Func<Keys, IO<bool>>> Keyed(Seq<Seq<Command<Invoke>>> groups, RowScope scope)
        => Runs(groups)
            .Choose(static run => run.Invoke.Shortcut.Map(keys => (Keys: keys, Run: run)))
            .TraverseM(held =>
                from host in IO.lift(() => new CommandHost(scope))
                from press in host.Press(held.Run)
                select (held.Keys, Press: press)).As()
            .Map(static pressed => HashMap<Keys, IO<bool>>().TryAddRange(pressed))
            .Map(static keyed => fun((Keys keys) => keyed.Find(keys).IfNone(IO.pure(value: false))));

    public static IO<Unit> Pressed(Func<Keys, IO<bool>> keyed, KeyEventArgs args)
        => keyed(args.KeyData).Bind(handled => IO.lift(() => { args.Handled = handled; }));

    private static Seq<Command<Invoke>.Run> Runs(Seq<Seq<Command<Invoke>>> groups)
        => groups.Flatten().Bind(static command => command.Switch(
            run: static run => Seq(run),
            choice: static choice => choice.Members.Map(member => member.Within(choice.Enabled)),
            menu: static menu => (menu.Primary.ToSeq() + Runs(menu.Groups)).Map(run => run.Within(menu.Enabled))));

    // --- [MENUS]

    public static IO<ContextMenu> Menu(Seq<Seq<Command<Invoke>>> groups, RowScope scope)
        => CommandHost.Open(scope).Bind(host => host.Opened(groups));

    public static IO<IO<Unit>> Fill(MenuItemCollection items, Seq<Seq<Command<Invoke>>> groups, RowScope scope)
        => from host in CommandHost.Open(scope)
           from filled in host.Filled(items, groups)
           select host.Refresh;
}
