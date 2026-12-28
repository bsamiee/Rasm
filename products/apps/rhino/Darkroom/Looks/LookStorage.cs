using System.Globalization;
using System.Text.Json;
using System.Threading.Channels;
using Darkroom.Grading;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Darkroom.Looks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LookStorage {
    private sealed record StoredLook(Guid Id, string Name, bool Single, EffectChain Effects, Option<LookBasis> Basis = default) {
        public bool Matches(StoredLook other)
            => Id == other.Id && Single == other.Single && string.Equals(Name, other.Name, StringComparison.Ordinal)
                && Look.SameGrade(Effects, other.Effects)
                && Basis.Map(static basis => basis.Look) == other.Basis.Map(static basis => basis.Look)
                && Basis.ForAll(basis => other.Basis.Exists(held => Look.SameGrade(basis.Effects, held.Effects)));

        public static Fin<StoredLook> From(Look look)
            => look switch {
                Look.Stack stack => new StoredLook(look.Id, look.Name, Single: false, stack.Effects, stack.Basis),
                Look.Single single => EffectChain.Validated([single.Effect]).Map(chain => new StoredLook(look.Id, look.Name, Single: true, chain)),
            };

        public Fin<Look> Placed(LookPlace place)
            => Single switch {
                true when Effects is { Effects: [var effect], Unread.IsEmpty: true } => new Look.Single(Id, Name, place, effect),
                true when Effects.Effects.IsEmpty => Fault.Of(FinishingReason.Missing, Id),
                true => Fault.Of(StorageReason.Invalid, Id),
                false => new Look.Stack(Id, Name, place, Effects) { Basis = Basis },
            };
    }

    private sealed record LookFolder(FolderAddress Address) {
        public string Collection => nameof(Looks);

        public static Fin<LookFolder> Of(SettingsLocation location)
            => Scheme.Current.Folder(location).Bind(static root => FolderPath.From(Path.Join(root.To(), "Presets"))).Map(static folder => new LookFolder(new FolderAddress(folder)));
    }

    private sealed record FileLook(string Key, Revision Revision, Look Look);
    private sealed record TierLooks(LookPlace Place, LookFolder Tier, Seq<FileLook> Files) {
        private readonly HashMap<Guid, Seq<FileLook>> _byId = toHashMap(Files.GroupBy(static file => file.Look.Id)
            .Select(static group => (group.Key, toSeq(group).Strict())));

        public Seq<FileLook> Find(Guid id) => _byId.Find(id).IfNone([]);
    }
    private sealed record LookChange(Guid Id, Option<Look> Before, Option<Look> After) {
        public bool Changed => Before != After;
        public Option<Look> BeforeAt(LookPlace place) => Before.Filter(look => look.Place == place);
        public Option<Look> AfterAt(LookPlace place) => After.Filter(look => look.Place == place);
        public LookChange In(LookPlace place) => this with { Before = BeforeAt(place), After = AfterAt(place) };
        public bool Affects(LookPlace place) => Before.Exists(look => look.Place == place) || After.Exists(look => look.Place == place);
        public Seq<Look> Apply(Seq<Look> current)
            => current.Choose(look => look.Id == Id ? After : Some(look)) + (Before.IsNone ? After.ToSeq() : []);
    }
    private sealed record PendingMove(LookFolder Tier, FileLook Source, StoredLook Target);
    private sealed record FileChange(LookFolder Tier, string Key, Option<FileLook> Before, Option<Look> After);
    private sealed record Claims(HashSet<Guid> Ids, HashSet<(LookFolder Tier, string Name)> Names) {
        public bool Overlaps(Claims other) => Ids.Overlaps(other.Ids) || Names.Overlaps(other.Names);
        public Claims Add(Claims other) => new(Ids.Union(other.Ids), Names.Union(other.Names));
    }

    private closed record Publication(uint Serial) {
        internal sealed record Saved(uint Serial, FilePath Path, Seq<PendingMove> Moves) : Publication(Serial);
        internal sealed record Closed(uint Serial) : Publication(Serial);
    }

    private const int FileSchemaVersion = 1;

    private static readonly DictionaryCodec<Seq<StoredLook>> s_document =
        DictionaryCodec.Of(nameof(Looks), FileSchemaVersion, StoreCodec.Json<Seq<StoredLook>>(EffectCatalog.Standard.Info.Options));

    private static readonly StoreCodec<StoredLook> s_file = StoreCodec.Json<StoredLook>(EffectCatalog.Standard.Info.Options);

    private static readonly StoreCodec<EffectChain> s_chain = EffectCatalog.Standard.Info;

    private static readonly Atom<(uint Document, long Revision)> s_edited = Atom((Document: 0u, Revision: 0L));
    private static readonly Atom<long> s_fileChanges = Atom(0L);
    private static readonly Channel<Unit> s_gate = Channel.CreateBounded<Unit>(1);
    private static readonly Atom<HashMap<LookFolder, Seq<FileLook>>> s_seen = Atom(HashMap<LookFolder, Seq<FileLook>>());
    private static readonly Ref<HashMap<LookFolder, Owned<LiveSnapshot<StoredLook>>>> s_watch =
        Ref(HashMap<LookFolder, Owned<LiveSnapshot<StoredLook>>>());
    private static readonly Ref<Claims> s_writing = Ref(new Claims([], []));
    private static readonly Atom<HashMap<(uint Document, Guid Look), PendingMove>> s_moving = Atom(HashMap<(uint Document, Guid Look), PendingMove>());

    // --- [LIBRARY]

    internal static IO<Look> Import(FilePath path)
        => from bytes in IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
           let encoded = new EncodedBytes(CodecKind.Json, bytes)
           from array in IO.lift(() => {
               Utf8JsonReader reader = new(bytes);
               return reader.Read() && reader.TokenType is JsonTokenType.StartArray;
           })
           let id = Guid.CreateVersion7()
           from look in IO.lift(array
               ? s_chain.Decode(encoded).Map<Look>(chain => new Look.Stack(id, Path.GetFileNameWithoutExtension(path.To()), LookPlace.Document, chain))
               : s_file.Decode(encoded).Bind(stored => (stored with { Id = id }).Placed(LookPlace.Document)))
           select look;

    internal static IO<Unit> Export(FilePath path, Look look)
        => IO.lift(StoredLook.From(look)).Bind(stored => FilePublication.Write(path, stored, s_file, FileWriteMode.CreateNew));

    private static IO<Instant> Now => IO.lift(static () => DarkroomPlugIn.Now);

    private static IO<Seq<(LookPlace Place, LookFolder Tier)>> Tiers
        => from user in IO.lift(static () => Session.PlugIn.Bind(static plugIn => LookFolder.Of(new SettingsLocation.User(plugIn))))
           from settings in PlugInSettings.Stored.Read
           let studio = settings.Looks.Map(static folder => new LookFolder(new FolderAddress(folder)))
           select studio.Filter(tier => tier != user).Match(
               Some: tier => Seq((LookPlace.Library, user), (LookPlace.Studio, tier)),
               None: () => Seq((LookPlace.Library, user)));

    internal static IO<LookLibrary> Collected(Seq<Look> documented) {
        return from tiers in Tiers
               from files in tiers.MapM(Files)
               select Collected(tiers, documented, files.Flatten().Map(static row => row.Look));

        static IO<Seq<FileLook>> Files((LookPlace Place, LookFolder Tier) row) {
            IO<Seq<FileLook>> refresh = Serialized(Filed(row.Place, row.Tier).Bind(items => Retained(row.Tier, items)));
            return from observed in Active(row.Tier)
                   from cache in s_seen.ValueIO
                   from rows in observed.Bind(_ => cache.Find(row.Tier)).Match(Some: IO.pure, None: () => AvailableFiles(refresh, cache, row.Tier))
                   select rows;
        }
    }

    private static LookLibrary Collected(Seq<(LookPlace Place, LookFolder Tier)> tiers, Seq<Look> documented, Seq<Look> filed)
        => new(toSeq((StandardLooks.All + documented + filed).DistinctBy(static look => look.Id)).Strict(),
            tiers.Exists(static row => row.Place == LookPlace.Studio));

    internal static Source<Unit> Changes(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return (EffectList.Changed(doc) + HostEvent.Of(s_edited).Choose(change => Conversions.Present(change.Document == serial, unit))
            + HostEvent.Of(s_fileChanges).Signal()).Feed;
    }

    private static IO<Unit> Changed(uint serial) => s_edited.SwapIO(held => (serial, held.Revision + 1)).Map(unit);

    internal static IO<Seq<Look>> Documented(RenderSettingsSource source)
        => RenderSettingsSource.Dictionary(source).Load(s_document)
            .Bind(static stored => IO.lift(stored.IfNone([]).Traverse(static row => row.Placed(LookPlace.Document)).As()));

    private static IO<Option<LiveSnapshot<StoredLook>>> Active(LookFolder tier)
        => IO.lift(() => s_watch.Value.Find(tier)).Bind(found => found.Match(
            Some: static watch => watch.Value.State.Map(state => Conversions.Present(state is not LiveState.Disposed, watch.Value)),
            None: static () => IO.pure(Option<LiveSnapshot<StoredLook>>.None)));

    private static IO<Seq<FileLook>> Filed(LookPlace place, LookFolder tier)
        => Active(tier).Bind(watched => watched.Match(
                Some: held => held.Refresh().Map(static snap => snap.Entries)
                    | @catch(static error => error.Is(Errors.Closed), _ => ReadEntries(tier)),
                None: () => ReadEntries(tier)))
            .Bind(entries => Accepted(place, entries));

    private static IO<Seq<DocumentEntry<StoredLook>>> ReadEntries(LookFolder tier)
        => tier.Address.Use(Now, store => store.Run(FileRecords(tier).ListValues()));

    private static DocumentSet<StoredLook> FileRecords(LookFolder tier)
        => new(tier.Collection, s_file, new SchemaRange(Maximum: FileSchemaVersion), WriteVersion: FileSchemaVersion);

    private static IO<Seq<FileLook>> Accepted(LookPlace place, Seq<DocumentEntry<StoredLook>> entries) {
        (Seq<FileLook> looks, Seq<Error> errors) = entries.Fold((Looks: Seq<FileLook>(), Errors: Seq<Error>()), (state, entry) => entry switch {
            DocumentEntry<StoredLook>.Decoded { Stored: var stored } => stored.Value.Placed(place).Match(
                Succ: look => (state.Looks.Add(new FileLook(stored.Key, stored.Revision, look)), state.Errors),
                Fail: error => (state.Looks, state.Errors.Add(error))),
            DocumentEntry<StoredLook>.Corrupt { Error: var error } => (state.Looks, state.Errors.Add(error)),
            DocumentEntry<StoredLook>.Newer or DocumentEntry<StoredLook>.Older or DocumentEntry<StoredLook>.Missing => state,
        });
        return errors.IterM(SessionFailure).Map(_ => looks);
    }

    // --- [EDITS]

    internal static IO<Unit> Edit(RhinoDoc doc, LookEdit edit, string name)
        => (from serial in OpenDocument(doc)
            from tiers in Tiers
            from documented in Documented(doc)
            from rows in Serialized(Listed(tiers, tolerateUnavailable: true))
            let current = Collected(tiers, documented, rows.Bind(static row => row.Files.Map(static file => file.Look)))
            from next in IO.lift(current.Applied(edit))
            let change = new LookChange(edit.Id, current.Find(edit.Id), next.Find(edit.Id))
            let candidate = edit switch {
                LookEdit.Saved { Look: Look.Stack } or LookEdit.Updated => next.FindStack(edit.Id),
                LookEdit.Saved { Look: Look.Single } or LookEdit.Renamed or LookEdit.Moved or LookEdit.Deleted => None,
            }
            from written in when(change.Changed || candidate.IsSome, WriteChanges(doc, serial, name, candidate, tiers, rows, change)).As()
            select unit).Bracket();

    internal static IO<uint> OpenDocument(RhinoDoc doc)
        => IO.lift(() => Conversions.Present(!doc.IsClosing && RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber) is not null, doc.RuntimeSerialNumber)
            .ToFin(Fault.Of(RhinoReason.Unavailable, doc.RuntimeSerialNumber))).OnMainThread;

    private static IO<Seq<TierLooks>> Listed(Seq<(LookPlace Place, LookFolder Tier)> tiers, bool tolerateUnavailable = false)
        => s_seen.ValueIO.Bind(cache => tiers.MapM(row =>
            (tolerateUnavailable ? AvailableFiles(Filed(row.Place, row.Tier), cache, row.Tier) : Filed(row.Place, row.Tier))
                .Map(files => new TierLooks(row.Place, row.Tier, files))));

    private static IO<Seq<FileLook>> AvailableFiles(IO<Seq<FileLook>> load, HashMap<LookFolder, Seq<FileLook>> cache, LookFolder tier)
        => load | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), error => SessionFailure(error).Map(_ => cache.Find(tier).IfNone([])));

    private static IO<Unit> WriteChanges(RhinoDoc doc, uint serial, string name, Option<Look.Stack> kept,
        Seq<(LookPlace Place, LookFolder Tier)> tiers, Seq<TierLooks> baseline, LookChange change)
        => (from pending in s_moving.ValueIO
            let returning = change.BeforeAt(LookPlace.Document)
                .Bind(_ => change.After.Filter(static look => look.Place != LookPlace.Document))
                .Bind(target => pending.Find((serial, change.Id))
                    .Filter(move => tiers.Find(row => row.Place == target.Place).Exists(row => row.Tier != move.Tier)))
            let destinations = tiers.Filter(row => change.Changed && change.Affects(row.Place)).Strict()
            let affected = destinations + returning.Map(static move => (move.Source.Look.Place, move.Tier)).ToSeq()
            let names = from tier in destinations
                        let placed = change.In(tier.Place)
                        from look in placed.Before.ToSeq() + placed.After.ToSeq()
                        select (tier.Tier, look.Name)
            from claimed in Claim(change.Id, toHashSet(names + returning.Map(static move => (move.Tier, move.Source.Look.Name)).ToSeq()))
            from written in Serialized(
                    from latest in Listed(affected)
                    from planned in IO.lift(latest.Filter(row => destinations.Exists(target => target.Tier == row.Tier))
                        .Traverse(row => FileToChange(baseline, row, pending.Find((serial, change.Id)), change)).As())
                    from retired in IO.lift(returning.Traverse(move => Retired(latest, move)).As().Map(static held => held.Flatten()))
                    from applied in Publish(toSeq((planned.Somes() + retired.ToSeq()).OrderBy(static row => row.After.IsNone)))
                    select applied)
                .Bind(staged => WriteDocument(doc, serial, name, kept, change, baseline)
                    | @catch(StorageFailure.CanReplay, error => Serialized(Revert(staged, error)).Bind(IO.fail<bool>)))
                .Ensuring(when(!affected.IsEmpty, Refreshed(affected, change.Id)).As())
            from changed in Changed(serial)
            from echoed in when(written, IO.lift(() => RhinoApp.WriteLine(name)).OnMainThread).As()
            select unit).Uninterrupted;

    private static IO<Unit> Claim(Guid id, HashSet<(LookFolder Tier, string Name)> names) {
        Claims wanted = new([id], names);
        return Scopes.Acquired(
            s_writing.Exchange(held => held.Overlaps(wanted) ? held : held.Add(wanted))
                .Bind(prior => IO.lift(Fault.Unless(!prior.Overlaps(wanted), StorageReason.Contended, wanted))),
            _ => s_writing.Exchange(held => new Claims(held.Ids.Remove(id), held.Names.Except(names))).Map(unit));
    }

    private static Fin<Option<FileChange>> FileToChange(Seq<TierLooks> baseline, TierLooks tier, Option<PendingMove> pending, LookChange change)
        => from unchanged in Fault.Unless(Version(tier.Find(change.Id)) == Version(baseline.Find(row => row.Tier == tier.Tier)
               .Map(row => row.Find(change.Id)).IfNone([])), StorageReason.Conflict, change.Id)
           let held = tier.Find(change.Id)
           let placed = change.In(tier.Place)
           let before = held.Head
           from unique in Fault.Unless(held.Count <= 1, FinishingReason.Duplicate, change.Id)
           from permitted in Fault.Unless(before.IsNone || placed.Before.IsSome ||
               pending.Exists(move => move.Tier == tier.Tier && Some(move.Source.Revision) == before.Map(static file => file.Revision)), StorageReason.Conflict, change.Id)
           from named in placed.After.Traverse(look => Fault.Unless(!tier.Files.Exists(file => file.Look.Id != look.Id && string.Equals(file.Look.Name, look.Name, StringComparison.Ordinal)),
               FinishingReason.Duplicate, (look.Place, look.Name))).As()
           select Conversions.Present(placed.After.IsSome || (before.IsSome && change.AfterAt(LookPlace.Document).IsNone),
               new FileChange(tier.Tier, before.Map(static file => file.Key).IfNone(() => change.Id.ToString("N", CultureInfo.InvariantCulture)), before, placed.After));

    private static Seq<(string Key, Revision Revision)> Version(Seq<FileLook> files) => files.Map(static row => (row.Key, row.Revision)).Strict();

    private static Fin<Option<FileChange>> Retired(Seq<TierLooks> latest, PendingMove move)
        => latest.Find(row => row.Tier == move.Tier).Map(row => row.Find(move.Source.Look.Id))
            .IfNone([]) switch {
                [] => Option<FileChange>.None,
                [var row] when row.Revision == move.Source.Revision && string.Equals(row.Key, move.Source.Key, StringComparison.Ordinal) =>
                    Some(new FileChange(move.Tier, move.Source.Key, Some(row), None)),
                _ => Fault.Of(StorageReason.Conflict, move.Source.Look.Id),
            };

    private static IO<Seq<IO<Unit>>> Publish(Seq<FileChange> changes)
        => changes.FoldM(Seq<IO<Unit>>(), static (undo, change) => ApplyFile(change)
            .Map(reverse => reverse.Cons(undo))
            | @catch(StorageFailure.CanReplay, error => Revert(undo, error).Bind(IO.fail<Seq<IO<Unit>>>)));

    private static IO<Error> Revert(Seq<IO<Unit>> undo, Error cause)
        => undo.IterM(static reverse => reverse).Map(_ => cause).IfFail(failure =>
            IO.pure<Error>(new StorageFailure(WriteDisposition.Partial, Evidence: null, Error.Many(Seq(cause, failure)))));

    private static IO<IO<Unit>> ApplyFile(FileChange change)
        => Amend(change.Tier, change.Key, change.Before.Map(static prior => prior.Revision), change.After)
            .Map(written => Amend(change.Tier, change.Key, written, change.Before.Map(static prior => prior.Look)).Map(unit));

    private static IO<Option<Revision>> Amend(LookFolder tier, string key, Option<Revision> previous, Option<Look> next)
        => next.Match(
            Some: look => Put(tier, key, look, previous.Map<Precondition>(static revision => new Precondition.Matching(revision))
                .IfNone(static () => new Precondition.Absent())).Map(Some),
            None: () => IO.lift(previous.ToFin(Fault.Of(FinishingReason.Missing, key))).Bind(revision => Delete(tier, key, revision))
                .Map(static _ => Option<Revision>.None));

    private static IO<Revision> Put(LookFolder tier, string key, Look look, Precondition condition)
        => IO.lift(StoredLook.From(look)).Bind(stored => tier.Address.Use(Now, store => store.Run(FileRecords(tier).Put(key, stored, condition))));

    private static IO<Unit> Delete(LookFolder tier, string key, Revision revision)
        => tier.Address.Use(Now, store => store.Run(Document.Delete(tier.Collection, key, Some<Precondition>(new Precondition.Matching(revision)))))
            .Bind(removed => IO.lift(Fault.Unless(removed, StorageReason.NotFound, key)));

    private static IO<bool> WriteDocument(RhinoDoc doc, uint serial, string name, Option<Look.Stack> kept, LookChange change, Seq<TierLooks> files)
        => (from open in OpenDocument(doc)
            let local = change.In(LookPlace.Document)
            from moved in IO.lift(MoveToDocument(change, files))
            from save in local.Changed ? IO.pure(value: true) : Selection(doc, kept).Map(static selected => selected.IsSome)
            from committed in save
                ? Commits.Record(doc, name, RenderSettingsSource.Edit(doc, Step.Write<RenderSettings>(settings => {
                    RenderSettingsSource source = new RenderSettingsSource.Detached(settings);
                    DictionaryOwner dictionary = RenderSettingsSource.Dictionary(source);
                    return from planned in Conversions.Present(local.Changed, source).Traverse(current =>
                               Documented(current).Bind(prior => IO.lift(UpdatedDocument(prior, local)))).As()
                           from selected in Selection(source, kept)
                           from stored in planned.Traverse(rows => dictionary.Save(s_document, rows)).As()
                           from active in selected.Traverse(id => dictionary.Save(DocumentGrade.Active, Some(id))).As()
                           select unit;
                })), redraw: Some<Redraw>(new Redraw.Silent()))
                    .Map(static receipt => receipt.Recording is Recording.Own)
                : IO.pure(change.Changed)
            from tracked in when(local.Changed, s_moving.SwapIO(held => Tracked(held, serial, local, moved)).Map(unit)).As()
            select committed).OnMainThread;

    private static IO<Option<Guid>> Selection(RenderSettingsSource source, Option<Look.Stack> kept)
        => kept.Traverse(look => DocumentGrade.Read(source)
            .Map(snapshot => Conversions.Present(snapshot.ActiveLook != Some(look.Id) && look.Matches(snapshot.Stack), look.Id))).As()
            .Map(static selected => selected.Flatten());

    private static Fin<Seq<StoredLook>> UpdatedDocument(Seq<Look> current, LookChange change)
        => from applicable in Fault.Unless(Equivalent(current.Find(look => look.Id == change.Id), change.Before), StorageReason.Conflict, change.Id)
           let next = change.Apply(current)
           from named in LookLibrary.NamedLooks(next)
           from encoded in next.Traverse(StoredLook.From).As()
           select encoded;

    private static bool Equivalent(Option<Look> left, Option<Look> right)
        => left == right || left.Exists(first => right.Exists(second => StoredLook.From(first).ToOption()
            .Exists(held => StoredLook.From(second).ToOption().Exists(held.Matches))));

    private static Fin<Option<PendingMove>> MoveToDocument(LookChange change, Seq<TierLooks> files)
        => (from target in change.AfterAt(LookPlace.Document)
            from original in change.Before.Filter(static look => look.Place != LookPlace.Document)
            from tier in files.Find(row => row.Place == original.Place)
            from source in tier.Find(original.Id).Head
            select (tier.Tier, Source: source, Target: target))
            .Traverse(row => StoredLook.From(row.Target).Map(stored => new PendingMove(row.Tier, row.Source, stored))).As();

    private static HashMap<(uint Document, Guid Look), PendingMove> Tracked(HashMap<(uint Document, Guid Look), PendingMove> moves,
        uint serial, LookChange change, Option<PendingMove> added)
        => (added || change.AfterAt(LookPlace.Document).Bind(look => moves.Find((serial, change.Id))
                .Bind(move => StoredLook.From(look).ToOption().Map(target => move with { Target = target }))))
            .Match(Some: move => moves.AddOrUpdate((serial, change.Id), move), None: () => moves.Remove((serial, change.Id)));

    // --- [PUBLICATION]

    internal static IO<Unit> Follow
        => from channel in Scopes.Acquired(IO.lift(static () => Channel.CreateUnbounded<Publication>()),
               static saves => IO.lift(() => ignore(saves.Writer.TryComplete())))
           from saved in DocumentEvents.Saved.Choose(static save => save.Path.Filter(_ => save is { Automatic: false, Selected: false }
                   && save.State == Some(WriteState.Succeeded) && save.Destination == Some(SaveDestination.Document)).Map(path => (save.Document, Path: path)))
               .Subscribe(save => Some(s_moving.Value.Filter((key, _) => key.Document == save.Document).Values.ToSeq().Strict())
                   .Filter(static moves => !moves.IsEmpty).Iter(moves => ignore(channel.Writer.TryWrite(new Publication.Saved(save.Document, save.Path, moves)))))
           from closed in DocumentEvents.Closing.WithHeadless().Marks().Subscribe(serial => ignore(channel.Writer.TryWrite(new Publication.Closed(serial))))
           from released in Scopes.Released(Calls.Each(Seq(
               s_moving.SwapIO(static _ => HashMap<(uint, Guid), PendingMove>()).Map(unit),
               s_seen.SwapIO(static _ => HashMap<LookFolder, Seq<FileLook>>()).Map(unit))).Map(unit))
           from watches in Scopes.Released(IO.lift(static () => toSeq(s_watch.Value.Keys))
               .Bind(static tiers => Calls.Each(tiers.Map(static tier => Scopes.Clear(s_watch, tier))).Map(unit)))
           from folders in IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1)))
           from settings in PlugInSettings.Stored.Changed(_ => folders.Post(unit))
           from watching in Scopes.Forked(folders.Source.ReduceIO(unit, static (_, _) => WatchFolders.Map(static _ => Reduced.Continue(unit))))
           from needed in folders.Post(unit)
           from worker in Scopes.Forked(new Source<Publication>(SourceT.lift<IO, Publication>(channel))
               .ReduceIO(unit, (_, notice) => (Published(notice) | @catch(static error => !error.IsCancellation, SessionFailure))
                   .Map(static _ => Reduced.Continue(unit))))
           select unit;

    private static IO<Unit> Published(Publication notice)
        => notice switch {
            Publication.Closed { Serial: var serial } => s_moving.SwapIO(held => held.Filter((key, _) => key.Document != serial)).Map(unit),
            Publication.Saved save =>
                from persisted in new ArchiveHeader(save.Path).Settings(settings => use(IO.lift(() => settings.RenderSettings))
                    .Bind(render => RenderSettingsSource.Dictionary(new RenderSettingsSource.Detached(render)).Load(s_document)).Bracket())
                from completed in Calls.Each(save.Moves.Filter(move => persisted.Exists(looks => looks.Exists(move.Target.Matches)))
                    .Map(move => FinishMove(save.Serial, move)))
                select unit,
        };

    private static IO<Unit> FinishMove(uint serial, PendingMove move)
        => (from claimed in Claim(move.Target.Id, [(move.Tier, move.Source.Look.Name)])
            let key = (serial, move.Target.Id)
            from pending in s_moving.ValueIO.Map(moves => moves.Find(key) == Some(move))
            from retired in when(pending,
                from completed in Serialized(Delete(move.Tier, move.Source.Key, move.Source.Revision)
                    | @catch(static error => StorageReason.NotFound.IsCauseOf(error), static _ => unitIO)
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error), SessionFailure))
                from refreshed in Refreshed(Seq((move.Source.Look.Place, move.Tier)), move.Target.Id)
                from removed in s_moving.SwapIO(held => held.Remove(key))
                select unit).As()
            select unit).Bracket();

    private static IO<Unit> SessionFailure(Error error) => IO.lift(() => Session.Failed(error));

    // --- [OBSERVATION]

    private static IO<Unit> FolderChanged => s_fileChanges.SwapIO(static revision => revision + 1).Map(unit);

    private static IO<Unit> WatchFolders
        => from tiers in Tiers
           let current = s_watch.Value
           let wanted = toHashSet(tiers.Map(static row => row.Tier))
           let retired = toSeq(current.Keys).Filter(tier => !wanted.Contains(tier))
           from starting in tiers.FilterM(static row => Active(row.Tier).Map(static watch => watch.IsNone))
           from changed in when(!retired.IsEmpty || !starting.IsEmpty, Calls.Each(retired.Map(static tier => Scopes.Clear(s_watch, tier))
               + starting.Map(static row => Scopes.Replace(s_watch, row.Tier, WatchingTier(row.Place, row.Tier)).Map(unit)
                   | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), SessionFailure))).Map(unit)
               >> Serialized(s_seen.SwapIO(cache => cache.Filter((tier, _) => wanted.Contains(tier)))).Map(unit) >> FolderChanged).As()
           select unit;

    private static IO<LiveSnapshot<StoredLook>> WatchingTier(LookPlace place, LookFolder tier)
        => Scopes.Started<LiveSnapshot<StoredLook>>(publish => tier.Address.Use(Now, store =>
            ChangeNotice.Snapshot(store, FileRecords(tier)).Using(snapshot =>
                from changes in snapshot.Subscribe()
                from started in Serialized(snapshot.Read.Bind(initial => Accepted(place, initial.Entries)).Bind(files => Retained(tier, files)))
                from ready in publish(snapshot)
                from watched in changes.ReduceIO(unit, (_, next) => (next.State switch {
                    LiveState.Live => Serialized(Reconciled(tier, snapshot.Read.Bind(latest => Accepted(place, latest.Entries))))
                        .Bind(notices => when(!notices.IsEmpty, MainLoop.Post(
                            IO.lift(() => WriteNotices(LocalText.Culture, place, notices)) >> FolderChanged)).As())
                        | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), SessionFailure),
                    LiveState.Reconnecting { Cause: var reconnecting } => SessionFailure(reconnecting),
                    LiveState.Failed { Cause: var failure } => SessionFailure(failure),
                    LiveState.Disposed => unitIO,
                }).Map(static _ => Reduced.Continue(unit)))
                select unit)));

    private static IO<Unit> Refreshed(Seq<(LookPlace Place, LookFolder Tier)> tiers, Guid settled)
        => Serialized(tiers.MapM(tier => Reconciled(tier.Tier, Filed(tier.Place, tier.Tier), Some(settled))
                .Map(notices => (tier.Place, Notices: notices))))
            .Bind(rows => MainLoop.Post(IO.lift(() => rows.Iter(row => WriteNotices(LocalText.Culture, row.Place, row.Notices))) >> FolderChanged))
            | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled),
                static error => SessionFailure(error) >> MainLoop.Post(FolderChanged));

    private static IO<Seq<(string Message, string Name)>> Reconciled(LookFolder tier, IO<Seq<FileLook>> read, Option<Guid> settled = default)
        => from before in s_seen.ValueIO.Map(cache => cache.Find(tier))
           from current in read
           from after in Retained(tier, current, settled)
           select before.Map(prior => Notices(
               prior.Filter(row => settled != Some(row.Look.Id)), after.Filter(row => settled != Some(row.Look.Id)))).IfNone([]);

    private static IO<Seq<FileLook>> Retained(LookFolder tier, Seq<FileLook> current, Option<Guid> settled = default)
        => from writing in IO.lift(() => settled.Fold(s_writing.Value.Ids, static (held, id) => held.Remove(id)))
           from tracked in s_seen.SwapIO(held => held.AddOrUpdate(tier, writing.IsEmpty ? current :
               toSeq((current.Filter(row => !writing.Contains(row.Look.Id))
                   + held.Find(tier).IfNone([]).Filter(row => writing.Contains(row.Look.Id))).OrderBy(static row => row.Key, StringComparer.Ordinal)).Strict()))
           select tracked.Find(tier).IfNone([]);

    private static Seq<(string Message, string Name)> Notices(Seq<FileLook> prior, Seq<FileLook> current) {
        HashMap<Guid, FileLook> before = toHashMap(prior.Map(static row => (row.Look.Id, row)));
        HashSet<Guid> after = toHashSet(current.Map(static row => row.Look.Id));
        return (prior.Filter(row => !after.Contains(row.Look.Id)).Map(static row => ("Notice.Look.ExternalRem", row.Look.Name))
            + current.Choose(row => before.Find(row.Look.Id).Match(
                Some: old => Conversions.Present(!string.Equals(old.Key, row.Key, StringComparison.Ordinal) || old.Revision != row.Revision,
                    (!string.Equals(old.Key, row.Key, StringComparison.Ordinal) || !string.Equals(old.Look.Name, row.Look.Name, StringComparison.Ordinal)
                        ? "Notice.Look.ExternalRen" : "Notice.Look.ExternalUpd", row.Look.Name)),
                None: () => Some(("Notice.Look.ExternalAdd", row.Look.Name))))).Strict();
    }

    private static Unit WriteNotices(CultureInfo culture, LookPlace place, Seq<(string Message, string Name)> notices)
        => notices.Iter(notice => RhinoApp.WriteLine(Wording.Write(culture, notice.Message, ("name", notice.Name), ("place", Wording.Place(place, culture)))));

    private static IO<T> Serialized<T>(IO<T> work)
        => IO.liftVAsync(static scope => s_gate.Writer.WriteAsync(unit, scope.Token).ToUnit())
            .Using(_ => work, static permit => IO.lift(static () => ignore(s_gate.Reader.TryRead(out _))));
}
