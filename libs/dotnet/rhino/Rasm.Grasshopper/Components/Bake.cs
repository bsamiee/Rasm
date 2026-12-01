using System.Reflection;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.Rhino;
using Rasm.Rhino.Document;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bakes {

    // --- [MODELS]

    private sealed record Baked(BakeKey Key, BakeDataState State, Guid Id);

    private sealed record Part(BakeKey Key, GeometryBase Geometry, ObjectAttributes Attributes);

    private sealed record Store(
        Seq<Baked> Baked, Func<int> AddGroup, Func<Guid, Option<ObjectAttributes>> Attributes, Func<Guid, bool> Delete, Func<Part, Option<Guid>, Fin<Guid>> Write, Action<BakeKey, Guid> Assign);

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(
        RhinoDoc target, string process, Guid id, ITree desired, StashOverwriteMode expired, UserPattern user = default, MetaPattern meta = default, Option<ObjectAttributes> attributes = default) =>
        Commits.Commit(target, $"Bake {process}", new RedrawPolicy.AllViews(Deferred: true),
            from layers in IO.lift(() => BakeContext.EnsureLayers(desired, target, attributes.ValueUnsafe(), user, meta))
            from context in IO.lift(() => new BakeContext(process, id, target, attributes.ValueUnsafe(), user, meta))
            from ids in IO.lift(Written(context, desired, expired, new Store(
                toSeq(BakeContext.FindBakedObjects(target, BakeDataState.Valid | BakeDataState.Expired)).Map(static found => new Baked(found.key, BakeKey.HarvestFromObject(found.obj, out _), found.obj.Id)).Strict(),
                target.Groups.Add,
                found => Optional(target.Objects.FindId(found)).Map(static held => held.Attributes),
                found => Optional(target.Objects.FindId(found)).Exists(held => target.Objects.Delete(held, quiet: true, ignoreModes: true)),
                (part, prior) => prior.Match(
                    Some: held =>
                        from replaced in Fault.Unless(target.Objects.Replace(held, part.Geometry, ignoreModes: true), RhinoReason.Declined, part.Key)
                        from modified in Fault.Unless(target.Objects.ModifyAttributes(held, part.Attributes, quiet: true), RhinoReason.Declined, part.Key)
                        select held,
                    None: () => Added(part, target.Objects.Add(part.Geometry, part.Attributes))),
                (key, written) => key.AssignToObject(target.Objects.FindId(written)))))
            select ids).Map(static committed => committed.Value);

    public static IO<Seq<Guid>> Reconcile(
        File3dm target, string process, Guid id, ITree desired, StashOverwriteMode expired, UserPattern user = default, MetaPattern meta = default, Option<ObjectAttributes> attributes = default) =>
        from layers in IO.lift(() => BakeContext.EnsureLayers(desired, target, attributes.ValueUnsafe(), user, meta))
        from context in IO.lift(() => new BakeContext(process, id, target, attributes.ValueUnsafe(), user, meta))
        from ids in IO.lift(Written(context, desired, expired, new Store(
            toSeq(BakeContext.FindBakedObjects(target, BakeDataState.Valid | BakeDataState.Expired)).Map(static found => new Baked(found.key, BakeKey.HarvestFromObject(found.obj, out _), found.obj.Id)).Strict(),
            target.AllGroups.AddGroup,
            found => Optional(target.Objects.FindId(found)).Map(static held => held.Attributes),
            target.Objects.Delete,
            (part, prior) => prior.Traverse(held => Fault.Unless(target.Objects.Delete(held), RhinoReason.Declined, part.Key)).As().Bind(_ => Added(part, target.Objects.Add(part.Geometry, part.Attributes))),
            (key, written) => key.AssignToObject(target.Objects.FindId(written)))))
        select ids;

    private static Fin<Guid> Added(Part part, Guid id) => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Declined, part.Key));

    private static Fin<Seq<Guid>> Written(BakeContext context, ITree desired, StashOverwriteMode expired, Store store) {
        Seq<Baked> held = store.Baked.Filter(row => row.Key.ProcessGuid == context.ProcessGuid)
            .Map(row => row with { Key = new BakeKey(context.ProcessName, context.ProcessGuid, row.Key.TwigIndex, row.Key.ItemIndex, row.Key.PartIndex) }).Strict();
        Seq<Part> parts = (
            from leaf in toSeq(desired.AllTwigs).Map(static (twig, index) => toSeq(twig.Pears).Map((pear, item) => (Twig: index, Item: item, Pear: pear))).Flatten()
            from pear in Optional(leaf.Pear).ToSeq()
            from part in Parts(context, leaf.Twig, leaf.Item, pear, store.AddGroup)
            select part).Strict();
        HashSet<BakeKey> wanted = toHashSet(parts.Map(static part => part.Key));
        HashMap<BakeKey, Seq<Baked>> occupied = toHashMap(held.GroupBy(static row => row.Key).Select(static slot => (slot.Key, toSeq(slot).Strict())));
        Seq<(Part Part, Option<Guid> Into)> writes = parts.Filter(part => !Skipped(part.Key)).Map(part => (part, Writable(part.Key).Head.Map(static row => row.Id))).Strict();
        Seq<Guid> deleted = toSeq(occupied.Keys).Filter(slot => !Skipped(slot)).Bind(slot => Writable(slot).Skip(wanted.Contains(slot) ? 1 : 0)).Map(static row => row.Id).Strict();
        held.Filter(row => expired is StashOverwriteMode.Sever && Touched(row))
            .Iter(row => store.Attributes(row.Id).Iter(static attributes => Keys.Value.Iter(key => attributes.UserDictionary.Remove(key))));
        return Fault.Unless(deleted.Map(store.Delete).Strict().ForAll(static removed => removed), RhinoReason.Declined, deleted)
            .Bind(_ => writes.TraverseM(write => store.Write(write.Part, write.Into).Map(id => {
                store.Assign(write.Part.Key, id);
                return id;
            })).As());

        static bool Touched(Baked row) => row.State is not BakeDataState.Valid;

        Seq<Baked> At(BakeKey slot) => occupied.Find(slot).ToSeq().Flatten();

        Seq<Baked> Writable(BakeKey slot) => At(slot).Filter(row => expired is StashOverwriteMode.Overwrite || !Touched(row));

        bool Skipped(BakeKey slot) => expired is StashOverwriteMode.Skip && wanted.Contains(slot) && At(slot).Exists(Touched);
    }

    // --- [PARTS]

    private static Seq<Part> Parts(BakeContext context, int twig, int item, IPear pear, Func<int> addGroup) =>
        Optional(TypeAssistantServer.FindByType(pear.Type)).Filter(static assistant => assistant.ZupportsBake).ToSeq()
            .Bind(assistant => Conversions.Rows(assistant.ToGeometry(pear)) switch {
                var shapes => Attributes(context, pear, shapes.Count, addGroup) switch {
                    var attributes => shapes.Map((shape, part) => new Part(
                        new BakeKey(context.ProcessName, context.ProcessGuid, twig, item, part),
                        ReferenceEquals(shape, pear.Item) ? shape.Duplicate() : shape,
                        attributes)),
                },
            });

    private static ObjectAttributes Attributes(BakeContext context, IPear pear, int count, Func<int> addGroup) {
        ObjectAttributes attributes = context.SpecificAttributes(pear);
        Seq<(string Name, string Value)> texts = (
            from meta in Optional(pear.TryMeta()).ToSeq()
            from name in toSeq(meta.Names())
            where !string.Equals(name[0], StandardNames.Rhino.Id[0], StringComparison.OrdinalIgnoreCase)
            select (Name: name.ToString(), Value: meta[name].ToString())).Strict();
        if (count > 1)
            attributes.AddToGroup(addGroup());
        texts.Iter(text => attributes.SetUserString(text.Name, text.Value));
        return attributes;
    }

    // --- [KEYS]

    private static readonly Memo<Seq<string>> Keys = memo(static () => toSeq(typeof(BakeKey).GetFields(BindingFlags.Public | BindingFlags.Static))
        .Filter(static field => field.IsLiteral)
        .Choose(static field => field.GetRawConstantValue() is string key ? Some(key) : None));
}
