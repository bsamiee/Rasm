using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    One object of those a custom object is made of. Its key names it for as long as the custom object lives, and the first part holds the whole.
    An edit builds and writes a part only where the numbers that shape it differ, so the others keep their ID, attributes, material and data
    """)]
public sealed record ObjectPart(Key Key, Seq<double> Measures, IO<GeometryBase> Geometry) {
    [Description("Name and data of its own, over the attributes it takes from the custom object")]
    public Option<Func<ObjectAttributes, Fin<Unit>>> Dress { get; init; }

    internal bool Matches(ObjectPart other, double tolerance)
        => Key == other.Key && Measures.Count == other.Measures.Count
            && Measures.Zip(other.Measures).ForAll(pair => double.Abs(pair.First - pair.Second) <= tolerance);
}

public sealed class CustomObjectDefinition<T>(
    DictionaryCodec<T> codec, Func<Conditions, T, IO<GeometryBase>> build, Func<T, Transform, Fin<T>> transformed) where T : notnull {
    private sealed record CachedState(uint SerialNumber, uint UserDictSerial, uint StoredSerial, int GeometryStamp, T Value);

    private sealed record Assembly(Group Group, Seq<RhinoObject> Members);

    private sealed record Copy(Guid Source, Guid Root, Guid Turn);

    private sealed record CopyTransform(uint Serial, Guid Id, FrozenDictionary<Guid, Guid> Owners);

    private sealed record CopyTurn(Option<CopyTransform> Transform, Set<uint> Copies, Set<uint> Deleted) {
        public bool IsIdle => Copies.IsEmpty && Deleted.IsEmpty;
    }

    private sealed record Lineage(Guid Family, Transform Movement, Option<Guid[]> Copies);

    private const double Unmoved = 1e-6;

    private const string GeometryStamp = nameof(GeometryStamp);
    private const string PartCount = nameof(PartCount);
    private const string PartKey = nameof(PartKey);
    private const string Family = nameof(Family);
    private const string Duplication = nameof(Duplication);
    private const string Movement = nameof(Movement);
    private const string Placed = nameof(Placed);
    private const string Corners = nameof(Corners);
    private const string TransformRefusal = nameof(TransformRefusal);

    private readonly ConditionalWeakTable<RhinoObject, CachedState> _cache = [];
    private readonly object _copies = new();
    private readonly Atom<(uint Document, Seq<Guid> Roots)> _copiedGroups = Atom((0u, Seq<Guid>()));

    public DictionaryCodec<T> Codec { get; } = codec;

    public Func<T, Transform, Fin<T>> Transformed { get; } = transformed;

    public required Func<GeometryBase, Fin<RhinoObject>> Shell { get; init; }

    public Option<Func<Conditions, T, Fin<T>>> Accept { get; init; }

    public Option<Func<Conditions, T, Fin<Seq<ObjectPart>>>> Parts { get; init; }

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
               from motion in Since(geometry, stamp, entry.Stored).Filter(_ => Count(entry.Stored) is 1 || Multipart(owner, entry.Stored).IsSome)
                   .ToFin(Fault.Of(RhinoReason.Mismatched, owner.Id))
               let serial = owner.RuntimeSerialNumber
               let userDictSerial = entry.UserDict.ChangeSerialNumber
               let storedSerial = entry.Stored.ChangeSerialNumber
               from state in _cache.TryGetValue(owner, out CachedState? cached)
                   && cached.SerialNumber == serial
                   && cached.UserDictSerial == userDictSerial
                   && cached.StoredSerial == storedSerial
                   && cached.GeometryStamp == stamp
                   ? cached.Value
                   : Decoded(entry.Stored).Bind(decoded => motion.IsIdentity ? decoded : Transformed(decoded, motion)).Map(followed => {
                       _cache.AddOrUpdate(owner, new CachedState(serial, userDictSerial, storedSerial, stamp, followed));
                       return followed;
                   })
               select state;
    }

    public IO<Seq<(RhinoObject Owner, T State)>> FindAll(RhinoDoc doc)
        => ObjectTarget.All.InSpace(ActiveSpace.None).In(doc)
            .Map(found => found.Filter(HasState)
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
        HostEvent<ObjectTableChange> lifecycle = Seq(DocumentEvents.ObjectAdded, DocumentEvents.ObjectDeleted,
            DocumentEvents.ObjectUndeleted, DocumentEvents.ObjectPurged)
            .Fold(HostEvent.Empty<ObjectTableChange>(), (events, change) => events + change.In(doc));
        HostEvent<Seq<Guid>> changed = lifecycle.Choose(args => Some(args.TheObject is null ? Seq(args.ObjectId) : Affected(args.TheObject)))
            + DocumentEvents.ObjectReplacing.In(doc).Choose(args => Some(Affected(args.OldRhinoObject) + Affected(args.NewRhinoObject)))
            + DocumentEvents.ObjectReplaced.In(doc).Choose(args => Some(args.Added.Find().Match(Some: Affected, None: () => Seq(args.Deleted.Id, args.Added.Id))))
            + DocumentEvents.UserDataTransformed.In(doc).Choose(args => Some(args.Revision.Find().Match(Some: Affected, None: () => Seq(args.Revision.Id))))
            + DocumentEvents.AttributesChanged.In(doc).Choose(args => Some(Affected(args.RhinoObject)
                + Conversions.Rows(args.OldAttributes?.GetGroupList()).Bind(GroupRoots)))
            + DocumentEvents.GroupsChanged.In(doc).Choose(args => Some(GroupRoots(args.GroupIndex)
                + Seq(args.OldState?.Name, args.NewState?.Name).Choose(GroupOwner))) + CopiedGroups(doc);
        Atom<(long Turn, HashMap<Guid, long> Last)> marks = Atom((Turn: 0L, Last: HashMap<Guid, long>()));
        return changed.Choose(ids => {
            Seq<Guid> touched = ids.Filter(static id => id != Guid.Empty).Distinct().Strict();
            long turn = marks.Swap(held => (held.Turn + 1L, touched.Fold(held.Last, (last, id) => last.AddOrUpdate(id, held.Turn + 1L)))).Turn;
            return Conversions.Present(!touched.IsEmpty, (HashMap<Guid, T> state) =>
                IO.lift(() => touched.Filter(id => marks.Value.Last.Find(id) == Some(turn)).Fold(state, Refresh)));
        });

        Seq<Guid> Affected(RhinoObject? owner)
            => Optional(owner).Filter(held => Stored(held.Geometry).IsSome).Map(held => Groups(doc, held).Bind(group => GroupRoots(group.Index)).Add(held.Id)).IfNone([]);

        Seq<Guid> GroupRoots(int index) => Roots(doc, index).Map(static root => root.Id);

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

    public Option<RhinoObject> OwnerOf(RhinoObject member) => OwnersOf(Seq(member)).Head;

    [Description("Owner of each object given, once each, in the order they are met")]
    public Seq<RhinoObject> OwnersOf(Seq<RhinoObject> members) {
        Func<(RhinoDoc Doc, int Group), Seq<(RhinoObject Root, FrozenSet<Guid> Parts)>> held = memoUnsafe(((RhinoDoc Doc, int Group) at) => Roots(at.Doc, at.Group)
            .Choose(root => Stored(root.Geometry).Bind(stored => Multipart(root, stored))
                .Map(assembly => (Root: root, Parts: assembly.Members.Map(static part => part.Id).ToFrozenSet()))).Strict());
        return toSeq(members.Choose(member => Stored(member.Geometry).Bind(stored => Count(stored) > 0 ? Some(member)
            : member.Document is { } doc
                ? UniqueRoot(toSeq(Groups(doc, member).Bind(group => held((doc, group.Index))).Filter(row => row.Parts.Contains(member.Id))
                    .Map(static row => row.Root).DistinctBy(static root => root.Id)))
                : None)).DistinctBy(static owner => owner.Id)).Strict();
    }

    private Seq<RhinoObject> Roots(RhinoDoc doc, int group)
        => Optional(doc.Groups.FindIndex(group)).Bind(held => GroupOwner(held.Name)).Bind(id => CurrentOwner(doc, id))
            .Filter(root => HasState(root) && Conversions.Rows(root.GetGroupList()).Exists(index => index == group)).Match(
                Some: static root => Seq(root),
                None: () => GroupMembers(doc, group).Filter(HasState).Strict());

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
            .Map(found => OwnersOf(found)
                .Choose(owner => State(owner).ToOption().Map(state => (Identity: (Key)new Key.Named(owner.Id.ToString("N")), Owner: owner, State: state))).Strict())
            .Map(owners => first.Match(
                Some: id => {
                    (Seq<(Key, RhinoObject, T)> touched, Seq<(Key, RhinoObject, T)> others) = owners.Partition(row => row.Owner.Id == id);
                    return touched + others;
                },
                None: () => owners)).OnMainThread;
        return new(
            selected.Map(owners => owners.Map(row => new Entry<TRow>(row.Identity, shown(row.Owner.Id, row.State))).Strict()),
            (DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.ObjectReplaced.In(doc).Signal()
                + DocumentEvents.GroupsChanged.In(doc).Signal() + DocumentEvents.AttributesChanged.In(doc).Signal() + CopiedGroups(doc).Signal()).PerTurn().Signal().Feed,
            commit => Commits.Commit(doc, commit.Name,
                (from owners in selected
                 from admitted in IO.lift(Fault.Unless(commit.Selection.ForAll(expected => expected.IsSubsetOf(owners.Map(static row => row.Identity))),
                     RhinoReason.Mismatched, commit.Selection))
                 from writes in owners.Filter(row => commit.Selection.ForAll(expected => expected.Contains(row.Identity)))
                     .ChooseM(row => Staged(doc, row.Owner, row.State, state => commit.Change(row.Identity, shown(row.Owner.Id, state)).Map(kept)))
                 from written in writes.IterM(identity)
                 select written).Bracket(),
                new Redraw.AllViews(Deferred: true), echo: true)) { Atomic = true };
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

    private static string KeyOf(ArchivableDictionary stored) => stored.TryGetString(PartKey, out string key) ? key : "";

    private static Option<Guid[]> Copies(ArchivableDictionary stored)
        => stored.TryGetValue(Duplication, out object trace) && trace is Guid[] birth ? Some(birth) : None;

    private static Guid FamilyOf(ArchivableDictionary stored) => stored.TryGetGuid(Family, out Guid family) ? family : Guid.Empty;

    private static Transform Track(ArchivableDictionary stored)
        => stored.TryGetValue(Movement, out object value) && value is Transform motion ? motion : Transform.Identity;

    private static int Stamp(GeometryBase geometry)
        => geometry is Point point
            ? unchecked((int)ContentKeys.Of(nameof(Point), hash => hash.Number(point.Location.X).Number(point.Location.Y).Number(point.Location.Z)))
            : unchecked((int)geometry.DataCRC(0));

    private static bool Current(int stamp, ArchivableDictionary stored)
        => !stored.ContainsKey(TransformRefusal) && (!stored.TryGetInteger(GeometryStamp, out int held) || held == stamp);

    private static bool Follows(GeometryBase geometry, ArchivableDictionary stored, Transform motion)
        => !stored.ContainsKey(TransformRefusal) && stored.TryGetValue(Corners, out object held) && held is IEnumerable<double> places
            && geometry.KeepsCorners(toSeq(places.Chunk(3)).Map(static at => new Point3d(at[0], at[1], at[2])).Strict(), motion);

    private static Option<Transform> Motion(GeometryBase geometry, ArchivableDictionary stored)
        => geometry.SharedDictionary.Bind(shared => stored.TryGetValue(Placed, out object value) && value is Transform placed && placed.TryGetInverse(out Transform back)
            ? Some(shared.Transform * back) : None).Filter(motion => Follows(geometry, stored, motion));

    private static Option<Transform> Since(GeometryBase geometry, int stamp, ArchivableDictionary stored)
        => Current(stamp, stored) ? Some(Transform.Identity) : Motion(geometry, stored).Filter(static motion => !motion.IsIdentity);

    private string GroupName(Guid owner) => $"{Codec.Name} {owner:N}";

    private static Seq<Group> Groups(RhinoDoc doc, RhinoObject member)
        => Conversions.Rows(member.GetGroupList()).Choose(index => Optional(doc.Groups.FindIndex(index)).Filter(static group => !group.IsDeleted));

    private static Seq<RhinoObject> GroupMembers(RhinoDoc doc, int index)
        => Conversions.Rows(doc.Groups.GroupMembers(index)).Filter(static member => !member.IsDeleted && !member.IsInstanceDefinitionGeometry);

    private static Option<RhinoObject> UniqueRoot(Seq<RhinoObject> roots)
        => roots.Take(2).Strict() is { Count: 1 } only ? only.Head : None;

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
        Option<Transform> since = Since(root.Geometry, Stamp(root.Geometry), stored);
        Guid family = FamilyOf(stored);
        Option<(Guid Root, Guid Turn)> origin = Copied(root).Map(static copy => (copy.Root, copy.Turn));
        Seq<(RhinoObject Member, string Key)> parts = members.Choose(member => Stored(member.Geometry).Filter(part =>
                (member.Id == root.Id ? Count(part) == count : Count(part) is 0)
                && FamilyOf(part) == family && Track(part) == movement
                && since.Exists(motion => motion.IsIdentity ? Current(Stamp(member.Geometry), part) : Follows(member.Geometry, part, motion))
                && Copied(member).Map(static copy => (copy.Root, copy.Turn)) == origin)
                .Map(part => (Member: member, Key: KeyOf(part)))).Strict();
        return Conversions.Present(count > 1 && members.Count == count && parts.Count == count && parts.Exists(part => part.Member.Id == root.Id)
            && parts.Map(static part => part.Key).Distinct().Count == count,
            root.Cons(parts.Map(static part => part.Member).Filter(member => member.Id != root.Id)).Strict());
    }

    private Fin<T> Decoded(ArchivableDictionary stored) => Codec.FromDictionary(stored).Bind(record => record.Present.ToFin(Codec.Refusal(stored)));

    private Fin<Unit> Write(GeometryBase geometry, ArchivableDictionary encoded, int parts, string key, Lineage lineage, RhinoObject owner) {
        Invalidate(owner);
        double[] corners = [.. geometry.Corners.Bind(static at => Seq(at.X, at.Y, at.Z))];
        return Fault.Unless(encoded.Set(GeometryStamp, Stamp(geometry)) && encoded.Set(PartCount, parts) && encoded.Set(PartKey, key)
            && encoded.Set(Placed, geometry.SharedDictionary.Map(static shared => shared.Transform).IfNone(Transform.Identity)) && encoded.Set(Corners, corners)
            && encoded.Set(Movement, lineage.Movement) && encoded.Set(Family, lineage.Family)
            && lineage.Copies.ForAll(birth => encoded.Set(Duplication, birth))
            && geometry.UserDictionary.Set(Codec.Name, encoded), RhinoReason.Unwritable, Codec.Name);
    }

    // --- [DOCUMENTS]

    public IO<Guid> Add(RhinoDoc doc, T state, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => Commits.Commit(doc, Description.Singular,
            (from made in Scopes.Captured(Constructed(doc, state), static rows => rows.Map(static row => row.Made))
             from owner in Place(doc, made[0], attributes, history)
             from parts in Grouped(doc, owner, made.Tail)
             select owner).Bracket(), new Redraw.Silent());

    private IO<Guid> Place(RhinoDoc doc, (ObjectPart Part, RhinoObject Made) row, Option<ObjectAttributes> attributes, Option<HistoryRecord> history = default) {
        HistoryRecord? record = history.ValueUnsafe();
        return from styled in row.Part.Dress.Match(
                   Some: dress => (from held in Scopes.Acquired(Calls.Of(attributes.IfNone(row.Made.Attributes).Duplicate))
                                   from dressed in IO.lift(() => dress(held))
                                   from taken in IO.lift(() => ignore(row.Made.Attributes = held))
                                   select taken).Bracket(),
                   None: () => IO.lift(() => attributes.Iter(held => row.Made.Attributes = held)))
               from added in row.Made switch {
                   CustomCurveObject curve => IO.lift(() => doc.Objects.AddRhinoObject(curve, record)),
                   CustomMeshObject mesh => IO.lift(() => doc.Objects.AddRhinoObject(mesh, record)),
                   CustomBrepObject brep => IO.lift(() => doc.Objects.AddRhinoObject(brep, record)),
                   CustomPointObject point => IO.lift(() => doc.Objects.AddRhinoObject(point, record)),
                   _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, row.Made.ObjectType)),
               }
               from id in IO.lift(() => Conversions.Present(row.Made.Id).Filter(id => doc.Objects.FindId(id) is not null).ToFin(Fault.Of(RhinoReason.Declined, Codec.Name)))
               select id;
    }

    private IO<Unit> Grouped(RhinoDoc doc, Guid owner, Seq<(ObjectPart Part, RhinoObject Made)> parts, Option<Group> prior = default)
        => parts.IsEmpty ? unitIO :
            from attributes in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(owner)?.Attributes.Duplicate()))
            from independent in IO.lift(() => {
                attributes.ObjectId = Guid.Empty;
                attributes.RemoveFromAllGroups();
            })
            from ids in parts.MapM(part => Place(doc, part, Some(attributes)))
            let name = GroupName(owner)
            from existing in IO.lift(() => prior || Optional(doc.Groups.FindName(name))
                .Filter(held => GroupMembers(doc, held.Index).Exists(member => member.Id == owner)))
            from joined in existing.Match(
                Some: held => Calls.Accepted(() => doc.Groups.AddToGroup(held.Index, ids)),
                None: () => AddGroup(doc, Some(name), owner.Cons(ids)))
            from members in IO.lift(() => (existing || Optional(doc.Groups.FindName(name)))
                .Map(held => GroupMembers(doc, held.Index)).IfNone([]).Select(static member => member.Id).ToFrozenSet())
            from intact in IO.lift(() => Fault.Unless(members.Contains(owner) && ids.ForAll(members.Contains), RhinoReason.Mismatched, owner))
            select intact;

    private static IO<Unit> AddGroup(RhinoDoc doc, Option<string> name, Seq<Guid> ids)
        => EditTransaction.Keep(doc, ids)
            >> EditTransaction.Created(
                IO.lift(() => Conversions.Present(name.Match(Some: label => doc.Groups.Add(label, ids), None: () => doc.Groups.Add(ids))).ToFin(Fault.Of(RhinoReason.Declined, ids))),
                index => Calls.Accepted(() => doc.Groups.IsDeleted(index) || doc.Groups.Delete(index))).Map(unit);

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change)
        => Commits.Commit(doc, Description.Singular,
            (from held in IO.lift(() => State(owner))
             from write in Staged(doc, owner, held, change)
             from written in write.IfNone(unitIO)
             select written).Bracket(), new Redraw.Silent());

    private IO<Option<IO<Unit>>> Staged(RhinoDoc doc, RhinoObject owner, T prior, Func<T, Fin<T>> change)
        => IO.lift(() => change(prior)).Bind(next => EqualityComparer<T>.Default.Equals(prior, next)
            ? IO.pure(Option<IO<Unit>>.None)
            : from stored in IO.lift(() => Stored(owner.Geometry).ToFin(Fault.Of(RhinoReason.Missing, owner.Id)))
              let assembly = Multipart(owner, stored)
              from intact in IO.lift(() => Fault.Unless(Count(stored) is 1 || assembly.IsSome, RhinoReason.Mismatched, owner.Id))
              from ready in Readied(doc, next)
              from encoded in IO.lift(() => Codec.ToDictionary(ready.State))
              from before in Parts.IsNone ? IO.pure(Seq<ObjectPart>())
                  : +(Listed(ready.Conditions, prior) | @catch(static error => error.IsExpected && !error.IsCancellation, static _ => IO.pure(Seq<ObjectPart>())))
              from after in Listed(ready.Conditions, ready.State)
              let lineage = new Lineage(FamilyOf(stored), Track(stored), Copies(stored))
              let slack = Unmoved * ready.Conditions.Tolerances.Absolute
              let known = toHashMap(before.Map(static part => (part.Key, part)))
              let kept = fun((ObjectPart part) => known.Find(part.Key).Exists(old => old.Matches(part, slack)))
              let others = assembly.ToSeq().Bind(held => held.Members.Filter(member => member.Id != owner.Id))
                  .Choose(member => Stored(member.Geometry).Map(part => (Key: KeyOf(part), Member: member))).Strict()
              let standing = toHashMap(others)
              from root in Scopes.Acquired(Made(after[0], Some(owner), encoded, after.Count, lineage,
                  still: string.Equals(KeyOf(stored), after[0].Key.Identifier, StringComparison.Ordinal) && kept(after[0])))
              let rest = after.Tail.Map(part => (Part: part, Standing: standing.Find(part.Key.Identifier)))
                  .Filter(row => row.Standing.IsNone || !kept(row.Part)).Strict()
              from made in Scopes.Acquired(Scopes.Transfer(rest.Map(row => Made(row.Part, row.Standing, new ArchivableDictionary(), 0, lineage))))
              let named = toHashSet(after.Tail.Map(static part => part.Key.Identifier))
              select Some(Written(doc, owner, (after[0], root), rest.Zip(made, static (row, held) => (row.Part, row.Standing, Made: held)).Strict(),
                  others.Filter(row => !named.Contains(row.Key)).Map(static row => row.Member).Strict(), assembly.Map(static held => held.Group))));

    private IO<Unit> Written(RhinoDoc doc, RhinoObject owner, (ObjectPart Part, RhinoObject Made) root,
        Seq<(ObjectPart Part, Option<RhinoObject> Standing, RhinoObject Made)> rest, Seq<RhinoObject> retired, Option<Group> assembly)
        => from current in IO.lift(() => Fault.Unless(doc.Objects.FindId(owner.Id)?.RuntimeSerialNumber == owner.RuntimeSerialNumber, RhinoReason.Taken, owner.Id))
           from deleted in retired.IterM(part => Calls.Accepted(() => doc.Objects.Delete(part.Id, quiet: true)))
           from held in Renewed(doc, owner, root.Part, root.Made)
           from replaced in rest.Choose(static row => row.Standing.Map(standing => (Standing: standing, row.Part, row.Made)))
               .IterM(row => Renewed(doc, row.Standing, row.Part, row.Made))
           from grouped in Grouped(doc, owner.Id, rest.Filter(static row => row.Standing.IsNone).Map(static row => (row.Part, row.Made)).Strict(), assembly)
           select grouped;

    private static IO<Unit> Renewed(RhinoDoc doc, RhinoObject standing, ObjectPart part, RhinoObject made)
        => ReplaceWithGrips(doc, standing.Id, made, GripSet.Of(standing)) >> part.Dress.Map(dress =>
            (from held in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(standing.Id)?.Attributes.Duplicate()))
             from dressed in IO.lift(() => dress(held))
             from written in Calls.Accepted(() => doc.Objects.ModifyAttributes(standing.Id, held, quiet: true))
             select written).Bracket()).IfNone(unitIO);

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
        => Constructed(doc, state, fidelity).Bind(built => IO.lift(() => Fault.Unless(built.Count is 1, RhinoReason.Mismatched, built.Count)
            .Map(_ => built[0].Made).MapFail(error => Calls.Disposed(built.Map(static row => row.Made)).Return(error))));

    private IO<Seq<(ObjectPart Part, RhinoObject Made)>> Constructed(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => from ready in Readied(doc, state, fidelity)
           from encoded in IO.lift(() => Codec.ToDictionary(ready.State))
           from listed in Listed(ready.Conditions, ready.State)
           let lineage = new Lineage(Guid.NewGuid(), Transform.Identity, None)
           from made in Scopes.Transfer(listed.Map((part, index) =>
               Made(part, None, index is 0 ? encoded : new ArchivableDictionary(), index is 0 ? listed.Count : 0, lineage)))
           select listed.Zip(made, static (part, held) => (Part: part, Made: held)).Strict();

    private IO<(Conditions Conditions, T State)> Readied(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => from tolerances in Tolerances.Read(doc, Space.Model)
           let conditions = fidelity.Fold(new Conditions(tolerances), static (current, held) => current with { Fidelity = held })
           from accepted in Accepted(conditions, state)
           select (conditions, accepted);

    private IO<Seq<ObjectPart>> Listed(Conditions conditions, T state)
        => Parts.Match(
            Some: parts => IO.lift(() => from listed in parts(conditions, state)
                                         from named in Fault.Unless(!listed.IsEmpty && listed.Map(static part => part.Key).Distinct().Count == listed.Count,
                                             RhinoReason.Mismatched, Codec.Name)
                                         select listed.Strict()),
            None: () => IO.pure(Seq(new ObjectPart(new Key.Ordinal(0u), [], build(conditions, state)))));

    private IO<RhinoObject> Made(ObjectPart part, Option<RhinoObject> standing, ArchivableDictionary encoded, int parts, Lineage lineage, bool still = false)
        => Scopes.Acquired(standing.Filter(_ => still).Match(
                Some: static held => Calls.Copied(held.Geometry, static copy => copy.UserData.Purge()),
                None: () => part.Geometry))
            .Bind(geometry => Scopes.Transfer(IO.lift(() => Shell(geometry)), made =>
                from carried in standing.Map(held => AttachedData.Copy(held.Geometry, made.Geometry)).IfNone(unitIO)
                from stored in IO.lift(() => Write(made.Geometry, encoded, parts, part.Key.Identifier, lineage, made))
                select made)).Bracket();

    // --- [COPIES]

    public IO<Unit> Observe(RhinoDoc doc)
        => Scopes.Attached(
            from index in Index.In(doc)
            from standing in ObjectTarget.All.InSpace(ActiveSpace.None).In(doc)
            let unread = standing.Count(owner => HasState(owner) && State(owner).IsFail)
            from told in when(unread > 0, Said($"{unread} {Named(unread > 1)} can no longer be edited by {(unread is 1 ? "its" : "their")} values. The shape stays as it is")).As()
            from reshaped in index.Changed.Within(change => when(toSeq(change.Before.Keys).Exists(id => !change.After.ContainsKey(id)
                && CurrentOwner(doc, id).Exists(owner => !IsDetached(owner))), Said($"The {Description.Singular} was reshaped by hand and keeps that shape. Undo to edit it by its values again")).As())
            let pending = Pending(doc)
            let document = doc.RuntimeSerialNumber
            from before in DocumentEvents.ObjectsTransforming.In(doc).Choose(args => Conversions.Present(args.ObjectsWillBeCopied, args))
                .Subscribe(args => CopyStarted(pending, args))
            from after in HostEvent.Of<RhinoAfterTransformObjectsEventArgs>(static handler => RhinoDoc.AfterTransformObjects += handler,
                static handler => RhinoDoc.AfterTransformObjects -= handler).Subscribe(args =>
                    CopyEnded(pending, document, args.TransformEventId))
            let finished = HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
                .Choose(args => Conversions.Present(args.DocumentRuntimeSerialNumber == document, args.CommandId))
            from ended in finished.Subscribe(_ => pending.Value.Transform.Iter(transform => CopyEnded(pending, document, transform.Serial)))
            from settled in Commits.Closing(doc).Within(_ => Settled(pending, document))
            from restored in DocumentEvents.ObjectUndeleted.In(doc).Subscribe(args =>
                Optional(args.TheObject).Filter(member => Copied(member).IsSome).Iter(member => QueueCopy(doc, member.RuntimeSerialNumber)))
            select unit);

    private static IO<Unit> Said(string text) => IO.lift(() => RhinoApp.WriteLine(text)).OnMainThread;

    [Description("Groups what an edit copied and puts back parts it deleted alone. In a document under Observe, the undo step of the edit does it as it closes")]
    public IO<Unit> Settled(RhinoDoc doc) => Settled(Pending(doc), doc.RuntimeSerialNumber);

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
                    .Exists(held => Count(held) > 0 && FamilyOf(held) == FamilyOf(stored))))).Map(static root => root.Id);

    private Ref<CopyTurn> Pending(RhinoDoc doc)
        => doc.RuntimeData.GetValue(_copies, static _ => Ref(new CopyTurn(None, [], [])));

    private HostEvent<Seq<Guid>> CopiedGroups(RhinoDoc doc)
        => HostEvent.Of(_copiedGroups).Choose(change => Conversions.Present(change.Document == doc.RuntimeSerialNumber, change.Roots));

    private void CopyStarted(Ref<CopyTurn> pending, TransformedObjects args) {
        Seq<RhinoObject> objects = args.Objects.Choose(static row => row.Find()).Strict();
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
            when(Ended(prior) && !prior.IsIdle, MainLoop.Post(Settled(pending, document))).As())));

        bool Ended(CopyTurn turn) => turn.Transform.Exists(transform => transform.Serial == serial);
    }

    private Unit QueueCopy(RhinoDoc doc, uint member) => Queue(doc, turn => turn with { Copies = turn.Copies.TryAdd(member) });

    private Unit Queue(RhinoDoc doc, Func<CopyTurn, CopyTurn> joined) {
        Ref<CopyTurn> pending = Pending(doc);
        uint document = doc.RuntimeSerialNumber;
        return ignore(Session.Run(pending.Exchange(joined).Bind(previous =>
            when(previous.Transform.IsNone && previous.IsIdle, MainLoop.Post(Settled(pending, document))).As())));
    }

    private IO<Unit> Settled(Ref<CopyTurn> pending, uint document)
        => pending.Exchange(static turn => turn.Transform.IsNone ? turn with { Copies = [], Deleted = [] } : turn).Bind(turn =>
            when(turn.Transform.IsNone && !turn.IsIdle, IO.lift(() => RhinoDoc.Live(document))
                .Bind(open => open.Traverse(doc => ReconcileCopies(doc, turn.Copies) >> PutBack(doc, turn.Deleted)).As()).Map(unit).OnMainThread).As());

    private IO<Unit> PutBack(RhinoDoc doc, Set<uint> deleted) {
        return deleted.IsEmpty ? unitIO : EditTransaction.Joined(doc,
            from returned in toSeq(toSeq(deleted).Choose(Gone).OrderByDescending(static row => Count(row.Stored)))
                .MapM(row => IO.lift(() => Missed(row.Part, row.Stored)).Bind(missed => when(missed,
                    Calls.Accepted(() => doc.Objects.Undelete(row.Part.RuntimeSerialNumber))).As().Map(_ => missed)))
            from told in when(returned.Exists(identity), Said($"Parts of the {Description.Singular} were put back, as it is one object")).As()
            select unit);

        Option<(RhinoObject Part, ArchivableDictionary Stored)> Gone(uint serial)
            => Optional(RhinoObject.FromRuntimeSerialNumber(serial)).Filter(static part => part.IsDeleted)
                .Bind(part => Stored(part.Geometry).Map(stored => (part, stored)));

        bool Missed(RhinoObject part, ArchivableDictionary stored) {
            Seq<ArchivableDictionary> live = toSeq(Groups(doc, part).Bind(group => GroupMembers(doc, group.Index)).DistinctBy(static member => member.Id))
                .Choose(member => Stored(member.Geometry)).Filter(held => FamilyOf(held) == FamilyOf(stored)).Strict();
            return CurrentOwner(doc, part.Id).IsNone && live.ForAll(held => !string.Equals(KeyOf(held), KeyOf(stored), StringComparison.Ordinal))
                && (Count(stored) > 0 ? !live.IsEmpty : live.Exists(root => Count(root) > live.Count));
        }
    }

    private IO<Unit> ReconcileCopies(RhinoDoc doc, Set<uint> changed)
        => changed.IsEmpty ? unitIO : from found in new ObjectTarget.Serials(toSeq(changed)).In(doc)
                                      let active = found.Filter(static member => !member.IsDeleted && !member.IsInstanceDefinitionGeometry).Strict()
                                      let copies = active.Choose(Copied).Strict()
                                      from repaired in copies.IsEmpty ? unitIO : Repair(doc, active, changed,
                                          copies.Filter(static copy => copy.Turn != Guid.Empty).Map(static copy => (copy.Root, copy.Turn)).ToFrozenSet())
                                      select repaired;

    private IO<Unit> Repair(RhinoDoc doc, Seq<RhinoObject> changedObjects, Set<uint> changed, FrozenSet<(Guid Root, Guid Turn)> copies)
        => from current in copies.Count is 0 ? IO.pure(changedObjects) : ObjectTarget.All.InSpace(ActiveSpace.None).In(doc)
           let members = current.Choose(member => Copied(member).Filter(copy => changed.Contains(member.RuntimeSerialNumber) || copies.Contains((copy.Root, copy.Turn)))
                   .Map(copy => (Member: member, Copy: copy))).Strict()
           from isolated in EditTransaction.Joined(doc, members.IterM(row => DetachCopy(doc, row.Member, row.Copy))
               >> toSeq(members.Filter(static row => row.Copy.Turn != Guid.Empty)
                   .GroupBy(row => (row.Copy.Root, row.Copy.Turn, Motion: Stored(row.Member.Geometry).Map(Track))))
                   .IterM(batch => GroupCopy(doc, toSeq(batch.Select(static row => row.Member)).Strict())))
           from refreshed in _copiedGroups.SwapIO(_ => (doc.RuntimeSerialNumber, members.Map(static row => row.Copy.Root)
               .Concat(members.Filter(row => HasState(row.Member)).Map(static row => row.Member.Id)).Distinct().Strict()))
           select unit;

    private IO<Unit> DetachCopy(RhinoDoc doc, RhinoObject member, Copy copy) {
        Seq<int> inherited = Groups(doc, member).Filter(group => GroupOwner(group.Name) == Some(copy.Root)
            || GroupMembers(doc, group.Index).Exists(source => source.Id == copy.Source || source.Id == copy.Root)).Map(static group => group.Index).Strict();
        return when(!inherited.IsEmpty, EditTransaction.Keep(doc, [member.Id]) >>
            (from next in Scopes.Acquired(Calls.Of(member.Attributes.Duplicate))
             from separate in IO.lift(() => inherited.Iter(next.RemoveFromGroup))
             from changed in Calls.Accepted(() => doc.Objects.ModifyAttributes(member, next, quiet: true))
             select changed).Bracket()).As();
    }

    private IO<Unit> GroupCopy(RhinoDoc doc, Seq<RhinoObject> copies) {
        Seq<RhinoObject> ungrouped = copies.Filter(member => Stored(member.Geometry).Exists(stored => Count(stored) is 0
            ? OwnerOf(member).IsNone : Multipart(member, stored).IsNone)).Strict();
        return (from root in UniqueRoot(ungrouped.Filter(HasState))
                from stored in Stored(root.Geometry)
                from members in Complete(root, stored, ungrouped)
                let ids = members.Map(static member => member.Id)
                let name = GroupName(root.Id)
                select AddGroup(doc, Conversions.Present(doc.Groups.FindName(name) is null, name), ids))
            .IfNone(unitIO);
    }

    // --- [CALLBACKS]

    internal Unit Moved(RhinoObject owner, Either<Transform, SpaceMorph> change) {
        Invalidate(owner);
        GeometryBase geometry = owner.Geometry;
        return (from stored in Stored(geometry)
                where !stored.ContainsKey(TransformRefusal) && (Count(stored) is 0 || stored.Version == Codec.Version)
                from since in change.Match(Left: _ => Motion(geometry, stored), Right: static _ => Some(Transform.Identity))
                select (Stored: stored, Since: since)).Iter(held => {
                    (ArchivableDictionary stored, Transform since) = held;
                    Fin<ArchivableDictionary> next = change.Match(
                        Left: _ => Count(stored) is 0 ? stored.Clone() : Decoded(stored).Bind(state => Transformed(state, since)).Bind(Codec.ToDictionary),
                        Right: morph => Morphed.Filter(_ => Count(stored) is 1).ToFin(Fault.Of(RhinoReason.Unsupported, morph))
                            .Bind(move => Decoded(stored).Bind(state => move(state, morph))).Bind(Codec.ToDictionary));
                    Transform prior = Track(stored);
                    Transform movement = change.Match(Left: transform => transform * prior, Right: _ => prior);
                    ignore(next.Bind(encoded => Write(geometry, encoded, Count(stored), KeyOf(stored), new Lineage(FamilyOf(stored), movement, Copies(stored)), owner)).IfFail(error => {
                        ArchivableDictionary detached = stored.Clone();
                        ignore(Fault.Unless(detached.Set(TransformRefusal, error.Message) && geometry.UserDictionary.Set(Codec.Name, detached),
                            RhinoReason.Unwritable, owner.Id).IfFail(static failure => Session.Failed(failure)));
                        return (Count(stored) > 0
                            ? ignore(Said($"The transform changed the {Description.Singular} beyond its editable definition. Undo the transform to restore parametric editing.").RunSafe())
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
            if (!stored.ContainsKey(TransformRefusal) && Since(geometry, Stamp(geometry), stored).IsNone) {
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
        bool parted = doc is { UndoActive: false, RedoActive: false, IsClosing: false } && Stored(owner.Geometry).Exists(static stored => Count(stored) is not 1);
        deleted();
        _ = parted ? Queue(doc, turn => turn with { Deleted = turn.Deleted.TryAdd(owner.RuntimeSerialNumber) }) : unit;
    }

    internal void SelectionUpdated(RhinoObject owner, Action updated) {
        updated();
        SelectionChanged.Iter(onChanged => ignore(Session.Run(onChanged(owner))));
    }
}
