using Rhino;

namespace Rasm.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SharedSetting<T> {
    private Seq<(object Holder, T Value)> _layers;

    public IO<Unit> Hold(Func<T> read, Func<T, IO<Unit>> write, T value)
        => Products.Acquired(
            (from layers in IO.lift(() => _layers.IsEmpty ? Seq(((object)this, read())) : _layers)
             let holder = new object()
             from written in write(value)
             from held in IO.lift(() => { _layers = layers.Add((holder, value)); })
             select holder).OnUiThread(),
            holder => IO.lift(() => _layers.Filter(layer => !ReferenceEquals(layer.Holder, holder)).Strict())
                .Bind(remaining => IO.lift(() => { _layers = remaining.Count is 1 ? [] : remaining; }) >> write(remaining[^1].Value)).OnUiThread())
            .Map(unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SharedSetting {
    public static IO<Unit> Hold<T>(RhinoDoc doc, object key, Func<T> read, Func<T, IO<Unit>> write, T value)
        => IO.lift(() => doc.RuntimeData.GetValue((typeof(SharedSetting<T>), key), static _ => new SharedSetting<T>())).OnUiThread()
            .Bind(shared => shared.Hold(read, write, value));
}
