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
            layout.Members.Zip(layout.Ordinals.Map(ordinal => int.DivRem(ordinal, perLine)), static (member, at) => (Line: at.Quotient, Track: at.Remainder, Down: 1, Across: 1, Layout: member)));
    }

    internal static Seq<(Key Key, int Index)> Visible(LayoutPass pass, LayoutNode layout, View.List list) {
        Lattice lattice = Listed(layout, list);
        SKRect shown = pass.Shown.Find(layout.Path).IfNone(SKRect.Create(pass.Width, pass.Width));
        Vector2 offset = shown.Location - layout.ContentBox.Location;
        Vector2 viewport = new(shown.Width, shown.Height);
        return (from extent in lattice.Line
                let step = extent + Gap(layout)
                let first = lattice.LineAt(step, list.Axis.Of(offset) - list.Axis.Of(viewport))
                let last = lattice.LineAt(step, list.Axis.Of(offset) + 2f * list.Axis.Of(viewport))
                let low = list.Axis.Cross.Of(offset) - list.Axis.Cross.Of(viewport)
                let high = list.Axis.Cross.Of(offset) + 2f * list.Axis.Cross.Of(viewport)
                let definite = lattice.Definite
                let tracks = toSeq(Range(0, lattice.Tracks.Count)).Filter(track => definite.Map(ruler => ruler.At(track)).ForAll(held => held.Start + held.Extent >= low && held.Start <= high)).Strict()
                select toSeq(from line in toSeq(Range(first, last - first + 1)) from track in tracks select line * lattice.Tracks.Count + track)
                    .Choose(index => list.Keys.At(index).Map(key => (Key: key, Index: index)))).IfNone([]);
    }

    internal static Option<SKRect> Reserved(LayoutNode layout, View.List list, Key key)
        => from index in list.Keys.Position(key)
           let lattice = Listed(layout, list)
           from extent in lattice.Line
           let at = int.DivRem(index, lattice.Tracks.Count)
           let box = layout.ContentBox
           let span = list.Axis.Spanned(box, list.Axis.Of(box.Location) + at.Quotient * (extent + Gap(layout)), extent)
           select lattice.Definite.Map(ruler => ruler.At(at.Remainder)).Map(track => list.Axis.Cross.Spanned(span, list.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span);
}
