using Rasm.Skia;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DrawnViews {
    internal static Seq<View> Flattened(View root, BuildContext context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Arranged arranged => arranged.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Build(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native or View.Canvas => [],
        }).Bind(child => Flattened(child, context)));

    internal static Seq<string> Texts(Seq<View> views) => toSeq(views.OfType<View.Text>().Select(static text => text.Content));

    internal static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);
}
