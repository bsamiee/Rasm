using Rasm.RhinoCommon.Documents.Events;

namespace Rasm.Grasshopper.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoredTypes {
    public static IO<Unit> Resolved(Func<Guid, Option<Type>> resolve)
        => HostEvent.Of<GrasshopperIO.LinkTypeEventArgs>(static handler => GrasshopperIO.IO.LinkType += handler, static handler => GrasshopperIO.IO.LinkType -= handler)
            .Subscribe(args => (args.Type is null ? resolve(args.Identifier) : None).Iter(args.AssociateType));

    public static Seq<(Guid Id, Type Registered, Type Refused)> Conflicts(params Seq<Type> candidates) {
        Seq<(Guid Id, Type Type)> stored = candidates.Choose(static type => GrasshopperIO.IO.TryGetIoId(type, out Guid id, inherit: false) ? Some((Id: id, Type: type)) : None).Strict();
        HashMap<Guid, Type> holders = stored.Fold(HashMap<Guid, Type>(), static (held, row) => held.TryAdd(row.Id, Optional(GrasshopperIO.IO.ResolveType(row.Id)).IfNone(row.Type)));
        return stored.Choose(row => holders.Find(row.Id).Filter(holder => holder != row.Type).Map(holder => (row.Id, Registered: holder, Refused: row.Type))).Strict();
    }
}
