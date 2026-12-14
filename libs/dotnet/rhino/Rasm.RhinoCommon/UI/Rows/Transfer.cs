using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;

namespace Rasm.RhinoCommon.UI.Rows;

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
        => Products.Each(files.Map(static file => IO.lift(() => InputPath.Of(file)))).Bind(paths =>
            use(static () => new DataObject()).Bind(data => IO.lift(() => {
                data.Uris = [.. paths.Map(static path => new Uri(path))];
                source.DoDragDrop(data, DragEffects.Copy, image.ValueUnsafe(), image.Map(static held => new PointF(held.Width / 2f, held.Height / 2f)).IfNone(PointF.Empty));
            })).Bracket());

    // --- [DROPS]

    public static IO<Unit> Drops(Control target, IO<Seq<FileTypeRow>> accepted, Func<string, IO<Unit>> commit)
        => from allowed in Products.Changed(() => target.AllowDrop, held => target.AllowDrop = held, value: true)
           from effect in atomIO(DragEffects.None)
           from entered in Subscriptions.Inline<DragEventArgs>(h => target.DragEnter += h, h => target.DragEnter -= h).Attach(args =>
               from rows in accepted
               from chosen in IO.lift(() => effect.Swap(_ => Accepted(args.Data, rows).IsSome ? DragEffects.Copy : DragEffects.None))
               from shown in IO.lift(() => { args.Effects = chosen; })
               select unit)
           from hovered in ViewOps.Handled<DragEventArgs>(h => target.DragOver += h, h => target.DragOver -= h, args => args.Effects = effect.Value)
           from dropped in Subscriptions.On<DragEventArgs>(h => target.DragDrop += h, h => target.DragDrop -= h)
               .Attach(args => accepted.Bind(rows => Accepted(args.Data, rows).Traverse(commit).As()).Map(unit))
           select unit;

    private static Option<string> Accepted(DataObject data, Seq<FileTypeRow> accepted)
        => Optional(data.Uris)
            .Bind(static uris => uris is [{ IsFile: true } only] ? Some(only.LocalPath) : Option<string>.None)
            .Filter(path => accepted.Exists(row => row.Accepts(path)));
}
