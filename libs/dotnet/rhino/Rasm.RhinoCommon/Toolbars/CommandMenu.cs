using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandMenu<TAction>(
    Seq<Seq<CommandItem<TAction>>> Groups, Func<Option<RhinoDoc>, TAction, IO<Unit>> Dispatch) where TAction : notnull {

    private sealed record Binding(Seq<Condition<Option<RhinoDoc>>> Conditions, Func<Option<RhinoDoc>, bool, IO<Unit>> Refresh);

    private sealed record Rendered(MenuItem Item, Seq<Binding> Bindings);

    // --- [LIFETIME]

    public IO<Option<RhinoDoc>> Document { get; init; } = IO.lift(static () => Optional(RhinoDoc.ActiveDoc).Filter(static doc => !doc.IsClosing && !doc.IsHeadless));
    public Option<uint> CapturedDocument { get; init; }
    internal Seq<MenuEntry<TAction>> Entries => MenuEntry.Projected(Guid.Empty, Groups, "command", includeLinks: true, nestChoices: true);

    public IO<ContextMenu> Create
        => Scopes.Owned(
            from entries in Render(Entries)
            from menu in use(() => new ContextMenu(entries.Map(static entry => entry.Item)))
            from watching in Follow(menu, entries.Bind(static entry => entry.Bindings).Strict())
            select menu).Map(static held => held.Value).OnMainThread;

    public IO<Unit> PopUp(Control owner, Option<Eto.Drawing.PointF> at = default)
        => Scopes.Owned(Create).Bind(menu =>
            ((HostEvent.Of<EventArgs>(h => menu.Value.Closed += h, h => menu.Value.Closed -= h)
                + HostEvent.Of<EventArgs>(h => owner.UnLoad += h, h => owner.UnLoad -= h))
                .Within(_ => menu.Release, Delivery.Posted).Scoped(Some(menu.Scope))
             >> IO.lift(() => menu.Value.Show(owner, at.ToNullable())))
            | @catch(error => IO.fail<Unit>(error).Ensuring(menu.Release))).OnMainThread;

    public IO<Unit> Attach(Control owner)
        => (from menu in Create
            from attached in CommandMenu.Attached(owner).Held(Some(menu))
            select unit).OnMainThread;

    // --- [CONTEXT]

    private IO<(Option<RhinoDoc> Document, bool Available)> Context
        => CapturedDocument.Match(
            Some: static serial => IO.lift(() => Live(serial)).Map(static found => (found, found.IsSome)),
            None: () => Document.Map(static found => {
                Option<RhinoDoc> live = found.Filter(static doc => !doc.IsClosing && !doc.IsHeadless);
                return (live, found.IsNone || live.IsSome);
            }));

    private static Option<RhinoDoc> Live(uint serial)
        => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static doc => !doc.IsClosing && !doc.IsHeadless);

    private IO<Unit> Follow(ContextMenu menu, Seq<Binding> bindings)
        => from scope in IO.env
           let watcher = Ref(Option<Owned<Unit>>.None)
           let rules = bindings.Bind(static binding => binding.Conditions).Distinct().Strict()
           let documents = CapturedDocument.Match(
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
        => entry switch {
            MenuEntry<TAction>.Separator => use(static () => new SeparatorMenuItem()).Map(static item => new Rendered(item, [])),
            MenuEntry<TAction>.Item item =>
                from made in use<MenuItem>(() =>
                (item.Run.Marked.IsSome, item.Mark == MenuMark.Radio) switch {
                    (true, true) => new RadioMenuItem(),
                    (true, false) => new CheckMenuItem(),
                    (false, _) => new ButtonMenuItem(),
                })
                from decorated in Decorated(made, item.Run.Presentation)
                from activated in HostEvent.Of<EventArgs>(handler => made.Click += handler, handler => made.Click -= handler).Within(_ =>
                    Context.Bind(state => when(state.Available,
                        MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(DispatchLive(item.Run, state.Document), item.Run.Presentation.Name))))).As()))
                select new Rendered(made, [new(item.Run.Enabled.ToSeq() + item.Run.Marked.ToSeq(),
               (doc, live) => State(made, live ? item.Run.Read(doc) : Disabled))]),
            MenuEntry<TAction>.Submenu submenu => SubmenuItem(submenu),
        };

    private IO<Unit> DispatchLive(CommandItem<TAction>.Run run, Option<RhinoDoc> prior)
        => IO.lift(() => prior.Map(static doc => doc.RuntimeSerialNumber).Bind(Live)).Bind(doc =>
            when(prior.IsNone || doc.IsSome,
                when(Condition.Applies(run.Enabled, doc), unitIO.Bind(_ => Dispatch(doc, run.Action))).As()).As()).OnMainThread;

    private IO<Rendered> SubmenuItem(MenuEntry<TAction>.Submenu submenu)
        => from children in Render(submenu.Children)
           from item in use(static () => new ButtonMenuItem())
           from decorated in Decorated(item, submenu.Menu.Presentation)
           from added in IO.lift(() => item.Items.AddRange(children.Map(static child => child.Item)))
           let enabled = submenu.Menu.Enabled
           let binding = new Binding(enabled.ToSeq(), (doc, live) => State(item,
               live ? Condition.Applies(enabled, doc).Map(static allowed => (allowed, Option<bool>.None)) : Disabled))
           select new Rendered(item, binding.Cons(children.Bind(static child => child.Bindings)));

    private static IO<(bool Enabled, Option<bool> Marked)> Disabled => IO.pure((false, Option<bool>.None));

    private static IO<Unit> State(MenuItem item, IO<(bool Enabled, Option<bool> Marked)> read)
        => from state in read | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error, item.Text)).Bind(_ => Disabled))
           from enabled in IO.lift(() => ignore(item.Enabled = state.Enabled))
           from check in item switch {
               RadioMenuItem radio => IO.lift(() => ignore(radio.Checked = state.Marked.Exists(static shown => shown))),
               CheckMenuItem checkbox => IO.lift(() => ignore(checkbox.Checked = state.Marked.Exists(static shown => shown))),
               _ => unitIO,
           }
           select unit;

    private static IO<Unit> Decorated(MenuItem item, CommandPresentation presentation)
        => IO.lift(() => ignore(item.Text = presentation.Text))
            .Bind(_ => presentation.Help.Traverse(help => IO.lift(() => ignore(item.ToolTip = LocalText.Of(help).Local))).As())
            .Bind(_ => item switch {
                ButtonMenuItem button => presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.DropDownItem, None, frames => button.Image = frames)).As().Map(unit),
                _ => unitIO,
            });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CommandMenu {
    private static readonly ConditionalWeakTable<Control, Preference<Option<ContextMenu>>> s_attachments = [];

    internal static Preference<Option<ContextMenu>> Attached(Control owner)
        => s_attachments.GetValue(owner, static control => Preference.Of(
            IO.lift(() => Optional(control.ContextMenu)).OnMainThread,
            menu => IO.lift(() => ignore(control.ContextMenu = menu.ValueUnsafe())).OnMainThread));

    public static CommandMenu<Macro> For(RhinoDoc document, Seq<Seq<CommandItem<Macro>>> groups)
        => For(document, groups, static (doc, macro) => (macro with { FromMenu = true }).Run(doc));

    public static CommandMenu<TAction> For<TAction>(
        RhinoDoc document, Seq<Seq<CommandItem<TAction>>> groups, Func<RhinoDoc, TAction, IO<Unit>> dispatch) where TAction : notnull {
        uint serial = document.RuntimeSerialNumber;
        return new(groups, (doc, action) => doc.Match(
            Some: current => dispatch(current, action),
            None: static () => unitIO)) {
            CapturedDocument = Some(serial),
            Document = IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static doc => !doc.IsClosing && !doc.IsHeadless)),
        };
    }
}
