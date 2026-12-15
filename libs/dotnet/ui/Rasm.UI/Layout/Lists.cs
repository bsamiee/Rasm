using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {
    internal static Lattice Listed(LayoutNode layout, View.List list) {
        Tracks across = list.Across.IfNone(() => new Tracks(Sizing.Fill));
        int perLine = Lattice.PerLine(layout, across, list.Axis.Cross, list.Keys.Count, 1);
        return new(layout, list.Axis, (list.Keys.Count + perLine - 1) / perLine,
            Some(list.Extent.Map(extent => layout.Cascade.Theme[extent]).IfNone(() => layout.Within(list.Rows)[StyleLength.Extent])),
            Lattice.Sizes(across, perLine),
            layout.Members.Zip(layout.Ordinals.Map(ordinal => int.DivRem(ordinal, perLine)), static (member, at) => new Lattice.Cell(at.Quotient, at.Remainder, member))) { Align = list.Align };
    }

    internal static Seq<(Key Key, int Index)> Visible(LayoutPass pass, LayoutNode layout, View.List list) {
        Lattice lattice = Listed(layout, list);
        SKRect shown = pass.Shown.Find(layout.Path).IfNone(SKRect.Create(pass.Width, pass.Width));
        Vector2 offset = shown.Location - layout.ContentBox.Location;
        Vector2 viewport = shown.Size.ToPoint();
        Vector2 low = offset - viewport;
        Vector2 high = offset + 2f * viewport;
        return (from extent in lattice.Line
                let step = extent + Gap(layout)
                let first = lattice.LineAt(step, list.Axis.Of(low))
                let last = lattice.LineAt(step, list.Axis.Of(high))
                let definite = lattice.Definite
                let tracks = toSeq(Range(0, lattice.Tracks.Count)).Filter(track => definite.Map(ruler => ruler.At(track)).ForAll(held => held.Start + held.Extent >= list.Axis.Cross.Of(low) && held.Start <= list.Axis.Cross.Of(high))).Strict()
                select toSeq(from line in toSeq(Range(first, last - first + 1)) from track in tracks select line * lattice.Tracks.Count + track)
                    .Choose(index => list.Keys.At(index).Map(key => (Key: key, Index: index)))).IfNone([]);
    }

    internal static bool Listed(LayoutPass pass, LayoutNode layout)
        => layout.Bearing(NodeTrait.Listing).ForAll(path => pass.Prior.Find(path).ForAll(held => held.View switch {
            View.List list => Visible(pass, held, list).Map(static row => row.Key) == held.Members.Choose(static member => member.Path.Last),
            View.Stack or View.Grid or View.Scroll or View.Layers or View.Fitted or View.Overflowing or View.Opening or View.Plotted
                or View.Mark or View.Text or View.Glyph or View.Image or View.Native or View.Component => true,
        }));

    internal static Option<SKRect> Reserved(LayoutNode layout, View.List list, Key key)
        => from index in list.Keys.Position(key)
           let lattice = Listed(layout, list)
           from extent in lattice.Line
           let at = int.DivRem(index, lattice.Tracks.Count)
           let box = layout.ContentBox
           let span = list.Axis.Spanned(box, list.Axis.Of(box.Location) + at.Quotient * (extent + Gap(layout)), extent)
           select lattice.Definite.Map(ruler => ruler.At(at.Remainder)).Map(track => list.Axis.Cross.Spanned(span, list.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span);
}
