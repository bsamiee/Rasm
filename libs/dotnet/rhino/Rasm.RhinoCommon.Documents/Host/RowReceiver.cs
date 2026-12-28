using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class RowReceiver<T> : IDisposable {
    internal delegate Fin<T> Reading(void* rows, int count, Func<int, Fin<Option<GeometryBase>>> take);

    private readonly object _subject;
    private readonly Reading _read;
    private GCHandle<RowReceiver.Delivery> _context;
    private Option<Fin<T>> _received;
    private GeometryBase?[] _acquired = [];

    internal RowReceiver(object subject, Reading read) => (_subject, _read, _context) = (subject, read, new GCHandle<RowReceiver.Delivery>(Receive));

    public rhino_rows Rows => new() { context = (void*)GCHandle<RowReceiver.Delivery>.ToIntPtr(_context), receive = &RowReceiver.Received };

    public Fin<TValue> Explained<TValue>(Fin<TValue> called)
        => called.MapFail(error => _received.Bind(static received => received.Match(Succ: static _ => Option<Error>.None, Fail: static fault => Some(fault))).IfNone(error));

    public Fin<T> Take<TValue>(Fin<TValue> called) {
        Fin<T> taken = _received.Match(
            Some: received => received.Bind(value => called.Map(_ => value)),
            None: () => called.Bind<T>(_ => Fault.Of(RhinoReason.Missing, _subject)));
        _acquired = taken.IsSucc ? [] : _acquired;
        return taken;
    }

    private rhino_status Receive(void* rows, nuint count, nint* geometry) {
        Fin<T> received = _received.IsSome ? Fault.Of(RhinoReason.Mismatched, _subject) : Try.lift(() => {
            int length = checked((int)count);
            _acquired = new GeometryBase?[geometry is null ? 0 : length];
            return _read(rows, length, index => Adopted(geometry, index));
        }).Run();
        _received = Some(received);
        return received.Match(
            Succ: static _ => rhino_status.done,
            Fail: static error => error.HasException<OutOfMemoryException>() ? rhino_status.out_of_memory : rhino_status.failed);
    }

    private Fin<Option<GeometryBase>> Adopted(nint* geometry, int index) {
        nint address = geometry[index];
        geometry[index] = 0;
        GeometryBase? adopted = Native.AdoptedGeometry(address);
        _acquired[index] = adopted;
        return Fault.Unless(address is 0 || adopted is not null, RhinoReason.Mismatched, _subject, index).Map(_ => Optional(adopted));
    }

    public void Dispose() {
        _context.Dispose();
        _ = Calls.Disposed(toSeq(_acquired));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class RowReceiver {
    internal delegate rhino_status Delivery(void* rows, nuint count, nint* geometry);

    public static RowReceiver<Seq<T>> Of<TRow, T>(object subject, Func<TRow, T> read) where TRow : unmanaged
        => Spanned<TRow, Seq<T>>(subject, rows => LanguageExt.Seq.createRange(rows).Map(read).Strict());

    public static RowReceiver<T> Spanned<TRow, T>(object subject, Func<ReadOnlySpan<TRow>, T> read) where TRow : unmanaged
        => new(subject, (rows, count, _) => read(new ReadOnlySpan<TRow>(rows, count)));

    public static RowReceiver<Seq<T>> Geometry<T>(object subject, Func<Option<GeometryBase>, Fin<T>> read)
        => new(subject, (_, count, take) => Each(count, index => take(index).Bind(read)));

    public static RowReceiver<Seq<T>> Geometry<TRow, T>(object subject, Func<TRow, Option<GeometryBase>, Fin<T>> read) where TRow : unmanaged
        => new(subject, (rows, count, take) => Each(count, index => take(index).Bind(made => read(((TRow*)rows)[index], made))));

    private static Fin<Seq<T>> Each<T>(int count, Func<int, Fin<T>> read)
        => toSeq(Enumerable.Range(0, count)).TraverseM(index => read(index).MapFail(error => Error.Many(error.FoldM(leaf =>
            Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault.At(index) : leaf)).As()))).As().Map(static values => values.Strict());

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    internal static rhino_status Received(void* context, void* rows, nuint count, ON_Geometry** geometry)
        => GCHandle<Delivery>.FromIntPtr((nint)context).Target?.Invoke(rows, count, (nint*)geometry) ?? rhino_status.invalid;
}
