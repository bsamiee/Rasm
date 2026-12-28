using System.ComponentModel;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Controls of the host's own toolkit inside one pane. The host states how one is added, moved and removed")]
public sealed class PlacedControls<TControl>(
    Func<Key, (SKRect Frame, SKRect Clip), Option<AccessibilityNode>, IO<TControl>> added,
    Func<TControl, (SKRect Frame, SKRect Clip), IO<Unit>> moved,
    Func<TControl, IO<Unit>> removed) where TControl : notnull {
    private HashMap<Key, (TControl Control, (SKRect Frame, SKRect Clip) At)> _placed;

    public HashMap<Key, TControl> Controls => _placed.Map(static held => held.Control);

    public IO<Unit> Released => IO.lift(() => Removed([]).RunEvery()).Flatten();

    [Description("Puts every control where the pane has it, with the corner of the pane at the origin. One that failed is asked for again the next time")]
    public IO<Unit> Show(PresentedPane pane, SKPoint origin = default)
        => IO.lift(() => {
            SKRect shown = pane.Visible ? NodePlace.Absolute(pane.LocalClip, origin) : SKRect.Empty;
            return (toSeq(pane.Controls.AsIterable()).Map(held => IO.lift(() => Placed(held.Key, (NodePlace.Absolute(held.Value.Frame, origin),
                    SKRect.Intersect(NodePlace.Absolute(held.Value.Clip, origin), shown)), pane.Accessibility)).Flatten())
                + Removed(pane.Controls)).RunEvery();
        }).Flatten();

    private IO<Unit> Placed(Key key, (SKRect Frame, SKRect Clip) at, AccessibilityTree spoken) {
        return _placed.Find(key).Match(
            Some: held => held.At == at ? unitIO : moved(held.Control, at).Map(_ => Kept(held.Control)),
            None: () => added(key, at, spoken.Find(key)).Map(Kept));

        Unit Kept(TControl control) => ignore(_placed = _placed.AddOrUpdate(key, (control, at)));
    }

    private Seq<IO<Unit>> Removed(HashMap<Key, (SKRect Frame, SKRect Clip)> kept) {
        HashMap<Key, (TControl Control, (SKRect Frame, SKRect Clip) At)> gone = _placed.Filter((key, _) => !kept.ContainsKey(key));
        _placed = _placed.RemoveRange(gone.Keys);
        return toSeq(gone.Values).Map(held => IO.lift(() => removed(held.Control)).Flatten()).Strict();
    }
}
