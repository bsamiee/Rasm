using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Drops {
    extension(Mount mount) {
        internal Option<Mount> Dropped(InputEvent.Drop drop)
            => from transfer in drop.Transfer.Value
               where drop.Transfer.Phase != EditPhase.Cancel
               from effect in mount.Received(drop.At, transfer, None)
               select mount.WithEffects(drop.Transfer.Phase == EditPhase.Commit ? [effect] : []).Handled;

        internal Option<IO<Unit>> Received(SKPoint at, Transfer transfer, Option<Seq<Key>> source)
            => (from over in mount.Scene.Hit(at).Head.ToSeq()
                from target in over.Inits.Rev()
                where source != Some(target)
                from layout in mount.Scene.Index.Find(target).ToSeq()
                from drop in layout.View.Drop.ToSeq()
                from effect in mount.Placed(target, over, at, layout.View, drop, transfer).ToSeq()
                select effect).Head;

        private Option<IO<Unit>> Placed(Seq<Key> target, Seq<Key> over, SKPoint at, View node, Drop drop, Transfer transfer) {
            Option<LayoutNode> child = over.Count > target.Count ? mount.Scene.Index.Find(over.Take(target.Count + 1)) : None;
            return from frame in child.Bind(held => mount.Scene.Frame(held.Path)) | mount.Scene.Frame(target)
                   from placement in node.MainAxis.Match(
                       Some: axis => Fraction.Validated((axis.Of(at) - axis.Of(frame.Location)) / axis.Of(frame.Size)).ToOption().Map(along => Placement.At(along, drop.Nests)),
                       None: static () => Some(Placement.Inside))
                   from effect in drop.Accepted(transfer, child.Bind(static held => held.View.Key), placement)
                   select effect;
        }
    }
}
