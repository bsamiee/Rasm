using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandMenu<TAction>(
    Seq<Seq<CommandItem<TAction>>> Groups, Func<Option<RhinoDoc>, TAction, IO<Unit>> Dispatch) where TAction : notnull {

    private sealed record Binding(Seq<Condition<Option<RhinoDoc>>> Conditions, Func<Option<RhinoDoc>, bool, IO<Unit>> Refresh);

    private sealed record Rendered(MenuItem Item, Seq<Binding> Bindings);

    // --- [LIFETIME]

    public IO<Option<RhinoDoc>> Document { get; init; } = IO.lift(static () => Optional(RhinoDoc.ActiveDoc).Filter(static doc => !doc.IsClosing && !doc.IsHeadless));
    public Option<uint> CapturedDocument { get; init; }

    public IO<ContextMenu> Create
        => (from entries in Render(MenuEntry.Projected(Guid.Empty, Groups, "command", includeLinks: true, nestChoices: true))
            from menu in use(() => new ContextMenu(entries.Map(static entry => entry.Item)))
            from watching in Follow(menu, entries.Bind(static entry => entry.Bindings).Strict())
            select menu).BracketFail().OnMainThread;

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
               Some: static serial => DocumentEvents.Closing.Choose(e => Conversions.Present(e.DocumentSerialNumber == serial, unit)),
               None: static () => DocumentEvents.Closing.Signal() + DocumentEvents.Activated.Signal())
           let refresh = Context.Bind(state => bindings.IterM(binding => binding.Refresh(state.Document, state.Available)))
           let follow = Context.Bind(state =>
               Scopes.Replace(watcher, state.Available
                       ? Monoid.combine(rules.Map(rule => rule.Changed(state.Document))).PerTurn().Within(_ => refresh)
                       : unitIO)
                   .Scoped(Some(scope))
               >> bindings.IterM(binding => binding.Refresh(state.Document, state.Available)))
           from first in follow
           from opened in HostEvent.Of<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h).Within(_ => follow)
           from changed in documents.PerTurn().Within(_ => follow)
           select unit;

    // --- [PROJECTION]

    private IO<Seq<Rendered>> Render(Seq<MenuEntry<TAction>> entries)
        => from built in entries.MapM(RenderEntry)
           from linked in LinkRadios(built.Map(static entry => entry.Item))
           select built.Strict();

    private IO<Rendered> RenderEntry(MenuEntry<TAction> entry)
        => entry switch {
            MenuEntry<TAction>.Separator => use(static () => new SeparatorMenuItem()).Map(static item => new Rendered(item, [])),
            MenuEntry<TAction>.Item item => ActionItem(item.Run, ReferenceEquals(item.Mark, MenuMark.Radio)),
            MenuEntry<TAction>.Submenu submenu => SubmenuItem(submenu),
        };

    private IO<Rendered> SubmenuItem(MenuEntry<TAction>.Submenu submenu)
        => from children in Render(submenu.Children)
           from item in use(static () => new ButtonMenuItem())
           from decorated in Decorated(item, submenu.Menu.Presentation)
           from added in IO.lift(() => item.Items.AddRange(children.Map(static child => child.Item)))
           let enabled = submenu.Menu.Enabled
           let binding = new Binding(enabled.ToSeq(), (doc, live) => State(item,
               live ? Condition.Applies(enabled, doc).Map(static allowed => (allowed, Option<bool>.None)) : Disabled))
           select new Rendered(item, binding.Cons(children.Bind(static child => child.Bindings)));

    private IO<Rendered> ActionItem(CommandItem<TAction>.Run run, bool radio)
        => from item in use<MenuItem>(() => (run.Marked.IsSome, radio) switch {
               (true, true) => new RadioMenuItem(),
               (true, false) => new CheckMenuItem(),
               (false, _) => new ButtonMenuItem(),
           })
           from decorated in Decorated(item, run.Presentation)
           from activated in HostEvent.Of<EventArgs>(h => item.Click += h, h => item.Click -= h).Within(_ => Activated(run))
           select new Rendered(item, [new(run.Enabled.ToSeq() + run.Marked.ToSeq(),
               (doc, live) => State(item, live ? run.Read(doc) : Disabled))]);

    private IO<Unit> Activated(CommandItem<TAction>.Run run)
        => Context.Bind(state => when(state.Available,
            MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(
                IO.lift(() => state.Document.Bind(doc => Live(doc.RuntimeSerialNumber))).Bind(current =>
                    when(state.Document.IsNone || current.IsSome,
                        Condition.Applies(run.Enabled, current)
                            .Bind(allowed => when(allowed, unitIO.Bind(_ => Dispatch(current, run.Action))).As())).As())
                    .OnMainThread, run.Presentation.Name))))).As());

    private static IO<(bool Enabled, Option<bool> Marked)> Disabled => IO.pure((false, Option<bool>.None));

    private static IO<Unit> State(MenuItem item, IO<(bool Enabled, Option<bool> Marked)> read)
        => (read | @catch(error => IO.lift(() => Session.Failed(error, item.Text)) >> Disabled))
            .Bind(state => IO.lift(() => {
                item.Enabled = state.Enabled;
                bool marked = state.Marked.IfNone(value: false);
                ignore(item switch {
                    RadioMenuItem radio => radio.Checked = marked,
                    CheckMenuItem check => check.Checked = marked,
                    _ => marked,
                });
            }));

    private static IO<Unit> LinkRadios(Seq<MenuItem> items)
        => IO.lift(() => {
            ignore(items.Fold(Option<RadioMenuItem>.None, static (controller, item) => item switch {
                SeparatorMenuItem => None,
                RadioMenuItem radio => controller.Match(
                    Some: head => ignore(radio.Controller = head).Return(Some(head)),
                    None: () => Some(radio)),
                _ => controller,
            }));
        });

    private static IO<Unit> Decorated(MenuItem item, Presentation presentation)
        => IO.lift(() => {
                item.Text = presentation.Text;
                presentation.Help.Iter(help => item.ToolTip = LocalText.Of(help).Local);
            }) >> (item is ButtonMenuItem button
                ? presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.DropDownItem, None, frames => button.Image = frames)).As().Map(unit)
                : unitIO);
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
