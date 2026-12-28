using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.Traversals;
using Rhino;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.PlugIns.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Items added to one of Rhino's own menus, found by its titles from the menu bar down")]
public sealed record MenuExtension(Seq<string> Path, Seq<Seq<CommandItem<Macro>>> Groups) {
    private const string Delimiter = "::";

    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public string Text => string.Join(Delimiter, Path);

    public Fin<Unit> Validate()
        => Fault.Unless(Path.Count > 1 && Path.ForAll(static segment => !string.IsNullOrWhiteSpace(segment) && !segment.Contains(Delimiter, StringComparison.Ordinal)),
            RhinoReason.Invalid, Path);
}

[Description("Line of a menu under the id Rhino updates it by. No item is a separator, and children are a submenu")]
public sealed record MenuEntry<TAction>(Guid Menu, Guid Id, Option<CommandItem<TAction>> Item, Seq<MenuEntry<TAction>> Children = default) where TAction : notnull {
    public bool Exclusive { get; init; }
}

public sealed record CommandMenu<TAction>(
    Seq<Seq<CommandItem<TAction>>> Groups, Func<Option<RhinoDoc>, TAction, IO<Unit>> Dispatch) where TAction : notnull {

    private sealed record Binding(Seq<Condition<Option<RhinoDoc>>> Conditions, Func<Option<RhinoDoc>, bool, IO<Unit>> Refresh);

    private sealed record Rendered(MenuItem Item, Seq<Binding> Bindings);

    [Description("Document its items act on. Without one they follow the document in front")]
    public Option<uint> Document { get; init; }

    internal Seq<MenuEntry<TAction>> Entries => MenuEntry.Projected(Guid.Empty, Groups);

    public IO<ContextMenu> Create
        => Scopes.Owned(
            from entries in Render(Entries)
            from menu in use(() => new ContextMenu(entries.Map(static entry => entry.Item)))
            from watching in Follow(menu, entries.Bind(static entry => entry.Bindings).Strict())
            select menu).Map(static held => held.Value).OnMainThread;

    public IO<Unit> PopUp(Control owner, Option<PointF> at = default)
        => Scopes.Owned(Create).Bind(menu =>
            ((HostEvent.Of<EventArgs>(h => menu.Value.Closed += h, h => menu.Value.Closed -= h)
                + HostEvent.Of<EventArgs>(h => owner.UnLoad += h, h => owner.UnLoad -= h))
                .Within(_ => menu.Release, Delivery.Posted).Scoped(Some(menu.Scope))
             >> IO.lift(() => menu.Value.Show(owner, at.IfNone(() => owner.PointFromScreen(Mouse.Position)))))
            | @catch(error => IO.fail<Unit>(error).Ensuring(menu.Release))).OnMainThread;

    [Description("Opens the menu at the pointer, over the views of a document its items then act on")]
    public IO<Unit> PopUp(RhinoDoc doc)
        => Calls.Of(() => RhinoEtoApp.MainWindowForDocument(doc)).Bind(window => (this with { Document = Some(doc.RuntimeSerialNumber) }).PopUp(window)).OnMainThread;

    public IO<Unit> Attach(Control owner)
        => (from menu in Create
            from attached in CommandMenu.Attached(owner).Held(Some(menu))
            select unit).OnMainThread;

    // --- [CONTEXT]

    internal IO<(Option<RhinoDoc> Document, bool Available)> Context
        => Document.Match<IO<(Option<RhinoDoc> Document, bool Available)>>(
            Some: static serial => IO.lift(() => Live(serial)).OnMainThread.Map(static live => (live, live.IsSome)),
            None: static () => CommandMenu.ActiveDocument.Map(static live => (live, true)));

    private static Option<RhinoDoc> Live(uint serial) => RhinoDoc.Live(serial).Filter(CommandMenu.Available);

    private IO<Unit> Follow(ContextMenu menu, Seq<Binding> bindings)
        => from scope in IO.env
           let watcher = Ref(Option<Owned<Unit>>.None)
           let rules = bindings.Bind(static binding => binding.Conditions).Distinct().Strict()
           let documents = Document.Match(
               Some: static serial => DocumentEvents.Closing.WithHeadless().Choose(e => Conversions.Present(e.DocumentSerialNumber == serial, unit)),
               None: static () => DocumentEvents.Closing.WithHeadless().Signal() + DocumentEvents.Activated.Signal())
           let refresh = Context.Bind(state => bindings.IterM(binding => binding.Refresh(state.Document, state.Available)))
           let follow = Context.Bind(state =>
               Scopes.Replace(watcher, state.Available && !rules.IsEmpty
                       ? Monoid.combine(rules.Map(rule => rule.Changed(state.Document))).PerTurn().Within(_ => refresh, Delivery.Posted)
                       : unitIO)
                   .Scoped(Some(scope))
               >> bindings.IterM(binding => binding.Refresh(state.Document, state.Available)))
           from first in follow
           from opened in HostEvent.Of<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h).Within(_ => follow)
           from changed in documents.PerTurn().Within(_ => follow, Delivery.Posted)
           select unit;

    // --- [PROJECTION]

    private IO<Seq<Rendered>> Render(Seq<MenuEntry<TAction>> entries)
        => from built in entries.MapM(Render)
           from linked in toSeq(built.Map(static entry => entry.Item).Segment(static item => item is SeparatorMenuItem))
               .Map(static run => toSeq(run.OfType<RadioMenuItem>()).Strict())
               .Bind(static radios => radios.Tail.Map(radio => (Radio: radio, Head: radios[0])))
               .IterM(static held => IO.lift(() => ignore(held.Radio.Controller = held.Head)))
           select built.Strict();

    private IO<Rendered> Render(MenuEntry<TAction> entry)
        => entry.Item.Match(
            Some: item => entry.Children.IsEmpty ? Line(item, entry.Exclusive) : Submenu(item, entry.Children),
            None: static () => use(static () => new SeparatorMenuItem()).Map(static item => new Rendered(item, [])));

    private IO<Rendered> Line(CommandItem<TAction> item, bool exclusive)
        => from made in use<MenuItem>(() => (item.Marked.IsSome, exclusive) switch {
            (true, true) => new RadioMenuItem(),
            (true, false) => new CheckMenuItem(),
            (false, _) => new ButtonMenuItem(),
        })
           from decorated in Decorated(made, item.Presentation)
           from activated in HostEvent.Of<EventArgs>(handler => made.Click += handler, handler => made.Click -= handler).Within(_ => Activate(item))
           select new Rendered(made, [new(item.Enabled.ToSeq() + item.Marked.ToSeq(), (doc, live) => State(made, live ? item.Read(doc) : Disabled))]);

    private IO<Rendered> Submenu(CommandItem<TAction> item, Seq<MenuEntry<TAction>> entries)
        => from children in Render(entries)
           from made in use(static () => new ButtonMenuItem())
           from decorated in Decorated(made, item.Presentation)
           from added in IO.lift(() => made.Items.AddRange(children.Map(static child => child.Item)))
           let binding = new Binding(item.Enabled.ToSeq(), (doc, live) => State(made,
               live ? Condition.Applies(item.Enabled, doc).Map(static allowed => (allowed, Option<bool>.None)) : Disabled))
           select new Rendered(made, binding.Cons(children.Bind(static child => child.Bindings)));

    private IO<Unit> Activate(CommandItem<TAction> item)
        => Context.Bind(state => {
            Option<uint> serial = state.Document.Map(static doc => doc.RuntimeSerialNumber);
            IO<Unit> work = IO.lift(() => serial.Bind(Live)).Bind(doc =>
                when(serial.IsNone || doc.IsSome, when(Condition.Applies(item.Enabled, doc), item.Action.Traverse(action => unitIO.Bind(_ => Dispatch(doc, action))).As().Map(unit))
                    .As()).As()).OnMainThread;
            return when(state.Available, MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(work, item.Presentation.Name))))).As();
        });

    private static IO<(bool Enabled, Option<bool> Marked)> Disabled => IO.pure((false, Option<bool>.None));

    private static IO<Unit> State(MenuItem item, IO<(bool Enabled, Option<bool> Marked)> read)
        => from state in read | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, item.Text)).Bind(_ => Disabled))
           from enabled in IO.lift(() => ignore(item.Enabled = state.Enabled))
           from check in item switch {
               RadioMenuItem radio => IO.lift(() => ignore(radio.Checked = state.Marked.Exists(static shown => shown))),
               CheckMenuItem checkbox => IO.lift(() => ignore(checkbox.Checked = state.Marked.Exists(static shown => shown))),
               _ => unitIO,
           }
           select unit;

    private static IO<Unit> Decorated(MenuItem item, CommandPresentation presentation)
        => IO.lift(() => ignore(item.Text = presentation.Text))
            .Bind(_ => presentation.Tooltip(static english => LocalText.Of(english).Local).Traverse(text => IO.lift(() => ignore(item.ToolTip = text))).As())
            .Bind(_ => item switch {
                ButtonMenuItem button => presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.DropDownItem, None, frames => button.Image = frames)).As().Map(unit),
                _ => unitIO,
            });
}

