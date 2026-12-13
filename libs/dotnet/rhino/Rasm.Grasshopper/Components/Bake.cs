using System.Collections.Generic;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.Grasshopper.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bakes {

    // --- [MODELS]

    private readonly record struct Slot(int Twig, int Item, int Part);

    private readonly record struct Baked(Slot Slot, BakeDataState State, Guid Id);

    private sealed record Store(
        IEnumerable<Baked> Baked, Func<int> AddGroup, Func<Guid, Option<ObjectAttributes>> Attributes, Func<Guid, bool> Delete,
        Func<IPear, ObjectAttributes> Prepare, Func<ITypeAssistant, IPear, ObjectAttributes, ObjectAttributes?> Refine,
        Func<BakeKey, GeometryBase, ObjectAttributes, Option<Guid>, Fin<Guid>> Write, Action<BakeKey, Guid> Assign);

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(
        RhinoDoc target, string process, Guid id, ITree desired, StashOverwriteMode expired, UserPattern user = default, MetaPattern meta = default, Option<ObjectAttributes> attributes = default)
        => Commits.Commit(target, $"Bake {process}", new RedrawPolicy.AllViews(Deferred: true),
            (from layers in IO.lift(() => BakeContext.EnsureLayers(desired, target, attributes.ValueUnsafe(), user, meta))
             from basis in use(() => attributes.Map(static held => held.Duplicate()).IfNone(target.CreateDefaultAttributes))
             from configured in IO.lift(() => user.AssignToAttributes(basis, target))
             from ids in IO.lift(Written(process, id, desired, expired, new Store(
                 id == Guid.Empty ? [] : target.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true })
                     .Where(obj => obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid) == id)
                     .Choose(static obj => Observed(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id)),
                 target.Groups.Add,
                 found => Optional(target.Objects.FindId(found)).Map(static held => held.Attributes),
                 found => Optional(target.Objects.FindId(found)).Exists(held => target.Objects.Delete(held, quiet: true, ignoreModes: true)),
                 pear => meta.ModifyAttributes(basis, target, pear.TryMeta()),
                 (assistant, pear, styled) => assistant.ModifyBakeAttributes(pear, target, styled),
                 (key, shape, styled, prior) => prior.Match(
                     Some: held =>
                         from replaced in Fault.Unless(target.Objects.Replace(held, shape, ignoreModes: true), RhinoReason.Declined, key)
                         from modified in Fault.Unless(target.Objects.ModifyAttributes(held, styled, quiet: true), RhinoReason.Declined, key)
                         select held,
                     None: () => Added(key, target.Objects.Add(shape, styled))),
                 (key, written) => key.AssignToObject(target.Objects.FindId(written)))))
             select ids).Bracket())
            .Map(static committed => committed.Value);

    public static IO<Seq<Guid>> Reconcile(
        File3dm target, string process, Guid id, ITree desired, StashOverwriteMode expired, UserPattern user = default, MetaPattern meta = default, Option<ObjectAttributes> attributes = default)
        => (from layers in IO.lift(() => BakeContext.EnsureLayers(desired, target, attributes.ValueUnsafe(), user, meta))
            from basis in use(() => attributes.Map(static held => held.Duplicate()).IfNone(static () => new ObjectAttributes()))
            from configured in IO.lift(() => user.AssignToAttributes(basis, target))
            from ids in IO.lift(Written(process, id, desired, expired, new Store(
                id == Guid.Empty ? [] : target.Objects
                    .Where(obj => !obj.IsDeleted && obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid) == id
                        && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom))
                    .Choose(static obj => Observed(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id)),
                target.AllGroups.AddGroup,
                found => Optional(target.Objects.FindId(found)).Map(static held => held.Attributes),
                target.Objects.Delete,
                pear => meta.ModifyAttributes(basis, target, pear.TryMeta()),
                (assistant, pear, styled) => assistant.ModifyBakeAttributes(pear, target, styled),
                (key, shape, styled, prior) => Added(key, target.Objects.Add(shape, styled)).Bind(Fin<Guid> (written) =>
                    prior.Exists(held => !target.Objects.Delete(held))
                        ? Fault.Of(RhinoReason.Declined, key,
                            inner: Conversions.Present<Error>(!target.Objects.Delete(written), Fault.Of(RhinoReason.Declined, written)))
                        : written),
                (key, written) => key.AssignToObject(target.Objects.FindId(written)))))
            select ids).Bracket();

    private static (bool HasItem, Baked Item) Observed(BakeDataState state, BakeKey key, Guid id)
        => state is BakeDataState.Valid or BakeDataState.Expired ? (true, new Baked(new Slot(key.TwigIndex, key.ItemIndex, key.PartIndex), state, id)) : default;

    private static Fin<Guid> Added(BakeKey key, Guid id) => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Declined, key));

    private static Fin<Seq<Guid>> Written(string process, Guid id, ITree desired, StashOverwriteMode expired, Store store) {
        ILookup<Slot, Baked> occupied = store.Baked.ToLookup(static row => row.Slot);
        Seq<(IPear Pear, ITypeAssistant Assistant, Seq<(Slot Slot, GeometryBase Shape)> Parts)> groups = (
            from leaf in toSeq(desired.AllTwigs).Map(static (twig, index) => toSeq(twig.Pears).Map((pear, item) => (Twig: index, Item: item, Pear: pear))).Flatten()
            from pear in Optional(leaf.Pear).ToSeq()
            from assistant in Optional(TypeAssistantServer.FindByType(pear.Type)).Filter(static assistant => assistant.ZupportsBake).ToSeq()
            let parts = Conversions.Rows(assistant.ToGeometry(pear)).Map((shape, at) => (Slot: new Slot(leaf.Twig, leaf.Item, at), Shape: shape)).Strict()
            where !parts.IsEmpty
            select (Pear: pear, Assistant: assistant, Parts: parts)).Strict();
        System.Collections.Generic.HashSet<Slot> wanted = [.. groups.SelectMany(static group => group.Parts, static (_, part) => part.Slot)];
        Seq<Guid> deleted = toSeq(from held in occupied where !Skipped(held.Key) from row in Writable(held.Key).Skip(wanted.Contains(held.Key) ? 1 : 0) select row.Id).Strict();
        return groups.TraverseM(group => group.Parts.Filter(part => !Skipped(part.Slot)).Strict().Match(
                Empty: static Fin<Seq<Guid>> () => Seq<Guid>(),
                Seq: writes => {
                    using ObjectAttributes prepared = store.Prepare(group.Pear);
                    ObjectAttributes styled = store.Refine(group.Assistant, group.Pear, prepared) ?? prepared;
                    using ObjectAttributes? replacement = ReferenceEquals(prepared, styled) ? null : styled;
                    Attributes(group.Pear, styled, group.Parts.Count, store.AddGroup);
                    return writes.TraverseM(part => {
                        BakeKey key = new(process, id, part.Slot.Twig, part.Slot.Item, part.Slot.Part);
                        using GeometryBase? copied = ReferenceEquals(part.Shape, group.Pear.Item) ? part.Shape.Duplicate() : null;
                        return store.Write(key, copied ?? part.Shape, styled, Conversions.Present(Writable(part.Slot).FirstOrDefault().Id)).Map(written => {
                            store.Assign(key, written);
                            return written;
                        });
                    }).As();
                })).As().Bind(written =>
                Fault.Unless(deleted.Map(store.Delete).Strict().ForAll(static removed => removed), RhinoReason.Declined, deleted)
                    .Map(_ => {
                        Conversions.Present(expired is StashOverwriteMode.Sever, occupied).Iter(slots => toSeq(slots.SelectMany(static slot => slot).Where(Touched))
                            .Iter(row => store.Attributes(row.Id).Iter(static attributes => s_keys.Iter(key => attributes.UserDictionary.Remove(key)))));
                        return written.Flatten();
                    }));

        static bool Touched(Baked row) => row.State is not BakeDataState.Valid;

        IEnumerable<Baked> Writable(Slot slot) => occupied[slot].Where(row => expired is StashOverwriteMode.Overwrite || !Touched(row));

        bool Skipped(Slot slot) => expired is StashOverwriteMode.Skip && wanted.Contains(slot) && occupied[slot].Any(Touched);
    }

    // --- [PARTS]

    private static void Attributes(IPear pear, ObjectAttributes attributes, int count, Func<int> addGroup) {
        Seq<(string Name, string Value)> texts = (
            from meta in Optional(pear.TryMeta()).ToSeq()
            from name in toSeq(meta.Names())
            where !string.Equals(name[0], StandardNames.Rhino.Id[0], StringComparison.OrdinalIgnoreCase)
            select (Name: name.ToString(), Value: meta[name].ToString())).Strict();
        Conversions.Present(count > 1, addGroup).Iter(create => attributes.AddToGroup(create()));
        texts.Iter(text => attributes.SetUserString(text.Name, text.Value));
    }

    // --- [KEYS]

    private static readonly Seq<string> s_keys = [
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];
}
