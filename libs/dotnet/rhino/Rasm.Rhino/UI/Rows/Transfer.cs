using Eto.Drawing;
using Eto.Forms;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Persistence;

namespace Rasm.Rhino.UI.Rows;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DataTransfer {

    // --- [CLIPBOARD]

    public static IO<Unit> Copy(BindingGroup bound, Option<IterableNE<EntryKey>> keys, RowScope scope)
        => scope.Shown(bound).Bind(values => IO.lift(() => { Clipboard.Instance.Text = values.Scoped(keys).Text(); }));

    public static IO<ValueDiff> Paste(BindingGroup bound, Option<IterableNE<EntryKey>> keys, RowScope scope)
        => from text in IO.lift(static () => Conversions.Required(Clipboard.Instance.Text))
           from read in IO.lift(ValueSet.Read(text))
           let scoped = read.Scoped(keys)
           from matched in IO.lift(Fault.Unless(bound.Keys().Exists(scoped.Entries.ContainsKey), RhinoReason.Mismatched, text))
           from diff in scope.Commit(bound, scoped)
           select diff;

    // --- [DRAGS]

    public static IO<Unit> Drag(Control source, Seq<string> files, Option<Image> image)
        => Products.Each(files.Map(static file => IO.lift(() => InputPath.Of(file)))).Bind(paths => (from data in use(static () => new DataObject())
                                                                                                     from listed in IO.lift(() => { data.Uris = [.. paths.Map(static path => new Uri(path))]; })
                                                                                                     from dropped in IO.lift(() => source.DoDragDrop(data, DragEffects.Copy, image.ValueUnsafe(), image.Map(static held => new PointF(held.Width / 2f, held.Height / 2f)).IfNone(PointF.Empty)))
                                                                                                     select dropped).Bracket());

    // --- [DROPS]

    public static IO<Unit> Drops(Control target, Seq<FileTypeRow> accepted, Func<string, IO<Unit>> commit)
        => from allowed in Products.Changed(() => target.AllowDrop, held => target.AllowDrop = held, value: true)
           from hovered in Subscriptions.Merged(
                   Subscriptions.Inline<DragEventArgs>(h => target.DragEnter += h, h => target.DragEnter -= h),
                   Subscriptions.Inline<DragEventArgs>(h => target.DragOver += h, h => target.DragOver -= h))
               .Attach(args => IO.lift(() => { args.Effects = Accepted(args.Data, accepted).IsSome ? DragEffects.Copy : DragEffects.None; }))
           from dropped in Subscriptions.On<DragEventArgs>(h => target.DragDrop += h, h => target.DragDrop -= h).Choose(args => Accepted(args.Data, accepted)).Attach(commit)
           select unit;

    private static Option<string> Accepted(DataObject data, Seq<FileTypeRow> accepted)
        => Optional(data.Uris)
            .Bind(static uris => uris is [{ IsFile: true } only] ? Some(only.LocalPath) : Option<string>.None)
            .Filter(path => accepted.Exists(row => row.Accepts(path)));
}