internal sealed record MenuRows<TState>(StateSource<TState> Source, TState State) : CommandReader<TState, CommandItem<IO<Unit>>> where TState : notnull {
    private sealed record Fields(MenuRows<TState> Owner) : FieldReader<TState, Option<CommandItem<IO<Unit>>>> {
        public override Option<CommandItem<IO<Unit>>> Read<T>(Field<TState, T> field) {
            (StateSource<TState> source, TState now) = (Owner.Source, Owner.State);
            Property<TState, T> member = field.Member;
            Domain<T> domain = member.Domain(now);
            return member.Write.Bind(Option<CommandItem<IO<Unit>>> (_) => (PromptOptions.Offered(domain).Strict(), domain) switch {
                ([var cleared, var set], _) when typeof(T) == typeof(bool) => new CommandItem<IO<Unit>>(Presented(field), source.Read.Bind(targets => Written(targets.Exists(Is(set)) ? cleared : set))) { Marked = Owner.Holds(Is(set)) },
                ( { IsEmpty: false } items, _) => new CommandItem<IO<Unit>>(Presented(field)) {
                    Exclusive = true,
                    Groups = [items.Map(item => new CommandItem<IO<Unit>>(field.Face(now, item).Name, Written(item)) { Marked = Owner.Holds(Is(item)) })],
                },
                (_, Domain<T>.Measured or Domain<T>.Text or Domain<T>.File) => new CommandItem<IO<Unit>>(Presented(field), new DocumentSource.Modeless().Use(doc =>
                    (MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> Prompt.Of(member.Name, new ValueRequest<T>(domain) { Default = member.Read(now) }).Ask(doc).OnMainThread)
                        .Bind(value => Written(value)))),
                (_, Domain<T>.Any or Domain<T>.Offered) => None,
            });

            Func<TState, bool> Is(T value) => state => member.Read(state).Exists(held => EqualityComparer<T>.Default.Equals(held, value));

            IO<Unit> Written(T value)
                => source.Write(new Commit<TState>(member.Written(now, value).Map(next => member.Said(next, new QuantityFormat(LocalText.Culture))).IfFail(member.Name), state => member.Written(state, value)));
        }

