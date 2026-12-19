using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ObjectSelection {
    public static readonly ObjectSelection Unselected = new(0, on: false, persistentSelect: false);
    public static readonly ObjectSelection Selected = new(1, on: true, persistentSelect: false);
    public static readonly ObjectSelection Persistent = new(2, on: true, persistentSelect: true);

    public bool On { get; }

    public bool PersistentSelect { get; }

    public static ObjectSelection Of(RhinoObject found) => Get(found.IsSelected(checkSubObjects: false));

    public static ObjectSelection OfSubObject(RhinoObject found) => Get(found.IsSelected(checkSubObjects: true));
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SelectionChange {
    public static readonly SelectionChange Added = new(selects: true, clears: false);
    public static readonly SelectionChange Removed = new(selects: false, clears: false);
    public static readonly SelectionChange Replaced = new(selects: true, clears: true);

    public bool Selects { get; }

    public bool Clears { get; }

    internal ObjectSelection Applied(ObjectSelection held) => Selects ? held : ObjectSelection.Unselected;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SelectionSummary(bool Any, bool ReferenceObject, bool ReferenceBlock);

public sealed record Selection(
    Seq<(Guid Id, ObjectSelection State)> Objects, Seq<(Guid ObjectId, ComponentIndex Component)> SubObjects, Seq<GripReference> Grips) {

    public HashMap<(Guid ObjectId, ComponentIndex Component), ObjectSelection> SubObjectStates { get; init; }

    public HashMap<GripReference, ObjectSelection> GripStates { get; init; }

    // --- [FACTORIES]

    public static Selection Empty { get; } = new([], [], []);

    public static Selection OfObjects(Seq<Guid> ids, ObjectSelection? state = null) {
        ObjectSelection effective = state ?? ObjectSelection.Persistent;
        return new(ids.Distinct().Map(id => (id, effective)).Strict(), [], []);
    }

    public static Selection Of(
        Seq<(Guid Id, ObjectSelection State)> objects,
        Seq<(Guid ObjectId, ComponentIndex Component, ObjectSelection State)> subObjects,
        Seq<(GripReference Grip, ObjectSelection State)> grips)
        => new(
            objects,
            subObjects.Map(static row => (row.ObjectId, row.Component)).Strict(),
            grips.Map(static row => row.Grip).Strict()) {
            SubObjectStates = toHashMap(subObjects.Map(static row => ((row.ObjectId, row.Component), row.State))),
            GripStates = toHashMap(grips.Map(static row => (row.Grip, row.State))),
        };

    // --- [READS]

    public static IO<Selection> Read(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            HiddenObjects = true,
            LockedObjects = true,
            IncludeLights = true,
            IncludeGrips = true,
            IncludePhantoms = true,
            IncludeMarkups = true,
            ReferenceObjects = true,
            SelectedObjectsFilter = true,
            SubObjectSelected = true,
            UseFastSelection = true,
        })).Partition(static found => found is GripObject))
            .Map(static ((Seq<RhinoObject> Grips, Seq<RhinoObject> Objects) held) => {
                Seq<(Guid Id, ObjectSelection State)> objects = held.Objects
                    .Map(static found => (found.Id, State: ObjectSelection.Of(found)))
                    .Filter(static row => row.State.On)
                    .Strict();
                Seq<(Guid ObjectId, ComponentIndex Component, ObjectSelection State)> subObjects = held.Objects
                    .Bind(static found => {
                        ObjectSelection state = ObjectSelection.OfSubObject(found);
                        return state.On
                            ? Conversions.Rows(found.GetSelectedSubObjects()).Map(component => (found.Id, component, state))
                            : [];
                    }).Strict();
                Seq<(GripReference Grip, ObjectSelection State)> grips = toSeq(held.Grips.OfType<GripObject>())
                    .Choose(static grip => {
                        ObjectSelection state = ObjectSelection.Of(grip);
                        return state.On ? GripReference.Of(grip).Map(reference => (reference, state)) : None;
                    }).Strict();
                return Of(objects, subObjects, grips);
            })
            .OnMainThread;

    public static IO<SelectionSummary> Any(RhinoDoc doc)
        => IO.lift(() => doc.Objects.AnySelectedObjects(out bool referenceObject, out bool referenceBlock)
            ? new SelectionSummary(Any: true, referenceObject, referenceBlock)
            : new SelectionSummary(Any: false, ReferenceObject: false, ReferenceBlock: false)).OnMainThread;

    public static IO<int> Count(RhinoDoc doc, bool checkSubObjects = false)
        => IO.lift(() => checked((int)doc.Objects.GetSelectedObjectCount(checkSubObjects))).OnMainThread;

    public static IO<ObjectType> Types(RhinoDoc doc)
        => IO.lift(doc.Objects.GetSelectedObjectTypes).OnMainThread;

    // --- [WRITES]

    public IO<Unit> Select(RhinoDoc doc, SelectionChange change)
        => (from resolved in IO.lift(() => Resolve(doc))
            from prior in Read(doc)
            from applied in (
                from objects in IO.lift(Fin<Unit> () => {
                    Seq<IGrouping<ObjectSelection, Guid>> batches = toSeq(Objects.GroupBy(row => change.Applied(row.State), static row => row.Id)).Strict();
                    if (batches.IsEmpty) {
                        if (change.Clears) _ = doc.Objects.UnselectAll();
                        return unit;
                    }

                    if (change.Clears) {
                        IGrouping<ObjectSelection, Guid> first = batches[0];
                        Guid[] firstIds = [.. first.Distinct()];
                        int firstCount = first.Key.On
                            ? doc.Objects.SetSelectedObjects(firstIds, syncHighlight: true, first.Key.PersistentSelect,
                                ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true)
                            : ignore(doc.Objects.UnselectAll()).Return(0);
                        Fin<Unit> firstResult = Fault.Unless(
                            !first.Key.On || firstCount == firstIds.Length || firstIds.All(id => resolved.Objects.TryGetValue(id, out RhinoObject? found) && ObjectSelection.Of(found) == first.Key),
                            RhinoReason.Declined, (first.Key, Accepted: firstCount, Expected: firstIds.Length), 0);
                        return firstResult.Bind(_ => Calls.Each(batches.Tail, (batch, index) => SelectBatch(doc, resolved.Objects, batch, index + 1)).Map(static _ => unit));
                    }

                    return Calls.Each(batches, (batch, index) => SelectBatch(doc, resolved.Objects, batch, index)).Map(static _ => unit);
                })
                from grips in resolved.Grips.IsEmpty
                    ? unitIO
                    : IO.lift(() => Calls.Each(
                        toSeq(resolved.Grips.GroupBy(row => change.Applied(GripStates.Find(row.Reference).IfNone(ObjectSelection.Persistent)), static row => row.Grip)).Strict(),
                        (batch, index) => {
                            Seq<GripObject> items = toSeq(batch).Strict();
                            int count = doc.Objects.SelectGrips(items, batch.Key.On, syncHighlight: true, batch.Key.PersistentSelect);
                            return Fault.Unless(count == items.Count || items.ForAll(grip => ObjectSelection.Of(grip) == batch.Key),
                                RhinoReason.Declined, (Grips, batch.Key, Accepted: count), index);
                        })).Map(unit)
                from components in SubObjects.IsEmpty
                    ? unitIO
                    : IO.lift(() => Calls.Each(SubObjects, (row, index) => {
                        ObjectSelection wanted = change.Applied(SubObjectStates.Find(row).IfNone(ObjectSelection.Persistent));
                        int answer = resolved.Objects[row.ObjectId].SelectSubObject(row.Component, wanted.On, syncHighlight: true, wanted.PersistentSelect);
                        return Fault.Unless(answer == wanted.Key || (wanted.On && answer > 0), RhinoReason.Declined, (row.ObjectId, row.Component, answer), index);
                    })).Map(unit)
                select unit)
                | @catch(error => IO.lift(() => {
                    _ = doc.Objects.UnselectAll();
                    foreach (IGrouping<ObjectSelection, Guid> batch in prior.Objects.GroupBy(static row => row.State, static row => row.Id)) {
                        Guid[] ids = [.. batch.Distinct().Where(id => doc.Objects.FindId(id) is not null)];
                        if (ids.Length > 0)
                            _ = doc.Objects.Select(ids, batch.Key.On, syncHighlight: true, batch.Key.PersistentSelect,
                                ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true);
                    }

                    foreach ((Guid objectId, ComponentIndex component) in prior.SubObjects)
                        if (doc.Objects.FindId(objectId) is { } live) {
                            ObjectSelection state = prior.SubObjectStates.Find((objectId, component)).IfNone(ObjectSelection.Persistent);
                            _ = live.SelectSubObject(component, state.On, syncHighlight: true, state.PersistentSelect);
                        }

                    foreach (IGrouping<ObjectSelection, GripReference> batch in prior.Grips.GroupBy(key => prior.GripStates.Find(key).IfNone(ObjectSelection.Persistent))) {
                        Seq<GripObject> liveGrips = toSeq(batch).Choose(key => Optional(doc.Objects.FindId(key.OwnerId))
                            .Bind(owner => GripReference.Available(owner).Find(row => row.Reference == key).Map(static row => row.Grip))).Strict();
                        if (!liveGrips.IsEmpty)
                            _ = doc.Objects.SelectGrips(liveGrips, batch.Key.On, syncHighlight: true, batch.Key.PersistentSelect);
                    }
                }).MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Unit>(error))
            select applied).OnMainThread;

    private static Fin<Unit> SelectBatch(RhinoDoc doc, FrozenDictionary<Guid, RhinoObject> objects, IGrouping<ObjectSelection, Guid> batch, int index) {
        Guid[] ids = [.. batch.Distinct()];
        int count = doc.Objects.Select(ids, batch.Key.On, syncHighlight: true, batch.Key.PersistentSelect,
            ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true);
        return Fault.Unless(count == ids.Length || ids.All(id => objects.TryGetValue(id, out RhinoObject? found) && ObjectSelection.Of(found) == batch.Key),
            RhinoReason.Declined, (batch.Key, Accepted: count, Expected: ids.Length), index);
    }

    private Fin<(FrozenDictionary<Guid, RhinoObject> Objects, Seq<(GripReference Reference, GripObject Grip)> Grips)> Resolve(RhinoDoc doc) {
        Seq<Guid> ids = (Objects.Map(static row => row.Id) + SubObjects.Map(static row => row.ObjectId) + Grips.Map(static row => row.OwnerId)).Distinct();
        return Calls.Each(ids, (id, index) => Conversions.Required(doc.Objects.FindId(id), index, id))
            .Bind(found => {
                FrozenDictionary<Guid, RhinoObject> owners = found.ToFrozenDictionary(static owner => owner.Id);
                FrozenDictionary<GripReference, GripObject> available = Grips.Map(static row => row.OwnerId).Distinct()
                    .Bind(id => GripReference.Available(owners[id])).ToFrozenDictionary(static row => row.Reference, static row => row.Grip);
                return Calls.Each(Grips, (key, index) => available.TryGetValue(key, out GripObject? grip)
                        ? Fin.Succ((Reference: key, Grip: grip))
                        : Fault.Of(RhinoReason.Missing, key, index))
                    .Map(grips => (owners, toSeq(grips.DistinctBy(static row => row.Grip.RuntimeSerialNumber)).Strict()));
            });
    }

    public static IO<Selection> Invert(RhinoDoc doc, Option<ObjectTarget> scope = default)
        => (from candidates in scope.IfNone(static () => new ObjectTarget.All(new ObjectEnumeratorSettings {
            NormalObjects = true,
            LockedObjects = false,
            HiddenObjects = false,
            ReferenceObjects = true,
            IncludeLights = true,
            IncludeMarkups = true,
        })).In(doc)
            let unselected = candidates.Filter(static found => found.IsSelected(checkSubObjects: false) is 0).Map(static found => found.Id).Distinct().Strict()
            let next = OfObjects(unselected, ObjectSelection.Persistent)
            from applied in next.Select(doc, SelectionChange.Replaced)
            select next).OnMainThread;

    public static IO<Unit> Highlight(RhinoDoc doc, Seq<(Guid ObjectId, ComponentIndex Component)> parts, bool active)
        => IO.lift(() => Calls.Each(parts, (part, index) =>
            from owner in Conversions.Required(doc.Objects.FindId(part.ObjectId), index, subject: part.ObjectId)
            from highlighted in Fault.Unless(owner.HighlightSubObject(part.Component, active) == active, RhinoReason.Declined, part.Component, index)
            select unit)).Map(static _ => unit).OnMainThread;

    public static IO<Seq<Guid>> Highlight(RhinoDoc doc, ObjectTarget target, bool active)
        => target.Each(doc, found => found.Highlight(active) == active);

    // --- [NAMED_SELECTIONS]

    public static IO<Seq<string>> NamedNames(RhinoDoc doc) => IO.lift(() => toSeq(doc.NamedSelections.Names)).OnMainThread;

    public static IO<Unit> SaveNamed(RhinoDoc doc, string name, Option<Selection> selection = default)
        => selection.Match(
            Some: held => WithObjRefs(doc, held, refs => Calls.Accepted(() => doc.NamedSelections.Save(name, refs))),
            None: () => Calls.Accepted(() => doc.NamedSelections.Save(name))).OnMainThread;

    public static IO<Unit> AppendNamed(RhinoDoc doc, string name, Option<Selection> selection = default)
        => selection.Match(
            Some: held => WithObjRefs(doc, held, refs => Calls.Accepted(() => doc.NamedSelections.Append(name, refs))),
            None: () => Calls.Accepted(() => doc.NamedSelections.Append(name))).OnMainThread;

    public static IO<Selection> ReadNamed(RhinoDoc doc, string name)
        => Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(name)))).Map(static refs => {
            Seq<(Guid Id, ObjectSelection State)> objects = refs
                .Filter(static item => item.GeometryComponentIndex.IsUnset() && item.Object() is not GripObject)
                .Map(static item => (item.ObjectId, ObjectSelection.Persistent))
                .Distinct()
                .Strict();
            Seq<(Guid ObjectId, ComponentIndex Component, ObjectSelection State)> subObjects = refs
                .Filter(static item => !item.GeometryComponentIndex.IsUnset())
                .Map(static item => (item.ObjectId, item.GeometryComponentIndex, ObjectSelection.Persistent))
                .Distinct()
                .Strict();
            Seq<(GripReference Grip, ObjectSelection State)> grips = refs
                .Choose(static item => item.Object() is GripObject grip ? GripReference.Of(grip).Map(reference => (reference, ObjectSelection.Persistent)) : None)
                .Distinct()
                .Strict();
            return Of(objects, subObjects, grips);
        }).Bracket().OnMainThread;

    public static IO<int> SelectNamed(RhinoDoc doc, string name)
        => IO.lift(() => doc.NamedSelections.Select(name)).OnMainThread;

    public static IO<Unit> DeleteNamed(RhinoDoc doc, string name)
        => Calls.Accepted(() => doc.NamedSelections.Delete(name)).OnMainThread;

    public static IO<Unit> RenameNamed(RhinoDoc doc, string oldName, string newName)
        => Calls.Accepted(() => doc.NamedSelections.Rename(oldName, newName)).OnMainThread;

    private static IO<Unit> WithObjRefs(RhinoDoc doc, Selection selection, Func<Seq<ObjRef>, IO<Unit>> act)
        => (from resolved in IO.lift(() => selection.Resolve(doc))
            from whole in Scopes.Acquired(IO.lift(() => selection.Objects.Map(row => new ObjRef(doc, row.Id)).Strict()))
            from parts in Scopes.Acquired(IO.lift(() => selection.SubObjects.Map(row => new ObjRef(doc, row.ObjectId, row.Component)).Strict()))
            from grips in Scopes.Acquired(IO.lift(() => resolved.Grips.Map(static row => new ObjRef(row.Grip)).Strict()))
            from done in act((whole + parts + grips).Strict())
            select done).Bracket();
}
