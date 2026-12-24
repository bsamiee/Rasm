using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class CustomObjectDefinition<T>(
    DictionaryCodec<T> codec, Func<Conditions, T, IO<GeometryBase>> build, Func<T, Transform, Fin<T>> transformed) where T : notnull {
    private sealed record CachedState(uint SerialNumber, uint UserDictSerial, uint StoredSerial, int GeometryStamp, T Value);

    private sealed record Assembly(Group Group, Seq<RhinoObject> Members);

    private sealed record Copy(Guid Source, Guid Root, Guid Turn);

    private sealed record CopyTransform(uint Serial, Guid Id, FrozenDictionary<Guid, Guid> Owners);

    private sealed record CopyTurn(Option<CopyTransform> Transform, Set<uint> Objects);

    private const string GeometryStamp = nameof(GeometryStamp);
    private const string PartCount = nameof(PartCount);
    private const string PartIndex = nameof(PartIndex);
    private const string Family = nameof(Family);
    private const string Duplication = nameof(Duplication);
    private const string Movement = nameof(Movement);
    private const string TransformRefusal = nameof(TransformRefusal);

    private readonly ConditionalWeakTable<RhinoObject, CachedState> _cache = [];
    private readonly object _copies = new();
    private readonly Atom<(uint Document, Seq<Guid> Roots)> _copiedGroups = Atom((0u, Seq<Guid>()));

    public DictionaryCodec<T> Codec { get; } = codec;

    public Func<T, Transform, Fin<T>> Transformed { get; } = transformed;

    public required Func<GeometryBase, Fin<RhinoObject>> Shell { get; init; }

    public Option<Func<Conditions, T, Fin<T>>> Accept { get; init; }

    public Option<Func<Conditions, T, IO<Seq<GeometryBase>>>> Parts { get; init; }

    public Option<Func<T, SpaceMorph, Fin<T>>> Morphed { get; init; }

    public required (string Singular, string Plural) Description { get; init; }

    public Option<Func<T, DrawEventArgs, IO<Unit>>> Drawn { get; init; }

    public Option<Func<T, PickContext, IO<Seq<ObjRef>>>> Picked { get; init; }

    public Option<Func<RhinoObject, RhinoDoc, IO<Unit>>> Added { get; init; }

    public Option<Func<RhinoObject, RhinoDoc, IO<Unit>>> Deleted { get; init; }

    public Option<Func<RhinoObject, IO<Unit>>> SelectionChanged { get; init; }

    // --- [READS]

    public bool HasState(RhinoObject owner) => Stored(owner.Geometry).Exists(static stored => Count(stored) > 0);

    public bool IsDetached(RhinoObject owner) => Stored(owner.Geometry).Exists(static stored => stored.ContainsKey(TransformRefusal));

    public Fin<T> State(RhinoObject owner) {
        GeometryBase geometry = owner.Geometry;
        return from entry in StoredEntry(geometry).Filter(static pair => Count(pair.Stored) > 0).ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))
               from editable in Fault.Unless(!entry.Stored.TryGetString(TransformRefusal, out string reason), RhinoReason.Unsupported, (owner.Id, reason))
               let stamp = Stamp(geometry)
               from current in Fault.Unless(Current(stamp, entry.Stored) && Intact(owner, entry.Stored), RhinoReason.Mismatched, owner.Id)
               let serial = owner.RuntimeSerialNumber
               let userDictSerial = entry.UserDict.ChangeSerialNumber
               let storedSerial = entry.Stored.ChangeSerialNumber
               from state in _cache.TryGetValue(owner, out CachedState? cached)
                   && cached.SerialNumber == serial
                   && cached.UserDictSerial == userDictSerial
                   && cached.StoredSerial == storedSerial
                   && cached.GeometryStamp == stamp
                   ? cached.Value
                   : Decoded(entry.Stored).Map(decoded => {
                       _cache.AddOrUpdate(owner, new CachedState(serial, userDictSerial, storedSerial, stamp, decoded));
                       return decoded;
                   })
               select state;
    }

    public IO<Seq<(RhinoObject Owner, T State)>> FindAll(RhinoDoc doc)
        => ObjectTarget.All.Every(ObjectType.AnyObject).In(doc)
            .Map(found => found.Filter(owner => !owner.IsInstanceDefinitionGeometry && HasState(owner))
                .Choose(owner => State(owner).ToOption().Map(state => (Owner: owner, State: state))).Strict())
            .OnMainThread;

    public StateReading<Seq<(RhinoObject Owner, T State)>> States(RhinoDoc doc) {
        StateReading<HashMap<Guid, T>> indexed = Index.State(doc);
        return new(indexed.Read.Map(rows => toSeq(rows.AsIterable()).Choose(row =>
            CurrentOwner(doc, row.Key).Map(owner => (Owner: owner, State: row.Value))).Strict()).OnMainThread, indexed.Changed);
    }

    private ReadModel<HashMap<Guid, T>> Index
        => field ??= new ReadModel<HashMap<Guid, T>>(HostEvent.Empty<uint>(),
            doc => FindAll(doc).Map(static rows => toHashMap(rows.Map(static row => (row.Owner.Id, row.State))))) {
            Updates = IndexUpdates,
        };

    private HostEvent<Func<HashMap<Guid, T>, IO<HashMap<Guid, T>>>> IndexUpdates(RhinoDoc doc) {
        HostEvent<RhinoObjectEventArgs> lifecycle = Seq(DocumentEvents.ObjectAdded, DocumentEvents.ObjectDeleted,
            DocumentEvents.ObjectUndeleted, DocumentEvents.ObjectPurged)
            .Fold(HostEvent.Empty<RhinoObjectEventArgs>(), (events, change) => events + change.WithHeadless().In(doc));
        HostEvent<Seq<Guid>> changed = lifecycle.Choose(args => Some(Affected(args.TheObject).Add(args.ObjectId)))
            + DocumentEvents.ObjectReplacing.WithHeadless().In(doc).Choose(args => Some(Affected(args.OldRhinoObject) + Affected(args.NewRhinoObject)))
            + DocumentEvents.ObjectReplaced.WithHeadless().In(doc).Choose(static args => Some(Seq(args.Deleted.Id, args.Added.Id)))
            + DocumentEvents.UserDataTransformed.WithHeadless().In(doc).Choose(args => Some(Affected(args.Owner)))
            + DocumentEvents.AttributesChanged.In(doc).Choose(args => Some(Affected(args.RhinoObject)
                + Conversions.Rows(args.OldAttributes?.GetGroupList()).Bind(GroupRoots)))
            + DocumentEvents.GroupsChanged.In(doc).Choose(args => Some(GroupRoots(args.GroupIndex)
                + Seq(args.OldState?.Name, args.NewState?.Name).Choose(GroupOwner))) + CopiedGroups(doc);
        return changed.Choose(ids => Some((HashMap<Guid, T> state) => IO.lift(() => ids.Filter(static id => id != Guid.Empty).Distinct().Fold(state, Refresh))));

        Seq<Guid> Affected(RhinoObject? owner)
            => Optional(owner).Map(held => Groups(doc, held).Bind(group => GroupRoots(group.Index)).Add(held.Id)).IfNone([]);

        Seq<Guid> GroupRoots(int index) => GroupMembers(doc, index).Filter(HasState).Map(static root => root.Id);

        HashMap<Guid, T> Refresh(HashMap<Guid, T> state, Guid id)
            => CurrentOwner(doc, id).Filter(HasState).Bind(owner => State(owner).ToOption()).Match(
                Some: value => state.AddOrUpdate(id, value),
                None: () => state.Remove(id));
    }

    private static Option<RhinoObject> CurrentOwner(RhinoDoc doc, Guid id)
        => Optional(doc.Objects.FindId(id)).Filter(static owner => !owner.IsDeleted && !owner.IsInstanceDefinitionGeometry);

    public Seq<Guid> ObjectIds(RhinoObject owner)
        => Stored(owner.Geometry).Bind(stored => Multipart(owner, stored))
            .Map(static assembly => assembly.Members.Map(static member => member.Id)).IfNone(() => Seq(owner.Id));

    public Option<RhinoObject> OwnerOf(RhinoObject member)
        => Stored(member.Geometry).Bind(stored => Count(stored) > 0 ? Some(member)
            : member.Document is { } doc
                ? UniqueRoot(toSeq(Groups(doc, member).Bind(group => GroupMembers(doc, group.Index)).DistinctBy(static candidate => candidate.Id))
                    .Filter(candidate => Stored(candidate.Geometry).Bind(root => Multipart(candidate, root))
                        .Exists(assembly => assembly.Members.Exists(held => held.Id == member.Id))))
                : None);

    private Option<Guid> GroupOwner(string? name) {
        string prefix = $"{Codec.Name} ";
        return name?.StartsWith(prefix, StringComparison.Ordinal) is true && Guid.TryParseExact(name.AsSpan(prefix.Length), "N", out Guid id) ? Some(id) : None;
    }

    // --- [SOURCES]

    public StateSource<T> Selected(RhinoDoc doc, Option<Guid> first = default) => Sourced(doc, first, static (_, state) => state, static held => held);

    public StateSource<(Guid Owner, T State)> Owned(RhinoDoc doc, Option<Guid> first = default)
        => Sourced(doc, first, static (owner, state) => (Owner: owner, State: state), static held => held.State);

    private StateSource<TRow> Sourced<TRow>(RhinoDoc doc, Option<Guid> first, Func<Guid, T, TRow> shown, Func<TRow, T> kept) where TRow : notnull {
        IO<Seq<(Key Identity, RhinoObject Owner, T State)>> selected = new ObjectTarget.Selected(GripTargets.Owners, IncludeSubObjects: true).In(doc)
            .Map(found => toSeq(found.Choose(OwnerOf).DistinctBy(static owner => owner.Id))
                .Choose(owner => State(owner).ToOption().Map(state => (Identity: (Key)new Key.Named(owner.Id.ToString("N")), Owner: owner, State: state))).Strict())
            .Map(owners => first.Match(
                Some: id => {
                    (Seq<(Key, RhinoObject, T)> touched, Seq<(Key, RhinoObject, T)> others) = owners.Partition(row => row.Owner.Id == id);
                    return touched + others;
                },
                None: () => owners)).OnMainThread;
        return StateSource.Keyed(
            selected.Map(owners => owners.Map(row => new Target<TRow>(row.Identity, shown(row.Owner.Id, row.State))).Strict()),
            (DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.ObjectReplaced.In(doc).Signal()
                + DocumentEvents.GroupsChanged.In(doc).Signal() + DocumentEvents.AttributesChanged.In(doc).Signal() + CopiedGroups(doc).Signal()).PerTurn().Signal().Feed,
            commit => Commits.Commit(doc, commit.Name,
                EditTransaction.Run(edit =>
                    from owners in selected
                    from admitted in IO.lift(Fault.Unless(commit.Selection.ForAll(expected => expected.IsSubsetOf(owners.Map(static row => row.Identity))),
                        RhinoReason.Mismatched, commit.Selection))
                    from changed in owners.Filter(row => commit.Selection.ForAll(expected => expected.Contains(row.Identity)))
                        .IterM(row => Changed(doc, row.Owner, row.State, state => commit.Change(row.Identity, shown(row.Owner.Id, state)).Map(kept), edit))
                    select unit),
                new Redraw.AllViews(Deferred: true), echo: true).Map(unit),
            atomic: true);
    }

    // --- [STORAGE]

    private Option<(ArchivableDictionary UserDict, ArchivableDictionary Stored)> StoredEntry(GeometryBase geometry) {
        if (!geometry.HasUserData) return None;
        ArchivableDictionary userDict = geometry.AttachedDictionary;
        return userDict.TryGetDictionary(Codec.Name, out ArchivableDictionary held) ? Some((userDict, held)) : None;
    }

    private Option<ArchivableDictionary> Stored(GeometryBase geometry) => StoredEntry(geometry).Map(static entry => entry.Stored);

    internal void Invalidate(RhinoObject owner) => _ = _cache.Remove(owner);

    private static int Count(ArchivableDictionary stored) => stored.TryGetInteger(PartCount, out int value) ? value : 1;

    private static int Ordinal(ArchivableDictionary stored) => stored.TryGetInteger(PartIndex, out int value) ? value : 0;

    private static Guid FamilyOf(ArchivableDictionary stored) => stored.TryGetGuid(Family, out Guid family) ? family : Guid.Empty;

    private static Transform Track(ArchivableDictionary stored)
        => stored.TryGetValue(Movement, out object value) && value is Transform motion ? motion : Transform.Identity;

    private static int Stamp(GeometryBase geometry)
        => geometry is Point point
            ? unchecked((int)ContentKeys.Of(nameof(Point), hash => hash.Number(point.Location.X).Number(point.Location.Y).Number(point.Location.Z)))
            : unchecked((int)geometry.DataCRC(0));

    private static bool Current(GeometryBase geometry, ArchivableDictionary stored) => Current(Stamp(geometry), stored);

    private static bool Current(int stamp, ArchivableDictionary stored)
        => !stored.ContainsKey(TransformRefusal) && (!stored.TryGetInteger(GeometryStamp, out int held) || held == stamp);

    private string GroupName(Guid owner) => $"{Codec.Name} {owner:N}";

    private static Seq<Group> Groups(RhinoDoc doc, RhinoObject member)
        => Conversions.Rows(member.GetGroupList()).Choose(index => Optional(doc.Groups.FindIndex(index)).Filter(static group => !group.IsDeleted));

    private static Seq<RhinoObject> GroupMembers(RhinoDoc doc, int index)
        => Conversions.Rows(doc.Groups.GroupMembers(index)).Filter(static member => !member.IsDeleted && !member.IsInstanceDefinitionGeometry);

    private static Option<RhinoObject> UniqueRoot(Seq<RhinoObject> roots)
        => roots.Take(2).Strict() is { Count: 1 } only ? only.Head : None;

    private bool Intact(RhinoObject owner, ArchivableDictionary stored) => Count(stored) is 1 || Multipart(owner, stored).IsSome;

    private Option<Assembly> Multipart(RhinoObject owner, ArchivableDictionary stored) {
        return Count(stored) > 1 && owner.Document is { } doc ? Resolved(doc) : None;

        Option<Assembly> Resolved(RhinoDoc doc) {
            Seq<Assembly> groups = Groups(doc, owner).Choose(Located).Strict();
            return groups.Find(assembly => string.Equals(assembly.Group.Name, GroupName(owner.Id), StringComparison.Ordinal))
                || groups.Head.Filter(first => groups.ForAll(candidate => candidate.Members.Map(static member => member.Id).AsEnumerable()
                    .SequenceEqual(first.Members.Map(static member => member.Id))));

            Option<Assembly> Located(Group group) {
                Seq<RhinoObject> members = GroupMembers(doc, group.Index).Strict();
                FrozenSet<Guid> ids = members.Map(static member => member.Id).ToFrozenSet();
                return Complete(owner, stored, members.Filter(member => !Copied(member).Exists(copy => copy.Root == owner.Id || ids.Contains(copy.Source))))
                    .Map(complete => new Assembly(group, complete));
            }
        }
    }

    private Option<Seq<RhinoObject>> Complete(RhinoObject root, ArchivableDictionary stored, Seq<RhinoObject> members) {
        int count = Count(stored);
        Transform movement = Track(stored);
        Guid family = FamilyOf(stored);
        Option<(Guid Root, Guid Turn)> origin = Copied(root).Map(static copy => (copy.Root, copy.Turn));
        Seq<(RhinoObject Member, int Ordinal)> parts = toSeq(members.Choose(member => Stored(member.Geometry).Filter(part =>
                (member.Id == root.Id ? Count(part) == count && Ordinal(part) is 0 : Count(part) is 0)
                && FamilyOf(part) == family && Track(part) == movement && Current(member.Geometry, part)
                && Copied(member).Map(static copy => (copy.Root, copy.Turn)) == origin)
                .Map(part => (Member: member, Ordinal: Ordinal(part))))
            .OrderBy(static row => row.Ordinal)).Strict();
        return Conversions.Present(count > 1 && members.Count == count && parts.Count == count && parts[0].Member.Id == root.Id
            && parts.AsEnumerable().Index().All(static pair => pair.Item.Ordinal == pair.Index), parts.Map(static part => part.Member).Strict());
    }

    private Fin<T> Decoded(ArchivableDictionary stored) => Codec.FromDictionary(stored).Bind(record => record.Present.ToFin(Codec.Refusal(stored)));

    private Fin<Unit> Write(GeometryBase geometry, ArchivableDictionary encoded, int parts, int index, Transform movement, Guid family,
        Option<RhinoObject> owner = default, ArchivableDictionary? prior = null) {
        owner.Iter(Invalidate);
        return Fault.Unless(encoded.Set(GeometryStamp, Stamp(geometry)) && encoded.Set(PartCount, parts) && encoded.Set(PartIndex, index)
            && encoded.Set(Movement, movement) && encoded.Set(Family, family)
            && (prior is null || !prior.TryGetValue(Duplication, out object trace) || (trace is Guid[] ids && encoded.Set(Duplication, ids)))
            && geometry.UserDictionary.Set(Codec.Name, encoded), RhinoReason.Unwritable, Codec.Name);
    }

    // --- [DOCUMENTS]

    public IO<Guid> Add(RhinoDoc doc, T state, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => Commits.Commit(doc, Description.Singular, EditTransaction.Run(edit => Add(doc, state, edit, attributes, history)), new Redraw.Silent())
            .Map(static committed => committed.Value)
            .OnMainThread;

    public IO<Guid> Add(RhinoDoc doc, T state, EditTransaction edit, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => (from made in Scopes.Acquired(ConstructParts(doc, state))
            from owner in Place(doc, made[0], edit, attributes, history)
            from parts in Grouped(doc, owner, made.Tail, edit)
            select owner).Bracket().OnMainThread;

    private IO<Guid> Place(RhinoDoc doc, RhinoObject made, EditTransaction edit, Option<ObjectAttributes> attributes, Option<HistoryRecord> history = default) {
        HistoryRecord? record = history.ValueUnsafe();
        return edit.Apply(
            from styled in IO.lift(() => attributes.Iter(held => made.Attributes = held))
            from added in made switch {
                CustomCurveObject curve => IO.lift(() => doc.Objects.AddRhinoObject(curve, record)),
                CustomMeshObject mesh => IO.lift(() => doc.Objects.AddRhinoObject(mesh, record)),
                CustomBrepObject brep => IO.lift(() => doc.Objects.AddRhinoObject(brep, record)),
                CustomPointObject point => IO.lift(() => doc.Objects.AddRhinoObject(point, record)),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, made.ObjectType)),
            }
            from id in IO.lift(() => Conversions.Present(made.Id).Filter(id => doc.Objects.FindId(id) is not null).ToFin(Fault.Of(RhinoReason.Declined, Codec.Name)))
            select id, id => Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)));
    }

    private IO<Unit> Grouped(RhinoDoc doc, Guid owner, Seq<RhinoObject> parts, EditTransaction edit, Option<Group> prior = default)
        => parts.IsEmpty ? unitIO :
            from attributes in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(owner)?.Attributes.Duplicate()))
            from independent in IO.lift(() => {
                attributes.ObjectId = Guid.Empty;
                attributes.RemoveFromAllGroups();
            })
            from ids in parts.MapM(part => Place(doc, part, edit, Some(attributes)))
            let name = GroupName(owner)
            from existing in IO.lift(() => prior || Optional(doc.Groups.FindName(name))
                .Filter(held => GroupMembers(doc, held.Index).Exists(member => member.Id == owner)))
            from joined in existing.Match(
                Some: held => Calls.Accepted(() => doc.Groups.AddToGroup(held.Index, ids)),
                None: () => AddGroup(doc, Some(name), owner.Cons(ids), edit))
            from members in IO.lift(() => (existing || Optional(doc.Groups.FindName(name)))
                .Map(held => GroupMembers(doc, held.Index)).IfNone([]).Select(static member => member.Id).ToFrozenSet())
            from intact in IO.lift(() => Fault.Unless(members.Contains(owner) && ids.ForAll(members.Contains), RhinoReason.Mismatched, owner))
            select intact;

    private static IO<Unit> AddGroup(RhinoDoc doc, Option<string> name, Seq<Guid> ids, EditTransaction edit)
        => edit.Apply(IO.lift(() => Conversions.Present(name.Match(Some: label => doc.Groups.Add(label, ids), None: () => doc.Groups.Add(ids)))
                .Bind(index => Optional(doc.Groups.FindIndex(index))).Map(static group => group.Id).ToFin(Fault.Of(RhinoReason.Declined, ids))),
            id => Tables.Groups.TryFind(doc, new Tables.ComponentRef<Group>.ById(id)).Bind(found =>
                found.Match(Some: group => Calls.Accepted(() => doc.Groups.Delete(group.Index)), None: () => unitIO))).Map(unit);

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change)
        => Commits.Commit(doc, Description.Singular, EditTransaction.Run(edit => Edit(doc, owner, change, edit)), new Redraw.Silent())
            .Map(static _ => unit)
            .OnMainThread;

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change, EditTransaction edit)
        => IO.lift(() => State(owner)).Bind(held => Changed(doc, owner, held, change, edit)).OnMainThread;

    private IO<Unit> Changed(RhinoDoc doc, RhinoObject owner, T prior, Func<T, Fin<T>> change, EditTransaction edit)
        => IO.lift(() => change(prior)).Bind(next => unless(EqualityComparer<T>.Default.Equals(prior, next), (
            from stored in IO.lift(() => Stored(owner.Geometry).ToFin(Fault.Of(RhinoReason.Missing, owner.Id)))
            let id = owner.Id
            from current in IO.lift(() => Fault.Unless(doc.Objects.FindId(id)?.RuntimeSerialNumber == owner.RuntimeSerialNumber,
                RhinoReason.Taken, id))
            let assembly = Multipart(owner, stored)
            from intact in IO.lift(() => Fault.Unless(Count(stored) is 1 || assembly.IsSome, RhinoReason.Mismatched, id))
            from made in Scopes.Acquired(ConstructParts(doc, next))
            let previous = assembly.Map(static held => held.Members).IfNone(() => Seq(owner))
            from retired in previous.Skip(made.Count).MapM(part => Retire(doc, part, edit))
            from replaced in previous.Zip(made).MapM(pair => Replaced(doc, pair.First, pair.Second, edit))
            from grouped in Grouped(doc, id, made.Skip(previous.Count), edit, assembly.Map(static held => held.Group))
            select grouped).Bracket()).As());

    private IO<Unit> Replaced(RhinoDoc doc, RhinoObject owner, RhinoObject next, EditTransaction edit)
        => from original in edit.Hold(Calls.Copied(owner.Geometry))
           let id = owner.Id
           let priorGrips = GripSet.Of(owner)
           from replaced in edit.Apply(
               ReplaceWithGrips(doc, id, next, priorGrips),
               _ => Scopes.Acquired(IO.lift(() => Shell(original))).Bind(restored => ReplaceWithGrips(doc, id, restored, priorGrips)).Bracket())
           select replaced;

    private static IO<Unit> Retire(RhinoDoc doc, RhinoObject member, EditTransaction edit)
        => from shape in edit.Hold(Calls.Copied(member.Geometry))
           from attributes in edit.Hold(Calls.Of(member.Attributes.Duplicate))
           let serial = member.RuntimeSerialNumber
           let id = member.Id
           from removed in edit.Apply(Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)), _ => Calls.Accepted(() =>
               doc.Objects.Undelete(serial) || doc.Objects.Add(shape, attributes) == id))
           select removed;

    private static IO<Unit> ReplaceWithGrips(RhinoDoc doc, Guid id, RhinoObject made, GripSet priorGrips)
        => use(() => new ObjRef(doc, id)).Bind(target => Calls.Accepted(() => doc.Objects.Replace(target, made))).Bracket()
            >> when(priorGrips is not GripSet.Off && !doc.IsHeadless,
                Grips.Show(doc, new ObjectTarget.Ids([id]), priorGrips).Map(unit) | @catch(static error => !error.Is(Errors.Cancelled), static _ => unitIO)).As();

    // --- [CONSTRUCTION]

    public IO<GeometryBase> Build(Conditions conditions, T state)
        => Accepted(conditions, state).Bind(accepted => build(conditions, accepted));

    private IO<T> Accepted(Conditions conditions, T state)
        => IO.lift(() => Accept.Match(Some: accept => accept(conditions, state), None: () => state));

    public IO<RhinoObject> Construct(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => ConstructParts(doc, state, fidelity).Bind(built => IO.lift(() => Fault.Unless(built.Count is 1, RhinoReason.Mismatched, built.Count)
            .Map(_ => built[0]).MapFail(error => Calls.Disposed(built).Return(error))));

    private IO<Seq<RhinoObject>> ConstructParts(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => (from tolerances in Tolerances.Read(doc, Space.Model)
            let conditions = fidelity.Fold(new Conditions(tolerances), static (current, held) => current with { Fidelity = held })
            from accepted in Accepted(conditions, state)
            from encoded in IO.lift(() => Codec.ToDictionary(accepted))
            from shapes in Scopes.Acquired(Parts.Match(Some: parts => parts(conditions, accepted), None: () => build(conditions, accepted).Map(static shape => Seq(shape))))
            from present in IO.lift(Fault.Unless(!shapes.IsEmpty, RhinoReason.Missing, Codec.Name))
            let identity = Guid.NewGuid()
            from built in Scopes.Transfer(shapes.Map((geometry, index) => Scopes.Transfer(IO.lift(() => Shell(geometry)), owner =>
                IO.lift(() => Write(owner.Geometry, index is 0 ? encoded : new ArchivableDictionary(), index is 0 ? shapes.Count : 0,
                    index, Transform.Identity, identity, Some(owner)))
                    .Map(_ => owner))))
            select built).Bracket();

    // --- [COPIES]

    public IO<Unit> Observe(RhinoDoc doc)
        => Scopes.Attached(
            from index in Index.In(doc)
            let pending = Pending(doc)
            let document = doc.RuntimeSerialNumber
            from before in DocumentEvents.ObjectsTransforming.In(doc).Choose(args => Conversions.Present(args.ObjectsWillBeCopied, args))
                .Subscribe(args => CopyStarted(pending, args))
            from after in HostEvent.Of<RhinoAfterTransformObjectsEventArgs>(static handler => RhinoDoc.AfterTransformObjects += handler,
                static handler => RhinoDoc.AfterTransformObjects -= handler).Subscribe(args =>
                    CopyEnded(pending, document, args.TransformEventId))
            from ended in HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
                .Choose(args => Conversions.Present(args.DocumentRuntimeSerialNumber == document, unit))
                .Subscribe(_ => pending.Value.Transform.Iter(transform => CopyEnded(pending, document, transform.Serial)))
            from restored in DocumentEvents.ObjectUndeleted.WithHeadless().In(doc).Subscribe(args =>
                Optional(args.TheObject).Filter(member => Copied(member).IsSome).Iter(member => QueueCopy(doc, member.RuntimeSerialNumber)))
            select unit);

    private Option<Copy> Copied(RhinoObject member)
        => Stored(member.Geometry).Bind<Copy>(stored => stored.TryGetValue(Duplication, out object trace) && trace is Guid[] { Length: 3 or 6 } birth
            ? birth switch {
                [var source, var root, var turn, ..] when source != member.Id => new Copy(source, root, turn),
                [_, _, _, var source, var root, var turn] when source != member.Id => new Copy(source, root, turn),
                _ => None,
            }
            : None);

    private Option<Guid> SourceRoot(RhinoDoc doc, RhinoObject source, ArchivableDictionary stored)
        => Count(stored) > 0 ? Conversions.Present(source.Id)
            : OwnerOf(source).Map(static root => root.Id) || UniqueRoot(Groups(doc, source)
                .Bind(group => GroupOwner(group.Name).ToSeq()).Distinct()
                .Choose(id => CurrentOwner(doc, id).Filter(root => Stored(root.Geometry)
                    .Exists(held => Count(held) > Ordinal(stored) && FamilyOf(held) == FamilyOf(stored))))).Map(static root => root.Id);

    private Ref<CopyTurn> Pending(RhinoDoc doc)
        => doc.RuntimeData.GetValue(_copies, static _ => Ref(new CopyTurn(None, [])));

    private HostEvent<Seq<Guid>> CopiedGroups(RhinoDoc doc)
        => HostEvent.Of(_copiedGroups).Choose(change => Conversions.Present(change.Document == doc.RuntimeSerialNumber, change.Roots));

    private void CopyStarted(Ref<CopyTurn> pending, RhinoTransformObjectsEventArgs args) {
        Seq<RhinoObject> objects = Conversions.Rows(args.Objects);
        FrozenSet<Guid> selected = objects.Map(static member => member.Id).ToFrozenSet();
        FrozenDictionary<Guid, Guid> complete = objects.Choose(owner => Stored(owner.Geometry).Bind(stored => Multipart(owner, stored)))
            .Filter(assembly => assembly.Members.ForAll(member => selected.Contains(member.Id)))
            .Bind(static assembly => assembly.Members.Map(member => (Member: member.Id, Root: assembly.Members[0].Id)))
            .GroupBy(static row => row.Member).Where(static rows => rows.Skip(1).All(row => row.Root == rows.First().Root))
            .ToFrozenDictionary(static rows => rows.Key, static rows => rows.First().Root);
        CopyTransform transform = new(args.TransformEventId, Guid.NewGuid(), complete);
        _ = Session.Run(pending.Exchange(turn => turn with { Transform = Some(transform) }));
    }

    private Unit CopyEnded(Ref<CopyTurn> pending, uint document, uint serial) {
        return ignore(Session.Run(pending.Exchange(turn => Ended(turn) ? turn with { Transform = None } : turn).Bind(prior =>
            when(Ended(prior) && !prior.Objects.IsEmpty, FlushCopies(pending, document)).As())));

        bool Ended(CopyTurn turn) => turn.Transform.Exists(transform => transform.Serial == serial);
    }

    private Unit QueueCopy(RhinoDoc doc, uint member) {
        Ref<CopyTurn> pending = Pending(doc);
        uint document = doc.RuntimeSerialNumber;
        return ignore(Session.Run(pending.Exchange(turn => turn with { Objects = turn.Objects.Add(member) }).Bind(previous =>
            when(previous.Transform.IsNone && previous.Objects.IsEmpty, FlushCopies(pending, document)).As())));
    }

    private IO<Unit> FlushCopies(Ref<CopyTurn> pending, uint document)
        => MainLoop.Post(pending.Exchange(static turn => turn.Transform.IsNone ? turn with { Objects = [] } : turn).Bind(turn =>
            when(turn.Transform.IsNone && !turn.Objects.IsEmpty, ReconcileCopies(document, turn.Objects)).As()));

    private IO<Unit> ReconcileCopies(uint document, Set<uint> changed)
        => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(document)).Filter(static doc => !doc.IsClosing))
            .Bind(open => open.Traverse(doc => ReconcileCopies(doc, changed)).As()).Map(unit).OnMainThread;

    private IO<Unit> ReconcileCopies(RhinoDoc doc, Set<uint> changed)
        => from found in new ObjectTarget.Serials(toSeq(changed)).In(doc)
           let active = found.Filter(static member => !member.IsDeleted && !member.IsInstanceDefinitionGeometry).Strict()
           let copies = active.Choose(Copied).Strict()
           from repaired in copies.IsEmpty ? unitIO : Repair(doc, active, changed,
               copies.Filter(static copy => copy.Turn != Guid.Empty).Map(static copy => (copy.Root, copy.Turn)).ToFrozenSet())
           select repaired;

    private IO<Unit> Repair(RhinoDoc doc, Seq<RhinoObject> changedObjects, Set<uint> changed, FrozenSet<(Guid Root, Guid Turn)> copies)
        => from current in copies.Count is 0 ? IO.pure(changedObjects) : ObjectTarget.All.Every(ObjectType.AnyObject).In(doc)
           let members = current.Filter(static member => !member.IsDeleted && !member.IsInstanceDefinitionGeometry)
               .Choose(member => Copied(member).Filter(copy => changed.Contains(member.RuntimeSerialNumber) || copies.Contains((copy.Root, copy.Turn)))
                   .Map(copy => (Member: member, Copy: copy))).Strict()
           from isolated in EditTransaction.Run(edit => members.IterM(row => DetachCopy(doc, row.Member, row.Copy, edit))
               >> toSeq(members.Filter(static row => row.Copy.Turn != Guid.Empty)
                   .GroupBy(row => (row.Copy.Root, row.Copy.Turn, Motion: Stored(row.Member.Geometry).Map(Track))))
                   .IterM(batch => GroupCopy(doc, toSeq(batch.Select(static row => row.Member)).Strict(), edit)))
           from refreshed in _copiedGroups.SwapIO(_ => (doc.RuntimeSerialNumber, members.Map(static row => row.Copy.Root)
               .Concat(members.Filter(row => HasState(row.Member)).Map(static row => row.Member.Id)).Distinct().Strict()))
           select unit;

    private IO<Unit> DetachCopy(RhinoDoc doc, RhinoObject member, Copy copy, EditTransaction edit) {
        Seq<int> inherited = Groups(doc, member).Filter(group => GroupOwner(group.Name) == Some(copy.Root)
            || GroupMembers(doc, group.Index).Exists(source => source.Id == copy.Source || source.Id == copy.Root)).Map(static group => group.Index).Strict();
        return when(!inherited.IsEmpty,
            from prior in edit.Hold(Calls.Of(member.Attributes.Duplicate))
            from next in Scopes.Acquired(Calls.Of(prior.Duplicate))
            from separate in IO.lift(() => inherited.Iter(next.RemoveFromGroup))
            from changed in edit.Apply(Calls.Accepted(() => doc.Objects.ModifyAttributes(member, next, quiet: true)),
                _ => Calls.Accepted(() => doc.Objects.ModifyAttributes(member, prior, quiet: true)))
            select changed).As();
    }

    private IO<Unit> GroupCopy(RhinoDoc doc, Seq<RhinoObject> copies, EditTransaction edit) {
        Seq<RhinoObject> ungrouped = copies.Filter(member => Stored(member.Geometry).Exists(stored => Count(stored) is 0
            ? OwnerOf(member).IsNone : Multipart(member, stored).IsNone)).Strict();
        return (from root in UniqueRoot(ungrouped.Filter(HasState))
                from stored in Stored(root.Geometry)
                from members in Complete(root, stored, ungrouped)
                let ids = members.Map(static member => member.Id)
                let name = GroupName(root.Id)
                select AddGroup(doc, Conversions.Present(doc.Groups.FindName(name) is null, name), ids, edit))
            .IfNone(unitIO);
    }

    // --- [CALLBACKS]

    internal Unit Moved(RhinoObject owner, Either<Transform, SpaceMorph> change) {
        Invalidate(owner);
        return Stored(owner.Geometry).Filter(stored => !stored.ContainsKey(TransformRefusal) && (Count(stored) is 0 || stored.Version == Codec.Version)).Iter(stored => {
            Fin<ArchivableDictionary> next = change.Match(
                Left: transform => Count(stored) is 0 ? stored.Clone() : Decoded(stored).Bind(state => Transformed(state, transform)).Bind(Codec.ToDictionary),
                Right: morph => Morphed.Filter(_ => Count(stored) is 1).ToFin(Fault.Of(RhinoReason.Unsupported, morph))
                    .Bind(move => Decoded(stored).Bind(state => move(state, morph))).Bind(Codec.ToDictionary));
            Transform prior = Track(stored);
            Transform movement = change.Match(Left: transform => transform * prior, Right: _ => prior);
            ignore(next.Bind(encoded => Write(owner.Geometry, encoded, Count(stored), Ordinal(stored), movement, FamilyOf(stored), Some(owner), stored)).IfFail(error => {
                ArchivableDictionary detached = stored.Clone();
                ignore(Fault.Unless(detached.Set(TransformRefusal, error.Message) && owner.Geometry.UserDictionary.Set(Codec.Name, detached),
                    RhinoReason.Unwritable, owner.Id).IfFail(static failure => Session.Failed(failure)));
                return (Count(stored) > 0
                    ? ignore(IO.lift(() => RhinoApp.WriteLine(
                        $"The transform changed the {Description.Singular} beyond its editable definition. Undo the transform to restore parametric editing.")).RunSafe())
                    : unit).Return(Session.Failed(error));
            }));
        });
    }

    internal string Named(bool plural) => plural ? Description.Plural : Description.Singular;

    internal void Draw(RhinoObject owner, DrawEventArgs args, Action drawn) {
        drawn();
        _ = Drawn.Iter(draw => ignore(Session.Run(IO.lift(() => State(owner)).Bind(state => draw(state, args)))));
    }

    internal IEnumerable<ObjRef> Pick(RhinoObject owner, PickContext context, Func<IEnumerable<ObjRef>> picked)
        => Picked.IsNone
            ? picked()
            : Picked.Bind(pick => Session.Run(IO.lift(() => State(owner)).Bind(state => pick(state, context))).ToOption())
                .Match(Some: static found => found.AsEnumerable(), None: picked);

    internal void Duplicated(RhinoObject owner, RhinoObject source) {
        Invalidate(owner);
        GeometryBase geometry = source.Geometry;
        Stored(geometry).Iter(stored => {
            if (!stored.ContainsKey(TransformRefusal) && !Current(geometry, stored)) {
                _ = owner.Geometry.UserDictionary.Remove(Codec.Name);
                return;
            }

            ArchivableDictionary copy = stored.Clone();
            if (source.Document is { } doc && (Count(stored) is not 1 || Groups(doc, source).Exists(group => GroupOwner(group.Name) == Some(source.Id)))) {
                Option<CopyTransform> transform = Pending(doc).Value.Transform.Filter(operation => operation.Owners.ContainsKey(source.Id));
                Guid root = transform.Map(operation => operation.Owners[source.Id]).IfNone(() => SourceRoot(doc, source, stored).IfNone(Guid.Empty));
                Guid turn = transform.Map(static operation => operation.Id).IfNone(Guid.Empty);
                Guid[] ancestry = Copied(source).Match<Guid[]>(prior => [source.Id, root, turn, prior.Source, prior.Root, prior.Turn], () => [source.Id, root, turn]);
                ignore(Fault.Unless(copy.Set(Duplication, ancestry) && owner.Geometry.UserDictionary.Set(Codec.Name, copy),
                    RhinoReason.Unwritable, source.Id).Map(_ => QueueCopy(doc, owner.RuntimeSerialNumber)).IfFail(static error => Session.Failed(error)));
                return;
            }

            _ = owner.Geometry.UserDictionary.Set(Codec.Name, copy);
        });
    }

    internal void AddedToDocument(RhinoObject owner, RhinoDoc doc, Action added) {
        added();
        Stored(owner.Geometry).Filter(static stored => stored.ContainsKey(Duplication)).Iter(_ => QueueCopy(doc, owner.RuntimeSerialNumber));
        Added.Iter(onAdded => ignore(Session.Run(onAdded(owner, doc))));
    }

    internal void DeletedFromDocument(RhinoObject owner, RhinoDoc doc, Action deleted) {
        Invalidate(owner);
        Deleted.Iter(onDeleted => ignore(Session.Run(onDeleted(owner, doc))));
        deleted();
    }

    internal void SelectionUpdated(RhinoObject owner, Action updated) {
        updated();
        SelectionChanged.Iter(onChanged => ignore(Session.Run(onChanged(owner))));
    }
}