        public override Option<CommandItem<IO<Unit>>> Read<T>(Items<TState, T> items) => None;
    }

    internal Seq<Seq<CommandItem<IO<Unit>>>> Groups(Seq<Row<TState>> rows) {
        Seq<Row<TState>> shown = rows.Filter(row => row.Shown(State)).Strict();
        return shown.Filter(static row => !Parts(row)).Choose(row => Line(row)).Cons(shown.Filter(Parts).Bind(group => Groups(group.Children)));

        static bool Parts(Row<TState> row) => row is Group<TState> { Name.IsNone: true };
    }

    private Option<CommandItem<IO<Unit>>> Line(Row<TState> row)
        => row switch {
            Group<TState> group => new CommandItem<IO<Unit>>(Presented(group)) { Groups = Groups(group.Rows) },
            Command<TState> command => command.Read(this) with { Enabled = Holds(state => command.Ready(state).IsSucc) },
            Field<TState> field => field.Read(new Fields(this)),
            Display<TState> => None,
        };

    // --- [COMMANDS]

    public override CommandItem<IO<Unit>> Read(Command<TState>.Change change) => new(Presented(change), Source.Write(new Commit<TState>(Named(change), change.Apply)));

    public override CommandItem<IO<Unit>> Read(Command<TState>.Run effect)
        => new(Presented(effect), Source.Read.Bind(targets => IO.lift(Conversions.Required(targets.Head, subject: Named(effect)).Bind(effect.Effect)).Flatten()));

