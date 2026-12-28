using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using System.Threading.Channels;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing;
using Rasm.Storage;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino;
using UUIDNext;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PresetLibrary<T>(string name, JsonTypeInfo<T> json, StateReading<Seq<PresetLocation<T>>> locations, IO<Instant> now, int version = 1)
    where T : notnull {
    private sealed record Placed(PresetLocation<T> At, PresetRecord Record);

    private sealed record Move(PresetOrigin<T> Source, PresetRecord Target);

    private sealed record FileChange(PresetLocation<T> At, string Key, Option<Preset<T>> Before, Option<PresetRecord> After);

    private sealed record Claims(HashSet<Guid> Ids, HashSet<(PresetLocation<T> At, string Name)> Names) {
        internal bool Overlaps(Claims other) => Ids.Overlaps(other.Ids) || Names.Overlaps(other.Names);

        internal Claims Add(Claims other) => new(Ids.Union(other.Ids), Names.Union(other.Names));

        internal Claims Except(Claims other) => new(Ids.Except(other.Ids), Names.Except(other.Names));
    }

    private sealed record Held {
        internal HashMap<PresetLocation<T>, Seq<Preset<T>>> Listed { get; init; }
        internal HashSet<PresetLocation<T>> Unreachable { get; init; }
        internal Claims Writing { get; init; } = new([], []);
        internal HashMap<(uint Document, Guid Id), Move> Moves { get; init; }
    }

    private static readonly StoreCodec<PresetRecord> s_record = DictionaryCodec.Info<PresetRecord>();

    private readonly DictionaryCodec<Seq<PresetRecord>> _rows = DictionaryCodec.Json<Seq<PresetRecord>>(name, version);
    private readonly DocumentSet<PresetRecord> _files = new(name, s_record, new SchemaRange(version, version), version);
    private readonly Channel<Unit> _gate = Channel.CreateBounded<Unit>(1);
    private readonly Ref<Held> _held = Ref(new Held());
    private readonly Ref<HashMap<PresetLocation<T>, Owned<LiveSnapshot<PresetRecord>>>> _watching = Ref(HashMap<PresetLocation<T>, Owned<LiveSnapshot<PresetRecord>>>());
    private readonly Atom<(long Serial, Seq<(Option<Preset<T>> Before, Option<Preset<T>> After)> Others)> _changes =
        Atom((Serial: 0L, Others: Seq<(Option<Preset<T>> Before, Option<Preset<T>> After)>()));

    // --- [READS]

    public StateReading<Seq<Preset<T>>> Of(Option<RhinoDoc> doc)
        => new(Listed(doc), Source.merge(Seq(locations.Changed, (HostEvent.Of(_changes).Signal() + DocumentsChanged(doc)).Feed)));

    public HostEvent<Seq<(Option<Preset<T>> Before, Option<Preset<T>> After)>> Changed
        => HostEvent.Of(_changes).Choose(static held => Conversions.Present(!held.Others.IsEmpty, held.Others));

    private HostEvent<Unit> DocumentsChanged(Option<RhinoDoc> doc)
        => new(name, deliver => doc.Traverse(open => locations.Read.Bind(places =>
            Documents(places).IterM(place => place.Storage.Changed(open).Subscribe(deliver)))).As().Map(static _ => unit));

    private IO<Seq<Preset<T>>> Listed(Option<RhinoDoc> doc)
        => from places in locations.Read
           from listed in places.MapM(place => Listing(doc, place))
           let rows = listed.Flatten().Strict()
           let documented = toHashSet(rows.Filter(static row => row.Location.Exists(static at => at is PresetLocation<T>.Document)).Map(static row => row.Id).Distinct())
           from held in _held.ValueIO
           select toSeq(rows
               .Filter(row => !documented.Contains(row.Id) || !doc.Bind(open => held.Moves.Find((open.RuntimeSerialNumber, row.Id)))
                   .Exists(move => Some(move.Source.Location) == row.Location))
               .DistinctBy(static row => row.Id)).Strict();

    private IO<Seq<Preset<T>>> Listing(Option<RhinoDoc> doc, PresetLocation<T> place)
        => place switch {
            PresetLocation<T>.Stock { Presets: var presets } => IO.pure(presets.Map(preset => preset with { Location = Some(place) }).Strict()),
            PresetLocation<T>.Document { Storage: var storage } => doc.Match(
                Some: open => Reported(place, Rows(storage.Open(open)).Map(rows => rows.Map(record => Opened(place, record, None)).Strict())),
                None: static () => IO.pure(Seq<Preset<T>>())),
            PresetLocation<T>.User or PresetLocation<T>.Shared =>
                from live in Live(place)
                from held in _held.ValueIO
                from rows in live.Bind(_ => held.Listed.Find(place)).Match(
                    Some: IO.pure,
                    None: () => Reported(place, Serialized(Read(place).Bind(current => Retained(place, current))).Map(static kept => kept.After)))
                select rows,
        };

    private IO<Seq<Preset<T>>> Reported(PresetLocation<T> place, IO<Seq<Preset<T>>> read)
        => read.Bind(rows => _held.Exchange(held => held with { Unreachable = held.Unreachable.Remove(place) }).Map(_ => rows))
            | @catch(Lasting, error =>
                from prior in _held.Exchange(held => held with { Unreachable = held.Unreachable.AddOrUpdate(place) })
                from told in unless(prior.Unreachable.Contains(place), Failed(error)).As()
                select prior.Listed.Find(place).IfNone([]));

    private static Seq<PresetLocation<T>.Document> Documents(Seq<PresetLocation<T>> places) => toSeq(places.OfType<PresetLocation<T>.Document>().Distinct()).Strict();

    // --- [RECORDS]

    private Preset<T> Opened(PresetLocation<T> place, PresetRecord record, Option<(string Key, Revision Revision)> file)
        => Located(new Preset<T>(record.Id, Named(record.Name, record.Id), PresetName.Validated(record.Name).Bind(_ => Decoded(record))), place, Some(record), file);

    private static Preset<T> Unreadable(PresetLocation<T> place, string key, Revision revision, Error error) {
        Guid id = Guid.TryParse(key, CultureInfo.InvariantCulture, out Guid parsed) ? parsed : Uuid.NewNameBased(Guid.Empty, key);
        return Located(new Preset<T>(id, Named(key, id), error), place, None, Some((key, revision)));
    }

    private static PresetName Named(string text, Guid id) => PresetName.Validated(text).IfFail(_ => PresetName.Create(id.ToString("D", CultureInfo.InvariantCulture)));

    private static Preset<T> Located(Preset<T> preset, PresetLocation<T> place, Option<PresetRecord> record, Option<(string Key, Revision Revision)> file)
        => preset with { Location = Some(place), Origin = Some(new PresetOrigin<T>(place, record, file)) };

    private Fin<T> Decoded(PresetRecord record) => DictionaryCodec.Decoded(name, () => record.Value.Deserialize(json));

    private Fin<PresetRecord> Encoded(Preset<T> preset)
        => preset.Value.Match<Fin<PresetRecord>>(
            Succ: value => new PresetRecord(preset.Id, (string)preset.Name, JsonSerializer.SerializeToElement(value, json)),
            Fail: error => preset.Origin.Bind(static origin => origin.Record).Map(record => record with { Name = (string)preset.Name }).ToFin(error));

    private IO<Seq<PresetRecord>> Rows(DictionaryOwner owner) => owner.Load(_rows).Map(static found => found.IfNone([]));

    // --- [FOLDERS]

    private static Fin<FolderAddress> Address(PresetLocation<T> place)
        => place switch {
            PresetLocation<T>.Shared { Folder: var folder } => new FolderAddress(folder),
            PresetLocation<T>.User => from owner in Session.PlugIn
                                      from root in Scheme.Current.Folder(new SettingsLocation.User(owner))
                                      from folder in FolderPath.From(Path.Join(root.To(), nameof(PresetLocation<T>.Stock.Presets)))
                                      select new FolderAddress(folder),
            PresetLocation<T>.Stock or PresetLocation<T>.Document => Fault.Of(RhinoReason.Unwritable, place),
        };

    private IO<TOut> Run<TOut>(PresetLocation<T> place, Operation<TOut> operation)
        => IO.lift(() => Address(place)).Bind(address => address.Use(now, store => store.Run(operation)));

    private IO<Seq<Preset<T>>> Read(PresetLocation<T> place)
        => Live(place).Bind(watched => watched.Match(
                Some: live => live.Refresh().Map(static snapshot => snapshot.Entries) | @catch(static error => error.Is(Errors.Closed), _ => Run(place, _files.ListValues())),
                None: () => Run(place, _files.ListValues())))
            .Map(entries => Entries(place, entries));

    private Seq<Preset<T>> Entries(PresetLocation<T> place, Seq<DocumentEntry<PresetRecord>> entries)
        => Ordered(entries.Choose(entry => entry switch {
            DocumentEntry<PresetRecord>.Decoded { Stored: var stored } => Some(Opened(place, stored.Value, Some((stored.Key, stored.Revision)))),
            DocumentEntry<PresetRecord>.Corrupt { Metadata: var metadata, Error: var error } => Some(Unreadable(place, metadata.Key, metadata.Revision, error)),
            DocumentEntry<PresetRecord>.Newer { Raw: var raw } => Some(Unreadable(place, raw.Key, raw.Revision, Fault.Of(RhinoReason.Unreadable, (raw.Key, raw.SchemaVersion)))),
            DocumentEntry<PresetRecord>.Older { Raw: var raw } => Some(Unreadable(place, raw.Key, raw.Revision, Fault.Of(RhinoReason.Unreadable, (raw.Key, raw.SchemaVersion)))),
            DocumentEntry<PresetRecord>.Missing => None,
        }));

    private static Seq<Preset<T>> Ordered(Seq<Preset<T>> rows)
        => toSeq(rows.OrderBy(static row => (string)row.Name, StringComparer.Create(LocalText.Culture, CompareOptions.NumericOrdering | CompareOptions.IgnoreCase))).Strict();

    // --- [WRITES]

    public IO<Preset<T>> Add(Option<RhinoDoc> doc, PresetName preset, PresetLocation<T> to, T value, Option<string> said = default)
        => IO.lift(static () => Guid.CreateVersion7()).Bind(id => Save(doc, new Preset<T>(id, preset, value) { Location = Some(to) }, said));

    public IO<Preset<T>> Save(Option<RhinoDoc> doc, Preset<T> preset, Option<string> said = default)
        => from to in IO.lift(preset.Location.ToFin(Fault.Of(RhinoReason.Missing, preset.Name)))
           from record in IO.lift(() => Encoded(preset))
           from file in Write(doc, said.IfNone((string)preset.Name), preset.Id, preset.Origin, Some(new Placed(to, record)))
           select Opened(to, record, file);

    public IO<Unit> Delete(Option<RhinoDoc> doc, Preset<T> preset, Option<string> said = default)
        => from origin in IO.lift(preset.Origin.ToFin(Fault.Of(RhinoReason.Unwritable, preset.Name)))
           from written in Write(doc, said.IfNone((string)preset.Name), preset.Id, Some(origin), None)
           select unit;

    public IO<Preset<T>> Import(Option<RhinoDoc> doc, FilePath source, PresetLocation<T> to, Option<string> said = default)
        => from read in FilePublication.Read(source, StoreCodec.Json<JsonElement>(DictionaryCodec.Options))
           from root in IO.lift(read.ToFin(Fault.Of(RhinoReason.Missing, source)))
           let record = DictionaryCodec.Decoded(name, () => root.Deserialize(DictionaryCodec.Info<PresetRecord>()))
               .IfFail(_ => new PresetRecord(Guid.Empty, Path.GetFileNameWithoutExtension(source.To()), root))
           from named in IO.lift(PresetName.Validated(record.Name))
           from value in IO.lift(() => Decoded(record))
           from added in Add(doc, named, to, value, said)
           select added;

    public IO<Unit> Export(Preset<T> preset, FilePath target)
        => IO.lift(() => Encoded(preset)).Bind(record => FilePublication.Write(target, record, s_record, FileWriteMode.CreateNew));

    private IO<Option<(string Key, Revision Revision)>> Write(
        Option<RhinoDoc> doc, string said, Guid id, Option<PresetOrigin<T>> before, Option<Placed> after) {
        Seq<(PresetLocation<T> At, string Name)> named = before.Bind(static origin => origin.Record.Map(record => (At: origin.Location, record.Name))).ToSeq()
            + after.Map(static next => (next.At, next.Record.Name)).ToSeq();
        Seq<PresetLocation<T>> touched = toSeq((before.Map(static origin => origin.Location).ToSeq() + after.Map(static next => next.At).ToSeq()).Distinct()).Strict();
        return (from places in locations.Read
                from permitted in IO.lift(Permitted(places, touched, id, before.IsNone))
                from held in _held.ValueIO
                let pending = doc.Bind(open => held.Moves.Find((open.RuntimeSerialNumber, id))).Map(static move => move.Source)
                let leaving = pending.Filter(source => before.Exists(static origin => origin.Location is PresetLocation<T>.Document)
                    && after.Exists(next => next.At.InFolder && next.At != source.Location))
                let folders = toSeq((touched + leaving.Map(static source => source.Location).ToSeq()).Filter(static at => at.InFolder).Distinct()).Strict()
                from claimed in Claim(id, named + leaving.Bind(static source => source.Record.Map(record => (At: source.Location, record.Name))).ToSeq())
                from file in Serialized(
                        from latest in folders.MapM(at => Read(at).Map(rows => (At: at, Rows: rows)))
                        from planned in IO.lift(latest.Traverse(row => Planned(row.At, row.Rows, id, before, pending, after)).As())
                        from published in Publish(toSeq(planned.Somes().OrderBy(static change => change.After.IsNone)).Strict())
                        select published)
                    .Bind(files => (Documented(doc, said, id, before, after)
                            | @catch(StorageFailure.CanReplay, error => Serialized(Revert(files.Undo, error)).Bind(IO.fail<Unit>)))
                        .Map(_ => files.File))
                    .Ensuring(Refreshed(folders, id))
                select file).Bracket().Uninterrupted;
    }

    private Fin<Unit> Permitted(Seq<PresetLocation<T>> places, Seq<PresetLocation<T>> touched, Guid id, bool added)
        => from writable in Fault.Unless(touched.ForAll(at => at is not PresetLocation<T>.Stock && places.Exists(place => place == at)), RhinoReason.Unwritable, (name, touched))
           from free in Fault.Unless(!added || !places.OfType<PresetLocation<T>.Stock>().Any(stock => stock.Presets.Exists(preset => preset.Id == id)), RhinoReason.Taken, id)
           select unit;

    private IO<Unit> Claim(Guid id, Seq<(PresetLocation<T> At, string Name)> names) {
        Claims wanted = new([id], toHashSet(names.Distinct()));
        return Scopes.Acquired(
            _held.Exchange(held => held.Writing.Overlaps(wanted) ? held : held with { Writing = held.Writing.Add(wanted) })
                .Bind(prior => IO.lift(Fault.Unless(!prior.Writing.Overlaps(wanted), StorageReason.Contended, (name, id)))),
            _ => _held.Exchange(held => held with { Writing = held.Writing.Except(wanted) }).Map(unit));
    }

    private static Fin<Option<FileChange>> Planned(PresetLocation<T> at, Seq<Preset<T>> rows, Guid id,
        Option<PresetOrigin<T>> before, Option<PresetOrigin<T>> pending, Option<Placed> after) {
        Seq<Preset<T>> held = rows.Filter(row => row.Id == id).Strict();
        Option<(string Key, Revision Revision)> file = held.Head.Bind(static row => row.File);
        Option<PresetOrigin<T>> read = before.Filter(origin => origin.Location == at);
        Option<PresetRecord> next = after.Filter(row => row.At == at).Map(static row => row.Record);
        bool staying = read.IsSome && after.Exists(static row => row.At is PresetLocation<T>.Document);
        return from single in Fault.Unless(held.Count <= 1, RhinoReason.Repeated, id)
               from unchanged in Fault.Unless(
                   read.Match(
                       Some: origin => file == origin.File,
                       None: () => file.IsNone || pending.Exists(origin => origin.Location == at && origin.File == file)),
                   StorageReason.Conflict, id)
               from free in next.Traverse(record => Fault.Unless(
                   !rows.Exists(row => row.Id != id && string.Equals((string)row.Name, record.Name, StringComparison.Ordinal)), RhinoReason.Taken, record.Name)).As()
               select Conversions.Present(next.IsSome || (held.Head.IsSome && !staying),
                   new FileChange(at, file.Map(static found => found.Key).IfNone(() => id.ToString("N", CultureInfo.InvariantCulture)), held.Head, next));
    }

    private IO<(Seq<IO<Unit>> Undo, Option<(string Key, Revision Revision)> File)> Publish(Seq<FileChange> changes)
        => changes.FoldM((Undo: Seq<IO<Unit>>(), File: Option<(string Key, Revision Revision)>.None), (done, change) =>
            Amend(change.At, change.Key, change.Before.Bind(static prior => prior.File).Map(static file => file.Revision), change.After)
                .Map(written => (
                    Undo: Amend(change.At, change.Key, written, change.Before.Bind(static prior => prior.Origin).Bind(static origin => origin.Record)).Map(unit).Cons(done.Undo),
                    File: written.Map(revision => (change.Key, Revision: revision)) || done.File))
            | @catch(StorageFailure.CanReplay, error => Revert(done.Undo, error).Bind(IO.fail<(Seq<IO<Unit>> Undo, Option<(string Key, Revision Revision)> File)>)));

    private static IO<Error> Revert(Seq<IO<Unit>> undo, Error cause)
        => undo.IterM(static reverse => reverse).Map(_ => cause)
            .IfFail(failure => IO.pure<Error>(new StorageFailure(WriteDisposition.Partial, Evidence: null, Error.Many(Seq(cause, failure)))));

    private IO<Option<Revision>> Amend(PresetLocation<T> at, string key, Option<Revision> previous, Option<PresetRecord> next)
        => (next, previous.Map<Precondition>(static revision => new Precondition.Matching(revision))) switch {
            ( { IsSome: true } record, var held) => record.Traverse(row => Run(at, _files.Put(key, row, held.IfNone(static () => new Precondition.Absent())))).As(),
            (_, { IsSome: true } held) => Removed(at, key, held).Map(static _ => Option<Revision>.None),
            _ => IO.pure(Option<Revision>.None),
        };

    private IO<Unit> Removed(PresetLocation<T> at, string key, Option<Precondition> when)
        => Run(at, Document.Delete(name, key, when)).Bind(removed => IO.lift(Fault.Unless(removed, StorageReason.NotFound, key)));

    // --- [DOCUMENT]

    private IO<Unit> Documented(Option<RhinoDoc> doc, string said, Guid id, Option<PresetOrigin<T>> before, Option<Placed> after) {
        Seq<PresetLocation<T>.Document> places = Documents(before.Map(static origin => origin.Location).ToSeq() + after.Map(static next => next.At).ToSeq());
        return places.IsEmpty ? unitIO : (
            from open in IO.lift(() => doc.Filter(static held => !held.IsClosing && RhinoDoc.FromRuntimeSerialNumber(held.RuntimeSerialNumber) is not null)
                .ToFin(Fault.Of(RhinoReason.Unavailable, name)))
            from committed in Commits.Commit(open, said, places.IterM(place => Rewritten(place.Storage.Open(open), id,
                    before.Filter(origin => origin.Location == place).Bind(static origin => origin.Record),
                    after.Filter(next => next.At == place).Map(static next => next.Record))),
                redraw: Some<Redraw>(new Redraw.Silent()))
            let key = (open.RuntimeSerialNumber, id)
            from tracked in _held.Exchange(held => held with { Moves = Tracked(held.Moves, key, before, after) })
            select unit).OnMainThread;
    }

    private IO<Unit> Rewritten(DictionaryOwner owner, Guid id, Option<PresetRecord> prior, Option<PresetRecord> next)
        => from rows in Rows(owner)
           from unchanged in IO.lift(Fault.Unless(rows.Find(row => row.Id == id) == prior, StorageReason.Conflict, id))
           from free in IO.lift(next.Traverse(record => Fault.Unless(!rows.Exists(row => row.Rivals(id, record.Name)), RhinoReason.Taken, record.Name)).As())
           from stored in owner.Save(_rows, prior.IsSome ? rows.Choose(row => row.Id == id ? next : Some(row)).Strict() : rows + next.ToSeq())
           select unit;

    private static HashMap<(uint Document, Guid Id), Move> Tracked(HashMap<(uint Document, Guid Id), Move> moves, (uint Document, Guid Id) key,
        Option<PresetOrigin<T>> before, Option<Placed> after)
        => after.Filter(static next => next.At is PresetLocation<T>.Document)
            .Bind(next => (before.Filter(static origin => origin.Location.InFolder) || moves.Find(key).Map(static move => move.Source))
                .Map(source => new Move(source, next.Record)))
            .Match(Some: move => moves.AddOrUpdate(key, move), None: () => moves.Remove(key));

    // --- [FOLLOWING]

    public IO<Unit> Follow
        => from work in Scopes.Acquired(IO.lift(static () => Channel.CreateUnbounded<IO<Unit>>()), static queue => IO.lift(() => ignore(queue.Writer.TryComplete())))
           from saved in DocumentEvents.Saved.Choose(static save => save.Path.Filter(_ => save is { Automatic: false, Selected: false }
                   && save.State == Some(WriteState.Succeeded) && save.Destination == Some(SaveDestination.Document)).Map(path => (save.Document, Path: path)))
               .Subscribe(save => ignore(Leaving(save.Document) is { IsEmpty: false } moves && work.Writer.TryWrite(Finished(save.Document, save.Path, moves))))
           from closed in DocumentEvents.Closing.WithHeadless().Marks().Subscribe(serial => ignore(work.Writer.TryWrite(Forgotten(serial))))
           from released in Scopes.Released(_held.Exchange(static held => held with { Listed = [], Unreachable = [], Moves = [] }).Map(unit))
           from watches in Scopes.Released(IO.lift(() => toSeq(_watching.Value.Keys))
               .Bind(places => Calls.Each(places.Map(place => Scopes.Clear(_watching, place))).Map(unit)))
           from folders in IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1)))
           from relocated in Scopes.Forked(locations.Changed.ReduceIO(unit, (_, _) => folders.Post(unit).Map(static _ => Reduced.Continue(unit))))
           from watching in Scopes.Forked(folders.Source.ReduceIO(unit, (_, _) => (WatchFolders | @catch(Lasting, Failed)).Map(static _ => Reduced.Continue(unit))))
           from started in folders.Post(unit)
           from finishing in Scopes.Forked(Source.lift(work).ReduceIO(unit, static (_, next) => (next | @catch(Lasting, Failed)).Map(static _ => Reduced.Continue(unit))))
           select unit;

    private Seq<Move> Leaving(uint document) => toSeq(_held.Value.Moves.Filter((key, _) => key.Document == document).Values).Strict();

    private IO<Unit> Forgotten(uint document) => _held.Exchange(held => held with { Moves = held.Moves.Filter((key, _) => key.Document != document) }).Map(unit);

    private IO<Unit> Finished(uint document, FilePath path, Seq<Move> moves)
        => from places in locations.Read
           from written in Documents(places).MapM(place => Rows(place.Storage.Saved(new ArchiveHeader(path))))
           let persisted = written.Flatten().Strict()
           from completed in Calls.Each(moves.Filter(move => persisted.Exists(row => row == move.Target)).Map(move => Retired(document, move)))
           select unit;

    private IO<Unit> Retired(uint document, Move move)
        => (from claimed in Claim(move.Target.Id, move.Source.Record.Map(record => (At: move.Source.Location, record.Name)).ToSeq())
            let key = (document, move.Target.Id)
            from current in _held.ValueIO.Map(held => held.Moves.Find(key) == Some(move))
            from retired in when(current,
                from removed in Serialized(move.Source.File.Traverse(file => Removed(move.Source.Location, file.Key, Some<Precondition>(new Precondition.Matching(file.Revision)))).As().Map(static _ => unit)
                    | @catch(static error => StorageReason.NotFound.IsCauseOf(error), static _ => unitIO)
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error), Failed))
                from refreshed in Refreshed([move.Source.Location], move.Target.Id)
                from forgotten in _held.Exchange(held => held with { Moves = held.Moves.Remove(key) })
                select unit).As()
            select unit).Bracket();

    // --- [WATCHING]

    private IO<Option<LiveSnapshot<PresetRecord>>> Live(PresetLocation<T> place)
        => IO.lift(() => _watching.Value.Find(place)).Bind(found => found.Match(
            Some: static watch => watch.Value.State.Map(state => Conversions.Present(state is not LiveState.Disposed, watch.Value)),
            None: static () => IO.pure(Option<LiveSnapshot<PresetRecord>>.None)));

    private IO<Unit> WatchFolders
        => from places in locations.Read.Map(static rows => toSeq(rows.Filter(static place => place.InFolder).Distinct()).Strict())
           from current in _watching.ValueIO
           let retired = toSeq(current.Keys).Filter(held => !places.Exists(place => place == held)).Strict()
           from starting in places.FilterM(place => Live(place).Map(static watch => watch.IsNone))
           from changed in when(!retired.IsEmpty || !starting.IsEmpty,
               Calls.Each(retired.Map(place => Scopes.Clear(_watching, place))
                   + starting.Map(place => Scopes.Replace(_watching, place, Watch(place)).Map(unit) | @catch(Lasting, Failed))).Map(unit)
               >> _held.Exchange(held => held with { Listed = held.Listed.Filter((listed, _) => places.Exists(place => place == listed)) }).Map(unit)
               >> Signalled([])).As()
           select unit;

    private IO<LiveSnapshot<PresetRecord>> Watch(PresetLocation<T> place)
        => Scopes.Started<LiveSnapshot<PresetRecord>>(publish => IO.lift(() => Address(place)).Bind(address => address.Use(now, store =>
            ChangeNotice.Snapshot(store, _files).Using(snapshot =>
                from changes in snapshot.Subscribe()
                from started in Serialized(snapshot.Read.Bind(initial => Retained(place, Entries(place, initial.Entries))))
                from ready in publish(snapshot)
                from watched in changes.ReduceIO(unit, (_, next) => (next.State switch {
                    LiveState.Live => Serialized(snapshot.Read.Bind(latest => Retained(place, Entries(place, latest.Entries))))
                        .Bind(kept => Differences(kept.Before, kept.After, None) switch {
                            { IsEmpty: true } => unitIO,
                            var others => Signalled(others),
                        }) | @catch(Lasting, Failed),
                    LiveState.Reconnecting { Cause: var cause } => Failed(cause),
                    LiveState.Failed { Cause: var cause } => Failed(cause),
                    LiveState.Disposed => unitIO,
                }).Map(static _ => Reduced.Continue(unit)))
                select unit))));

    private IO<Unit> Refreshed(Seq<PresetLocation<T>> folders, Guid settled)
        => Serialized(folders.MapM(place => Read(place).Bind(rows => Retained(place, rows, Some(settled)))
                .Map(kept => Differences(kept.Before, kept.After, Some(settled)))))
            .Bind(changes => Signalled(changes.Flatten().Strict()))
            | @catch(Lasting, error => Failed(error) >> Signalled([]));

    private IO<(Option<Seq<Preset<T>>> Before, Seq<Preset<T>> After)> Retained(PresetLocation<T> place, Seq<Preset<T>> current, Option<Guid> settled = default) {
        return _held.Exchange(held => held with { Listed = held.Listed.AddOrUpdate(place, Kept(held)) }).Map(prior => (prior.Listed.Find(place), Kept(prior)));

        Seq<Preset<T>> Kept(Held held) {
            HashSet<Guid> writing = settled.Fold(held.Writing.Ids, static (ids, id) => ids.Remove(id));
            return writing.IsEmpty
                ? current
                : Ordered(current.Filter(row => !writing.Contains(row.Id)) + held.Listed.Find(place).IfNone([]).Filter(row => writing.Contains(row.Id)));
        }
    }

    private static Seq<(Option<Preset<T>> Before, Option<Preset<T>> After)> Differences(Option<Seq<Preset<T>>> prior, Seq<Preset<T>> current, Option<Guid> settled) {
        HashMap<Guid, Preset<T>> after = Keyed(current);
        return prior.Map(Keyed).Map(before => toSeq(before.Keys.Union(after.Keys))
                .Filter(id => settled != Some(id))
                .Map(id => (Before: before.Find(id), After: after.Find(id)))
                .Filter(static row => row.Before.Bind(static held => held.File) != row.After.Bind(static held => held.File))
                .Strict())
            .IfNone([]);

        static HashMap<Guid, Preset<T>> Keyed(Seq<Preset<T>> rows) => toHashMap(rows.DistinctBy(static row => row.Id).Select(static row => (row.Id, row)));
    }

    private IO<Unit> Signalled(Seq<(Option<Preset<T>> Before, Option<Preset<T>> After)> others) => _changes.SwapIO(held => (held.Serial + 1, others)).Map(unit);

    private IO<TOut> Serialized<TOut>(IO<TOut> work)
        => IO.liftVAsync(scope => _gate.Writer.WriteAsync(unit, scope.Token).ToUnit()).Using(_ => work, _ => IO.lift(() => ignore(_gate.Reader.TryRead(out _))));

    private static bool Lasting(Error error) => !error.IsCancellation && !error.Is(Errors.Cancelled);

    private static IO<Unit> Failed(Error error) => IO.lift(() => Session.Failed(error));
}
