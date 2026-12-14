using Eto.Forms;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Telemetry;
using Rhino.Resources;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record EntryForm {
    public sealed record SingleLine : EntryForm;

    public sealed record MultiLine(int Visible, bool Rich) : EntryForm;

    public sealed record Secret : EntryForm;
}

public sealed record EntryRow(RowValue<string> Value, EntryForm Form) : IRow<EntryRow> {
    public Option<FileBrowse> Browse { get; init; }
    public Seq<FileTypeRow> Types { get; init; }

    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<EntryRow>.Realize(IO<EntryRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from editor in RowEditor<string>.Open(latest.Map(static row => row.Value))
           from entry in first.Form.Switch(
               singleLine: static _ =>
                   from box in use(static () => new TextBox())
                   select new Entry(box, box, () => box.Text, text => (box.PlaceholderText, box.Text) = (text.IsNone ? LocalText.Varies : "", Conversions.Unset(text))),
               multiLine: static multi =>
                   from made in multi.Rich
                       ? from rich in use(static () => new RichTextAreaWithAlternateText { AlternateText = LocalText.Varies })
                         select new Entry(rich, rich.RichTextArea, () => rich.RichTextArea.Rtf, rtf => (rich.RichTextArea.Rtf, rich.ShowAlternateText) = (Conversions.Unset(rtf), rtf.IsNone))
                       : from area in use(static () => new TextArea { Wrap = true, AcceptsReturn = true, AcceptsTab = false, SpellCheck = false })
                         select new Entry(area, area, () => area.Text, text => area.Text = Conversions.Unset(text))
                   from fitted in IO.lift(() => { made.Shown.Height = (int)MathF.Ceiling(made.Field.Font.LineHeight * multi.Visible); })
                   select made,
               secret: static _ =>
                   from box in use(static () => new PasswordBox())
                   select new Entry(box, box, () => box.Text, text => box.Text = Conversions.Unset(text)))
           from show in Values.Bound(entry.Field,
               new BindableBinding<TextControl, Option<string>>(entry.Field,
                   _ => Some(entry.Read()),
                   (_, value) => entry.Write(value),
                   static (held, handler) => held.TextChanged += handler,
                   static (held, handler) => held.TextChanged -= handler),
               static field => field.HasFocus,
               Some(Entries.Committing(entry.Field)),
               editor.Edited)
           let shown = editor.Shown.Bind(show)
           let commit = fun((Option<string> path) => path.Traverse(chosen => editor.Edited(new Edit<string>.Changed(Applies: true, chosen)) >> shown).As().Map(static _ => unit))
           from escaped in Entries.Cancelling(entry.Field).Within(_ => editor.Edited(new Edit<string>.Cancel()) >> shown)
           from picked in first.Browse.Traverse(browse =>
               from host in CommandHost.Open([[
                   new Command<Invoke>.Run(new CommandAppearance("text-browse", "Browse") { Icon = Some(new IconResource(Assets.Rhino.Assembly, ResourceIds.OpenSvg)) },
                       new Invoke.Effect(held =>
                           from current in IO.lift(() => entry.Field.Text)
                           from row in latest
                           from path in browse.Asked(label, current, row.Types, held.Document).Map(static chosen => Some(chosen)) | @catch(static error => error.IsCancellation, IO.pure(Option<string>.None))
                           from committed in commit(path)
                           select unit)),
               ]], scope)
               from button in host.Buttons(IconSlot.Small)
               from dropped in DataTransfer.Drops(entry.Field, latest.Map(static row => row.Types), files => commit(files.Head))
               select button).As()
           from following in editor.Following(shown)
           select new RowCells(entry.Shown, shown >> following) { Pick = picked };
}

internal sealed record Entry(Control Shown, TextControl Field, Func<string> Read, Action<Option<string>> Write);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Entries {
    internal static HostEvent<Unit> Committing(TextControl field)
        => Subscriptions.Merged(
            Subscriptions.On<EventArgs>(h => field.LostFocus += h, h => field.LostFocus -= h).Signal,
            Pressed(field, field is TextArea { AcceptsReturn: true } ? Application.Instance.CommonModifier | Keys.Enter : Keys.Enter));

    internal static HostEvent<Unit> Cancelling(TextControl field) => Pressed(field, Keys.Escape);

    private static HostEvent<Unit> Pressed(TextControl field, Keys keys)
        => Subscriptions.On<EventHandler<KeyEventArgs>, KeyEventArgs>(
                h => field.KeyDown += h, h => field.KeyDown -= h, raise => (sender, args) => (args.KeyData == keys ? raise : null)?.Invoke(sender, args))
            .Choose(static args => {
                args.Handled = true;
                return Some(unit);
            });
}