    public override CommandItem<IO<Unit>> Read<T>(Command<TState>.Choose<T> offer)
        => new(Presented(offer)) {
            Groups = [offer.Offered(State).Map(item => new CommandItem<IO<Unit>>(offer.Face(State, item).Name, Source.Write(new Commit<TState>(Named(offer), state => offer.Apply(state, item)))))],
        };

    private static string Named(Row<TState> row) => row.Name.IfNone(typeof(TState).Name);

    private static CommandPresentation Presented(Row<TState> row) => new(Named(row)) { Help = row.Help };

    private Condition<Option<RhinoDoc>> Holds(Func<TState, bool> rule)
        => new(_ => Source.Read.Map(targets => targets.Exists(rule))) { Changed = _ => HostEvent.Of(Source.Changed) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MenuEntry {
    public static Seq<MenuEntry<Macro>> Of(Guid file, MenuExtension extension)
        => Walked(RuiFile.ExtensionsId(file), extension.Groups, extension.Platforms, None, extension.Text, nests: false);

    public static Seq<MenuEntry<Macro>> Of(Guid file, CommandItem<Macro> menu)
        => Walked(RuiFile.MenuId(file, menu), Opened(menu), menu.Presentation.Platforms, menu.Enabled, "menu_item", nests: false);

    internal static Seq<MenuEntry<TAction>> Projected<TAction>(Guid menu, Seq<Seq<CommandItem<TAction>>> groups) where TAction : notnull
        => Shown(Walked(menu, groups, HostPlatforms.All, None, "command", nests: true));

    private static Seq<Seq<CommandItem<TAction>>> Opened<TAction>(CommandItem<TAction> item) where TAction : notnull
        => item.Action.IsSome || item.Alternate.IsSome ? Seq(item with { Groups = [], Exclusive = false, Enabled = None }).Cons(item.Groups) : item.Groups;

    private static Seq<MenuEntry<TAction>> Walked<TAction>(Guid menu, Seq<Seq<CommandItem<TAction>>> groups, HostPlatforms platforms,
        Option<Condition<Option<RhinoDoc>>> enabled, string scope, bool nests, bool exclusive = false) where TAction : notnull {
        return groups.Map(group => group.Choose(item => Narrowed(item, platforms, enabled)).Bind(item => Placed(item, exclusive)))
            .Filter(static group => !group.IsEmpty)
            .Intersperse(Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id => [new MenuEntry<TAction>(menu, id, None)]))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)))
            .Flatten()
            .Strict();

        Seq<Func<Guid, Seq<MenuEntry<TAction>>>> Placed(CommandItem<TAction> item, bool radio)
            => item switch {
                { Groups.IsEmpty: true } => [id => Clicks(menu, id, item, radio)],
                { Exclusive: true } when !nests => Opened(item).Flatten().Choose(member => Narrowed(member, item.Presentation.Platforms, item.Enabled)).Bind(member => Placed(member, radio: true)),
                _ => [id => Walked(id, Opened(item), item.Presentation.Platforms, item.Enabled, "menu_item", nests, item.Exclusive) switch {
                    { IsEmpty: true } => [],
                    var children => [new MenuEntry<TAction>(menu, id, item, children)],
                }],
            };
    }

    private static Option<CommandItem<TAction>> Narrowed<TAction>(CommandItem<TAction> item, HostPlatforms platforms, Option<Condition<Option<RhinoDoc>>> enabled) where TAction : notnull
        => item.Presentation.Platforms.Within(platforms).Map(within => item with {
            Presentation = item.Presentation with { Platforms = within },
            Enabled = Condition.Within(item.Enabled, enabled),
            Alternate = item.Alternate.Bind(press => Narrowed(press, within, enabled)),
        });

    private static Seq<MenuEntry<TAction>> Clicks<TAction>(Guid menu, Guid id, CommandItem<TAction> item, bool radio) where TAction : notnull
        => [
            .. Conversions.Present(item.Action.IsSome, new MenuEntry<TAction>(menu, id, item) { Exclusive = radio }).ToSeq(),
            .. item.Alternate.Filter(static press => press.Action.IsSome).Map(press => new MenuEntry<TAction>(menu, RuiFile.ItemId(id, "alternate", 0),
                string.Equals(press.Presentation.Caption, item.Presentation.Caption, StringComparison.Ordinal)
                    ? press with { Presentation = press.Presentation with { Caption = press.Presentation.Help.IfNone(press.Presentation.Caption) } } : press)).ToSeq(),
        ];

    private static Seq<MenuEntry<TAction>> Shown<TAction>(Seq<MenuEntry<TAction>> entries) where TAction : notnull
        => toSeq(entries.Segment(static entry => entry.Item.IsNone))
            .Map(static run => (Gap: toSeq(run).Filter(static entry => entry.Item.IsNone), Rows: toSeq(run).Choose(Shown).Strict()))
            .Filter(static run => !run.Rows.IsEmpty)
            .Map(static (run, index) => index is 0 ? run.Rows : run.Gap + run.Rows)
            .Flatten()
            .Strict();

    private static Option<MenuEntry<TAction>> Shown<TAction>(MenuEntry<TAction> entry) where TAction : notnull
        => entry.Item.Filter(static item => item.Presentation.Platforms.IsCurrent).Bind(_ => (entry.Children.IsEmpty, Shown(entry.Children)) switch {
            (true, _) => Some(entry),
            (false, { IsEmpty: false } children) => Some(entry with { Children = children }),
            (false, _) => None,
        });
}

