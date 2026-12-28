using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rhino;
using Rhino.UI;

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
        HostEvent<bool> held = HostEvent.Of(s_holders).Choose(holders => Some(holders.Values.Any(document => document == serial)))
            .Distinct(static _ => unit, static holding => holding);
        return new(nameof(ShownWidget.Holding), deliver => Scopes.Attached(held.Subscribe(deliver).Bind(_ => Gumball(doc))));
    }

    private static IO<Unit> Gumball(RhinoDoc doc)
        => from holder in Scopes.Acquired(IO.lift(static () => new object()), Ended)
           from followed in Pointer.Events.In(doc).Choose(mouse => mouse.Kind switch {
               MouseEventKind.Down => Conversions.Present(mouse.Args.MouseButton is MouseButton.Left && mouse.Args.IsOverGumball(), Began(holder, doc.RuntimeSerialNumber)),
               MouseEventKind.Up or MouseEventKind.EndUp => Some(Ended(holder)),
               MouseEventKind.Move when s_holders.Value.ContainsKey(holder)
                   => Some(HeldKeys.Current.Bind(keys => unless(keys.HasFlag(HeldKey.LeftButton), Ended(holder)).As())),
               _ => None,
           }).Within(static change => change)
           select followed;
}
