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

namespace Rasm.Grasshopper.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bakes {

    // --- [MODELS]

    private readonly record struct Baked(BakeKey Key, BakeDataState State, Guid Id);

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
                 from obj in target.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true })
                 where id != Guid.Empty && obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid) == id
                 from baked in Observed(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id, process).ToSeq()
                 select baked,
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
                from obj in target.Objects
                where id != Guid.Empty && !obj.IsDeleted && obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid) == id
                    && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom)
                from baked in Observed(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id, process).ToSeq()
                select baked,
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

    private static Option<Baked> Observed(BakeDataState state, BakeKey key, Guid id, string process)
        => state is BakeDataState.Valid or BakeDataState.Expired
            ? Some(new Baked(new BakeKey(process, key.ProcessGuid, key.TwigIndex, key.ItemIndex, key.PartIndex), state, id))
            : None;

    private static Fin<Guid> Added(BakeKey key, Guid id) => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Declined, key));

    private static Fin<Seq<Guid>> Written(string process, Guid id, ITree desired, StashOverwriteMode expired, Store store) {
        Seq<Baked> held = toSeq(store.Baked).Strict();
        Seq<(IPear Pear, ITypeAssistant Assistant, Seq<(BakeKey Key, GeometryBase Shape)> Parts)> groups = (
            from leaf in toSeq(desired.AllTwigs).Map(static (twig, index) => toSeq(twig.Pears).Map((pear, item) => (Twig: index, Item: item, Pear: pear))).Flatten()
            from pear in Optional(leaf.Pear).ToSeq()
            from assistant in Optional(TypeAssistantServer.FindByType(pear.Type)).Filter(static assistant => assistant.ZupportsBake).ToSeq()
            let parts = Conversions.Rows(assistant.ToGeometry(pear)).Map((shape, at) => (Key: new BakeKey(process, id, leaf.Twig, leaf.Item, at), Shape: shape)).Strict()
            where !parts.IsEmpty
            select (Pear: pear, Assistant: assistant, Parts: parts)).Strict();
        LanguageExt.HashSet<BakeKey> wanted = toHashSet(groups.Bind(static group => group.Parts.Map(static part => part.Key)));
        HashMap<BakeKey, Seq<Baked>> occupied = toHashMap(held.GroupBy(static row => row.Key).Select(static slot => (slot.Key, toSeq(slot).Strict())));
        Seq<Guid> deleted = toSeq(occupied.Keys).Filter(slot => !Skipped(slot)).Bind(slot => Writable(slot).Skip(wanted.Contains(slot) ? 1 : 0)).Map(static row => row.Id).Strict();
        return groups.TraverseM(group => group.Parts.Filter(part => !Skipped(part.Key)).Strict().Match(
                Empty: static Fin<Seq<Guid>> () => Seq<Guid>(),
                Seq: writes => {
                    using ObjectAttributes prepared = store.Prepare(group.Pear);
                    ObjectAttributes styled = store.Refine(group.Assistant, group.Pear, prepared) ?? prepared;
                    using ObjectAttributes? replacement = ReferenceEquals(prepared, styled) ? null : styled;
                    Attributes(group.Pear, styled, group.Parts.Count, store.AddGroup);
                    return writes.TraverseM(part => {
                        using GeometryBase? copied = ReferenceEquals(part.Shape, group.Pear.Item) ? part.Shape.Duplicate() : null;
                        return store.Write(part.Key, copied ?? part.Shape, styled, Writable(part.Key).Head.Map(static row => row.Id)).Map(written => {
                            store.Assign(part.Key, written);
                            return written;
                        });
                    }).As();
                })).As().Bind(written =>
                Fault.Unless(deleted.Map(store.Delete).Strict().ForAll(static removed => removed), RhinoReason.Declined, deleted)
                    .Map(_ => {
                        held.Filter(row => expired is StashOverwriteMode.Sever && Touched(row))
                            .Iter(row => store.Attributes(row.Id).Iter(static attributes => s_keys.Iter(key => attributes.UserDictionary.Remove(key))));
                        return written.Flatten();
                    }));

        static bool Touched(Baked row) => row.State is not BakeDataState.Valid;

        Seq<Baked> At(BakeKey slot) => occupied.Find(slot).ToSeq().Flatten();

        Seq<Baked> Writable(BakeKey slot) => At(slot).Filter(row => expired is StashOverwriteMode.Overwrite || !Touched(row));

        bool Skipped(BakeKey slot) => expired is StashOverwriteMode.Skip && wanted.Contains(slot) && At(slot).Exists(Touched);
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