public static class CommandMenu {
    private static readonly ConditionalWeakTable<Control, Preference<Option<ContextMenu>>> s_attachments = [];

    internal static bool Available(RhinoDoc doc) => !doc.IsClosing && !doc.IsHeadless;

    internal static IO<Option<RhinoDoc>> ActiveDocument { get; } = IO.lift(static () => Optional(RhinoDoc.ActiveDoc).Filter(Available)).OnMainThread;

    internal static Preference<Option<ContextMenu>> Attached(Control owner)
        => s_attachments.GetValue(owner, static control => Preference.Of(
            IO.lift(() => Optional(control.ContextMenu)).OnMainThread,
            menu => IO.lift(() => ignore(control.ContextMenu = menu.ValueUnsafe())).OnMainThread));

    [Description("Menu of what a panel, a prompt or a page shows, as its state is now. A switch is checked, a choice is a submenu of radio items, a command runs, and the command line asks for a typed value")]
    public static IO<CommandMenu<IO<Unit>>> Of<TState>(StateSource<TState> source, params Seq<Row<TState>> rows) where TState : notnull
        => source.Read.Map(targets => new CommandMenu<IO<Unit>>(targets.Head.Map(state => new MenuRows<TState>(source, state).Groups(rows)).IfNone([]), static (_, run) => run));

    public static CommandMenu<Macro> Of(params Seq<Seq<CommandItem<Macro>>> groups)
        => new(groups, static (doc, macro) => doc.Traverse(open => macro.Run(open, fromMenu: true)).As().Map(unit));
}
