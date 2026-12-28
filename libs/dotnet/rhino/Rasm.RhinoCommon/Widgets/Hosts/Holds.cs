using Rasm.RhinoCommon.Documents.Events;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Holds {
    private static readonly Atom<HashMap<object, uint>> s_holders = Atom(HashMap<object, uint>());

    internal static bool Follows(PartInput input) => input is PartInput.Hold or PartInput.Enclose or PartInput.Carry;

    internal static IO<Unit> Began(object holder, uint document) => s_holders.SwapIO(held => held.AddOrUpdate(holder, document)).Map(unit);

    internal static IO<Unit> Ended(object holder) => s_holders.SwapIO(held => held.Remove(holder)).Map(unit);

    internal static IO<T> While<T>(RhinoDoc doc, IO<T> work)
        => IO.lift(static () => new object()).Bind(holder => (Began(holder, doc.RuntimeSerialNumber) >> work).Ensuring(Ended(holder)));

    internal static HostEvent<bool> In(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return HostEvent.Of(s_holders).Choose(held => Some(held.Values.Any(document => document == serial))).Distinct(static _ => unit, static holding => holding);
    }
}
