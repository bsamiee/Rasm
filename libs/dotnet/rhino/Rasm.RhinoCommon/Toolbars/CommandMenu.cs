using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandMenu<TAction>(
    Seq<Seq<CommandItem<TAction>>> Groups, Func<Option<RhinoDoc>, TAction, IO<Unit>> Dispatch) where TAction : notnull {

    // --- [LIFETIME]

    public IO<Option<RhinoDoc>> Document { get; init; } = IO.lift(static () => Optional(RhinoDoc.ActiveDoc));

    public IO<ContextMenu> Create
        => Items(Groups, None).Bind(static items => use(() => new ContextMenu(items))).OnMainThread;

    public IO<Unit> PopUp(Control owner, Option<Eto.Drawing.PointF> at = default)
        => (from menu in Scopes.Owned(Create)
            from closed in (HostEvent.Of<EventArgs>(h => menu.Value.Closed += h, h => menu.Value.Closed -= h)
                    + HostEvent.Of<EventArgs>(h => owner.UnLoad += h, h => owner.UnLoad -= h))
                .Within(_ => menu.Release, Delivery.Posted).Scoped(menu.Scope)
            from shown in IO.lift(() => menu.Value.Show(owner, at.ToNullable()))
                .Catch(error => IO.fail<Unit>(error).Ensuring(menu.Release))
            select unit).OnMainThread;

    public IO<Unit> Attach(Control owner)
        => (from menu in Create
            from attached in CommandMenu.Attached(owner).Held(Some(menu))
            select unit).OnMainThread;

    // --- [GROUPS]

    private IO<Seq<MenuItem>> Items(Seq<Seq<CommandItem<TAction>>> groups, Option<Condition<Option<RhinoDoc>>> parent)
        => from realized in groups.MapM(entries => entries
               .Filter(static item => item.Presentation.Platforms.IsCurrent)
               .MapM(item => Items(item, parent)).Map(static items => items.Flatten().Strict()))
           from joined in realized.Filter(static entries => !entries.IsEmpty).Map((entries, index) => index == 0
               ? IO.pure(entries)
               : use<MenuItem>(static () => new SeparatorMenuItem()).Map(separator => separator.Cons(entries))).MapM(identity)
           select joined.Flatten().Strict();

    private IO<Seq<MenuItem>> Items(CommandItem<TAction> item, Option<Condition<Option<RhinoDoc>>> parent)
        => item switch {
            CommandItem<TAction>.Run run => Presses(run.Within(parent)),
            CommandItem<TAction>.Choice choice => Choices(choice, parent)
                .Bind(members => Nested(choice.Presentation, Condition.Within(choice.Enabled, parent), members)),
            CommandItem<TAction>.Menu menu => Submenu(menu, Condition.Within(menu.Enabled, parent)),
            CommandItem<TAction>.Link link => Items([MenuEntry.Leading(link.Primary, link.Alternate)], Condition.Within(link.Enabled, parent)),
        };

    private IO<Seq<MenuItem>> Submenu(CommandItem<TAction>.Menu menu, Option<Condition<Option<RhinoDoc>>> enabled)
        => Items(MenuEntry.Groups(menu), enabled).Bind(items => Nested(menu.Presentation, enabled, items));

    private IO<Seq<MenuItem>> Nested(Presentation presentation, Option<Condition<Option<RhinoDoc>>> enabled, Seq<MenuItem> items)
        => items.IsEmpty ? IO.pure(Seq<MenuItem>())
            : (from item in Button(presentation)
               let validate = enabled.Map(condition => Document.Bind(condition.Holds).Bind(held => IO.lift(() => ignore(item.Enabled = held))))
               from added in IO.lift(() => item.Items.AddRange(items))
               from first in validate.Traverse(identity).As()
               from follows in validate.Traverse(refresh => HostEvent.Of<EventArgs>(h => item.Validate += h, h => item.Validate -= h).Within(_ => refresh)).As()
               select Seq<MenuItem>(item));

    // --- [ACTIONS]

    private IO<Seq<MenuItem>> Choices(CommandItem<TAction>.Choice choice, Option<Condition<Option<RhinoDoc>>> parent)
        => from presses in choice.Runs.Filter(static run => run.Presentation.Platforms.IsCurrent)
               .MapM(run => Presses(run.Within(parent), radio: true))
           let items = presses.Flatten().Strict()
           let radios = toSeq(items.OfType<RadioMenuItem>()).Strict()
           from linked in radios.Head.Traverse(controller => IO.lift(() => radios.Skip(1).Iter(item => item.Controller = controller))).As()
           select items;

    private IO<Seq<MenuItem>> Presses(CommandItem<TAction>.Run run, bool radio = false)
        => from primary in Pressed(run, radio)
           from alternate in run.Alternate.Filter(static press => press.Presentation.Platforms.IsCurrent)
               .Traverse(press => Pressed(run.NamedAlternate(press), radio: false)).As()
           select primary.Cons(alternate.ToSeq());

    private IO<MenuItem> Pressed(CommandItem<TAction>.Run run, bool radio)
        => from command in use(() => new Eto.Forms.Command())
           from made in (run.Marked.IsSome, radio) switch {
               (true, true) => use<MenuItem>(() => new RadioMenuItem { Text = run.Presentation.Text, Command = command }),
               (true, false) => use<MenuItem>(() => new CheckMenuItem { Text = run.Presentation.Text, Command = command }),
               (false, _) => Button(run.Presentation, Some(command)).Map(static MenuItem (item) => item),
           }
           let read = Document.Bind(document => run.Read(document).Map(state => (Document: document, state.Enabled, state.Marked)))
           let validate = read.Bind(state => IO.lift(() => {
               command.Enabled = state.Enabled;
               state.Marked.Iter(held => {
                   ignore(made switch {
                       RadioMenuItem radioItem => radioItem.Checked = held,
                       CheckMenuItem check => check.Checked = held,
                       _ => held,
                   });
               });
           }))
           from first in validate
           from follows in HostEvent.Of<EventArgs>(h => made.Validate += h, h => made.Validate -= h).Within(_ => validate)
           from activated in HostEvent.Of<EventArgs>(h => command.Executed += h, h => command.Executed -= h)
               .Within(_ => Document.Bind(document => Condition.Applies(run.Enabled, document).Bind(enabled => when(enabled,
                   MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(Dispatch(document, run.Action).OnMainThread))))).As())))
           select made;

    private static IO<ButtonMenuItem> Button(Presentation presentation, Option<Eto.Forms.Command> command = default)
        => from button in use(() => new ButtonMenuItem { Text = presentation.Text, Command = command.ValueUnsafe() })
           from themed in presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.Small, None, frames => button.Image = frames)).As()
           select button;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CommandMenu {
    private static readonly ConditionalWeakTable<Control, Preference<Option<ContextMenu>>> s_attachments = [];

    internal static Preference<Option<ContextMenu>> Attached(Control owner)
        => s_attachments.GetValue(owner, static control => Preference.Of(
            IO.lift(() => Optional(control.ContextMenu)).OnMainThread,
            menu => IO.lift(() => ignore(control.ContextMenu = menu.ValueUnsafe())).OnMainThread));

    public static CommandMenu<Macro> For(RhinoDoc document, Seq<Seq<CommandItem<Macro>>> groups) {
        uint serial = document.RuntimeSerialNumber;
        return new(groups, static (doc, macro) => doc.Match(
            Some: current => (macro with { FromMenu = true }).Run(current),
            None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, typeof(RhinoDoc))))) {
            Document = IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static doc => !doc.IsClosing && !doc.IsHeadless)),
        };
    }
}
