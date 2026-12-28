using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;
using System.Threading.Channels;
using MathNet.Numerics;
using NodaTime;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.Storage;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino;
using UUIDNext;

namespace Rasm.RhinoCommon.Documents.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PresetLocation {
    public sealed record Document(Func<RhinoDoc, DictionaryOwner> Open, Func<ArchiveHeader, DictionaryOwner> Saved) : PresetLocation;

    public sealed record User : PresetLocation;

    public sealed record Shared(FolderPath Folder) : PresetLocation;
}

public sealed record PresetEntry<T>(Guid Id, string Name, Fin<T> Value) where T : notnull {
    public Option<PresetLocation> Location { get; init; }

    internal Option<PresetCopy> Origin { get; init; }

    internal Option<(string Key, Revision Revision)> File => Origin.Bind(static origin => origin.File);
}

internal sealed record PresetCopy(PresetLocation Location, Option<PresetRecord> Record, Option<(string Key, Revision Revision)> File = default);

internal sealed record PresetRecord(Guid Id, string Name, JsonElement Value, int Version = 1) {
    public bool Equals([NotNullWhen(true)] PresetRecord? other)
        => other is not null && (Id, Version) == (other.Id, other.Version) && string.Equals(Name, other.Name, StringComparison.Ordinal) && JsonElement.DeepEquals(Value, other.Value);

    public override int GetHashCode() => HashCode.Combine(Id, StringComparer.Ordinal.GetHashCode(Name));
}

public sealed class PresetLibrary<T>(string name, JsonTypeInfo<T> json, StateReading<Seq<PresetLocation>> locations, IO<Instant> now)
    where T : notnull {
    private sealed record Move(PresetCopy Source, PresetRecord Target);

    private sealed record FileChange(PresetLocation At, string Key, Option<PresetEntry<T>> Before, Option<PresetRecord> After);

    private sealed record Held {
        internal HashMap<PresetLocation, Seq<PresetEntry<T>>> Listed { get; init; }
        internal HashSet<PresetLocation> Unreachable { get; init; }
        internal HashSet<(Option<PresetLocation> At, string Key)> Writing { get; init; }
        internal HashMap<(uint Document, Guid Id), Move> Moves { get; init; }
    }

    private static readonly StoreCodec<PresetRecord> s_record = RhinoJson.Info<PresetRecord>();

    private readonly DictionaryCodec<Seq<PresetRecord>> _rows = DictionaryCodec.Json<Seq<PresetRecord>>(name, version: 2, static node => node);
    private readonly DocumentSet<PresetRecord> _files = new(name, s_record);
    private readonly Channel<Unit> _gate = Channel.CreateBounded<Unit>(1);
    private readonly Ref<Held> _held = Ref(new Held());
    private readonly Ref<HashMap<PresetLocation, Owned<LiveView<Seq<DocumentEntry<PresetRecord>>>>>> _watching = Ref(HashMap<PresetLocation, Owned<LiveView<Seq<DocumentEntry<PresetRecord>>>>>());
    private readonly Atom<(long Serial, Seq<(Option<PresetEntry<T>> Before, Option<PresetEntry<T>> After)> Others)> _changes =
        Atom((Serial: 0L, Others: Seq<(Option<PresetEntry<T>> Before, Option<PresetEntry<T>> After)>()));

    public Seq<PresetEntry<T>> Stock { get; init; }

    [Description("Raises a preset by one version each, from the form of the first release on. Every preset states the version it was written at, so old ones read and those of a newer release stay as they are")]
    public Seq<Func<JsonNode, Fin<JsonNode>>> Migrations { get; init; }

    // --- [READS]

    public StateReading<Seq<PresetEntry<T>>> Of(Option<RhinoDoc> doc)
        => new(from places in locations.Read
               from listed in places.MapM(place => Listing(doc, place))
               let rows = (Stock + listed.Flatten()).Strict()
               let documented = toHashSet(rows.Filter(static row => row.Location.Exists(static at => at is PresetLocation.Document)).Map(static row => row.Id).Distinct())
               from held in _held.ValueIO
               select toSeq(rows
                   .Filter(row => !documented.Contains(row.Id) || !Moving(held, doc, row.Id).Exists(source => Some(source.Location) == row.Location))
                   .DistinctBy(static row => row.Id)).Strict(),
           Source.merge(locations.Changed, (HostEvent.Of(_changes).Signal() + new HostEvent<Unit>(name, deliver => locations.Read.Bind(places =>
            doc.ToSeq().Bind(open => Documents(places).Choose(place => place.Open(open).Changed)).IterM(changed => changed.Subscribe(deliver))))).Feed));

    public HostEvent<Seq<(Option<PresetEntry<T>> Before, Option<PresetEntry<T>> After)>> Changed
        => HostEvent.Of(_changes).Choose(static held => Conversions.Present(!held.Others.IsEmpty, held.Others));

    private IO<Seq<PresetEntry<T>>> Listing(Option<RhinoDoc> doc, PresetLocation place)
        => place is PresetLocation.Document document
            ? doc.Match(
                Some: open => Reported(place, Rows(document.Open(open)).Map(rows => rows.Map(record => Opened(place, record, None)).Strict())),
                None: static () => IO.pure(Seq<PresetEntry<T>>()))
            : from live in Live(place)
              from held in _held.ValueIO
              from rows in live.Bind(_ => held.Listed.Find(place)).Match(
                  Some: IO.pure,
                  None: () => Reported(place, Serialized(Read(place).Bind(current => Retained(place, current))).Map(static kept => kept.After)))
              select rows;

    private IO<Seq<PresetEntry<T>>> Reported(PresetLocation place, IO<Seq<PresetEntry<T>>> read)
        => read.Bind(rows => _held.Exchange(held => held with { Unreachable = held.Unreachable.Remove(place) }).Map(_ => rows))
            | @catch(Lasting, error =>
                from prior in _held.Exchange(held => held with { Unreachable = held.Unreachable.AddOrUpdate(place) })
                from told in unless(prior.Unreachable.Contains(place), Failed(error)).As()
                select prior.Listed.Find(place).IfNone([]));

    private static Seq<PresetLocation.Document> Documents(Seq<PresetLocation> places) => toSeq(places.OfType<PresetLocation.Document>().Distinct()).Strict();

    private static Option<PresetCopy> Moving(Held held, Option<RhinoDoc> doc, Guid id)
        => doc.Bind(open => held.Moves.Find((open.RuntimeSerialNumber, id))).Map(static move => move.Source);

    // --- [RECORDS]

    private PresetEntry<T> Opened(PresetLocation place, PresetRecord record, Option<(string Key, Revision Revision)> file)
        => new(record.Id, Named(record.Name, record.Id), Decoded(record)) {
            Location = Some(place), Origin = Some(new PresetCopy(place, Some(record), file)),
        };

    private static PresetEntry<T> Unreadable(PresetLocation place, string key, Revision revision, Error error) {
        Guid id = Guid.TryParse(key, CultureInfo.InvariantCulture, out Guid parsed) ? parsed : Uuid.NewNameBased(Guid.Empty, key);
        return new(id, Named(key, id), error) { Location = Some(place), Origin = Some(new PresetCopy(place, None, Some((key, revision)))) };
    }

    private static string Named(string text, Guid id) => Conversions.Present(text.Trim()).IfNone(() => id.ToString("D", CultureInfo.InvariantCulture));

    private Fin<T> Decoded(PresetRecord record)
        => Fault.Unless(record.Version <= Migrations.Count + 1, RhinoReason.Unreadable, (record.Name, record.Version))
            .Bind(_ => RhinoJson.Decoded(name, () => JsonSerializer.SerializeToNode(record.Value, RhinoJson.Options)))
            .Bind(node => Preference.Raised(node, record.Version, Migrations))
            .Bind(node => RhinoJson.Decoded(name, () => node.Deserialize(json)));

    private Fin<PresetRecord> Encoded(PresetEntry<T> preset)
        => from title in Conversions.Present(preset.Name.Trim()).ToFin(Fault.Of(RhinoReason.Unqualified, preset.Name))
           from record in preset.Value.Match<Fin<PresetRecord>>(
               Succ: value => new PresetRecord(preset.Id, title, JsonSerializer.SerializeToElement(value, json), Migrations.Count + 1),
               Fail: error => preset.Origin.Bind(static origin => origin.Record).Map(record => record with { Name = title }).ToFin(error))
           select record;

    private IO<Seq<PresetRecord>> Rows(DictionaryOwner owner) => owner.Load(_rows).Map(static found => found.IfNone([]));

    // --- [FOLDERS]

    private static Fin<FolderAddress> Address(PresetLocation place)
        => place switch {
            PresetLocation.Shared { Folder: var folder } => new FolderAddress(folder),
            PresetLocation.User => from owner in Session.PlugIn
                                   from root in Scheme.Current.Folder(owner)
                                   from folder in FolderPath.From(Path.Join(root.To(), "Presets"))
                                   select new FolderAddress(folder),
            PresetLocation.Document => Fault.Of(RhinoReason.Unwritable, place),
        };

    private IO<TOut> Run<TOut>(PresetLocation place, Operation<TOut> operation)
        => IO.lift(() => Address(place)).Bind(address => address.Use(now, store => store.Run(operation)));

    private IO<Seq<PresetEntry<T>>> Read(PresetLocation place)
        => Live(place).Bind(watched => watched.Match(
                Some: live => live.Refresh().Map(static reading => reading.Value) | @catch(static error => error.Is(Errors.Closed), _ => Run(place, _files.ListValues())),
                None: () => Run(place, _files.ListValues())))
            .Map(entries => Entries(place, entries));

    private Seq<PresetEntry<T>> Entries(PresetLocation place, Seq<DocumentEntry<PresetRecord>> entries)
        => Ordered(entries.Choose(entry => entry switch {
            DocumentEntry<PresetRecord>.Decoded { Stored: var stored } => Some(Opened(place, stored.Value, Some((stored.Key, stored.Revision)))),
            DocumentEntry<PresetRecord>.Corrupt { Metadata: var metadata, Error: var error } => Some(Unreadable(place, metadata.Key, metadata.Revision, error)),
            DocumentEntry<PresetRecord>.Incompatible { Raw: var raw } => Some(Unreadable(place, raw.Key, raw.Revision, Fault.Of(RhinoReason.Unreadable, (raw.Key, raw.SchemaVersion)))),
        }));

    private static Seq<PresetEntry<T>> Ordered(Seq<PresetEntry<T>> rows)
        => toSeq(rows.OrderBy(static row => row.Name, StringComparer.Create(LocalText.Culture, CompareOptions.NumericOrdering | CompareOptions.IgnoreCase))).Strict();

    // --- [WRITES]

    public IO<PresetEntry<T>> Add(Option<RhinoDoc> doc, string preset, PresetLocation to, T value, Option<string> said = default)
        => IO.lift(static () => Guid.CreateVersion7()).Bind(id => Save(doc, new PresetEntry<T>(id, preset, value) { Location = Some(to) }, said));

    public IO<PresetEntry<T>> Save(Option<RhinoDoc> doc, PresetEntry<T> preset, Option<string> said = default)
        => from to in IO.lift(preset.Location.ToFin(Fault.Of(RhinoReason.Unwritable, preset.Name)))
           from record in IO.lift(() => Encoded(preset))
           from file in Write(doc, said.IfNone(preset.Name), preset.Id, preset.Origin, Some(new PresetCopy(to, Some(record))))
           select Opened(to, record, file);

    public IO<Unit> Delete(Option<RhinoDoc> doc, PresetEntry<T> preset, Option<string> said = default)
        => from origin in IO.lift(preset.Origin.ToFin(Fault.Of(RhinoReason.Unwritable, preset.Name)))
           from written in Write(doc, said.IfNone(preset.Name), preset.Id, Some(origin), None)
           select unit;

    public IO<PresetEntry<T>> Import(Option<RhinoDoc> doc, FilePath source, PresetLocation to, Option<string> said = default)
        => from read in FilePublication.Read(source, StoreCodec.Json<JsonElement>(RhinoJson.Options))
           from root in IO.lift(read.ToFin(Fault.Of(RhinoReason.Missing, source)))
           let record = RhinoJson.Decoded(name, () => root.Deserialize(RhinoJson.Info<PresetRecord>()))
               .IfFail(_ => new PresetRecord(Guid.Empty, Path.GetFileNameWithoutExtension(source.To()), root, Migrations.Count + 1))
           from value in IO.lift(() => Decoded(record))
           from added in Add(doc, record.Name, to, value, said)
           select added;

    public IO<Unit> Export(PresetEntry<T> preset, FilePath target)
        => IO.lift(() => Encoded(preset)).Bind(record => FilePublication.Write(target, record, s_record, FileWriteMode.CreateNew));

    private IO<Option<(string Key, Revision Revision)>> Write(Option<RhinoDoc> doc, string said, Guid id, Option<PresetCopy> before, Option<PresetCopy> after) {
        Seq<PresetCopy> copies = (before.ToSeq() + after.ToSeq()).Strict();
        return (from places in locations.Read
                from writable in IO.lift(Fault.Unless(copies.ForAll(copy => places.Exists(place => place == copy.Location)),
                    RhinoReason.Unwritable, (name, copies.Map(static copy => copy.Location))))
                from free in IO.lift(Fault.Unless(before.IsSome || !Stock.Exists(preset => preset.Id == id), RhinoReason.Taken, id))
                from held in _held.ValueIO
                let pending = Moving(held, doc, id)
                let touched = copies + pending.Filter(source => before.Exists(static copy => copy.Location is PresetLocation.Document)
                    && after.Exists(copy => copy.Location is not PresetLocation.Document && copy.Location != source.Location)).ToSeq()
                let folders = toSeq(touched.Map(static copy => copy.Location).Filter(static at => at is not PresetLocation.Document).Distinct()).Strict()
                from claimed in Claim(id, touched)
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

    private IO<Unit> Claim(Guid id, Seq<PresetCopy> copies) {
        HashSet<(Option<PresetLocation> At, string Key)> wanted = toHashSet(copies
            .Choose(static copy => copy.Record.Map(record => (At: Some(copy.Location), Key: record.Name))).Add(Claimed(id)).Distinct());
        return Scopes.Acquired(
            _held.Exchange(held => held.Writing.Overlaps(wanted) ? held : held with { Writing = held.Writing.Union(wanted) })
                .Bind(prior => IO.lift(Fault.Unless(!prior.Writing.Overlaps(wanted), StorageReason.Contended, (name, id)))),
            _ => _held.Exchange(held => held with { Writing = held.Writing.Except(wanted) }).Map(unit));
    }

    private static (Option<PresetLocation> At, string Key) Claimed(Guid id) => (None, id.ToString("D", CultureInfo.InvariantCulture));

    private static Fin<Option<FileChange>> Planned(PresetLocation at, Seq<PresetEntry<T>> rows, Guid id, Option<PresetCopy> before, Option<PresetCopy> pending, Option<PresetCopy> after) {
        Seq<PresetEntry<T>> held = rows.Filter(row => row.Id == id).Strict();
        Option<(string Key, Revision Revision)> file = held.Head.Bind(static row => row.File);
        Option<PresetCopy> read = before.Filter(copy => copy.Location == at);
        Option<PresetRecord> next = after.Filter(copy => copy.Location == at).Bind(static copy => copy.Record);
        bool staying = read.IsSome && after.Exists(static copy => copy.Location is PresetLocation.Document);
        return from single in Fault.Unless(held.Count <= 1, RhinoReason.Repeated, id)
               from unchanged in Fault.Unless(
                   read.Match(
                       Some: copy => file == copy.File,
                       None: () => file.IsNone || pending.Exists(copy => copy.Location == at && copy.File == file)),
                   StorageReason.Conflict, id)
               from free in Free(id, next, rows.Map(static row => (row.Id, row.Name)))
               select Conversions.Present(next.IsSome || (held.Head.IsSome && !staying),
                   new FileChange(at, file.Map(static found => found.Key).IfNone(() => id.ToString("N", CultureInfo.InvariantCulture)), held.Head, next));
    }

    private static Fin<Unit> Free(Guid id, Option<PresetRecord> next, Seq<(Guid Id, string Name)> rows)
        => next.Traverse(record => Fault.Unless(!rows.Exists(row => row.Id != id && string.Equals(row.Name, record.Name, StringComparison.Ordinal)), RhinoReason.Taken, record.Name))
            .As().Map(static _ => unit);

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

    private IO<Option<Revision>> Amend(PresetLocation at, string key, Option<Revision> previous, Option<PresetRecord> next)
        => next.Match(
            Some: record => Run(at, _files.Put(key, record, previous.Match<Precondition>(
                Some: static revision => new Precondition.Matching(revision), None: static () => new Precondition.Absent()))).Map(Some),
            None: () => previous.Traverse(revision => Removed(at, key, revision)).As().Map(static _ => Option<Revision>.None));

    private IO<Unit> Removed(PresetLocation at, string key, Revision revision)
        => Run(at, Document.Delete(name, key, Some<Precondition>(new Precondition.Matching(revision)))).Bind(removed => IO.lift(Fault.Unless(removed, StorageReason.NotFound, key)));

    // --- [DOCUMENT]

    private IO<Unit> Documented(Option<RhinoDoc> doc, string said, Guid id, Option<PresetCopy> before, Option<PresetCopy> after) {
        Seq<PresetLocation.Document> places = Documents((before.ToSeq() + after.ToSeq()).Map(static copy => copy.Location));
        return places.IsEmpty ? unitIO : (
            from open in IO.lift(() => doc.Filter(static held => held.IsLive).ToFin(Fault.Of(RhinoReason.Unavailable, name)))
            from committed in Commits.Commit(open, said, places.IterM(place => Rewritten(place.Open(open), id, RecordAt(before, place), RecordAt(after, place))),
                redraw: Some<Redraw>(new Redraw.Silent()))
            from tracked in _held.Exchange(held => held with { Moves = Tracked(held.Moves, (open.RuntimeSerialNumber, id), before, after) })
            select unit).OnMainThread;

        static Option<PresetRecord> RecordAt(Option<PresetCopy> copy, PresetLocation place) => copy.Filter(held => held.Location == place).Bind(static held => held.Record);
    }

    private IO<Unit> Rewritten(DictionaryOwner owner, Guid id, Option<PresetRecord> prior, Option<PresetRecord> next)
        => from rows in Rows(owner)
           from unchanged in IO.lift(Fault.Unless(rows.Find(row => row.Id == id) == prior, StorageReason.Conflict, id))
           from free in IO.lift(Free(id, next, rows.Map(static row => (row.Id, row.Name))))
           from stored in owner.Save(_rows, prior.IsSome ? rows.Choose(row => row.Id == id ? next : Some(row)).Strict() : rows + next.ToSeq())
           select unit;

    private static HashMap<(uint Document, Guid Id), Move> Tracked(
        HashMap<(uint Document, Guid Id), Move> moves, (uint Document, Guid Id) key, Option<PresetCopy> before, Option<PresetCopy> after)
        => (from target in after.Filter(static copy => copy.Location is PresetLocation.Document).Bind(static copy => copy.Record)
            from source in before.Filter(static copy => copy.Location is not PresetLocation.Document) || moves.Find(key).Map(static move => move.Source)
            select new Move(source, target)).Match(Some: move => moves.AddOrUpdate(key, move), None: () => moves.Remove(key));

    // --- [FOLLOWING]

    public IO<Unit> Follow
        => from work in Scopes.Acquired(IO.lift(static () => Channel.CreateUnbounded<IO<Unit>>()), static queue => IO.lift(() => ignore(queue.Writer.TryComplete())))
           from saved in DocumentEvents.Saved.Choose(static save => save.Path.Filter(_ => save is { Automatic: false, Selected: false }
                   && save.State == Some(WriteState.Succeeded) && save.Destination == Some(SaveDestination.Document)).Map(path => (save.Document, Path: path)))
               .Subscribe(save => ignore(Leaving(save.Document) is { IsEmpty: false } moves && work.Writer.TryWrite(Finished(save.Document, save.Path, moves))))
           from closed in DocumentEvents.Closing.WithHeadless().Marks().Subscribe(serial => ignore(work.Writer.TryWrite(
               _held.Exchange(held => held with { Moves = held.Moves.Filter((key, _) => key.Document != serial) }).Map(unit))))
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

    private IO<Unit> Finished(uint document, FilePath path, Seq<Move> moves)
        => from places in locations.Read
           from written in Documents(places).MapM(place => Rows(place.Saved(new ArchiveHeader(path))))
           let persisted = written.Flatten().Strict()
           from completed in Calls.Each(moves.Filter(move => persisted.Exists(row => row == move.Target)).Map(move => Retired((document, move.Target.Id), move)))
           select unit;

    private IO<Unit> Retired((uint Document, Guid Id) key, Move move)
        => (from claimed in Claim(key.Id, [move.Source])
            from current in _held.ValueIO.Map(held => held.Moves.Find(key) == Some(move))
            from retired in when(current,
                from removed in Serialized(move.Source.File.Traverse(file => Removed(move.Source.Location, file.Key, file.Revision)).As().Map(static _ => unit)
                    | @catch(static error => StorageReason.NotFound.IsCauseOf(error), static _ => unitIO)
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error), Failed))
                from refreshed in Refreshed([move.Source.Location], key.Id)
                from forgotten in _held.Exchange(held => held with { Moves = held.Moves.Remove(key) })
                select unit).As()
            select unit).Bracket();

    // --- [WATCHING]

    private IO<Option<LiveView<Seq<DocumentEntry<PresetRecord>>>>> Live(PresetLocation place)
        => IO.lift(() => _watching.Value.Find(place)).Bind(found => found.Match(
            Some: static watch => watch.Value.Read.Map(reading => Conversions.Present(reading.State is not LiveState.Disposed, watch.Value)),
            None: static () => IO.pure(Option<LiveView<Seq<DocumentEntry<PresetRecord>>>>.None)));

    private IO<Unit> WatchFolders
        => from places in locations.Read.Map(static rows => toSeq(rows.Filter(static place => place is not PresetLocation.Document).Distinct()).Strict())
           from current in _watching.ValueIO
           let retired = toSeq(current.Keys).Filter(held => !places.Exists(place => place == held)).Strict()
           from starting in places.FilterM(place => Live(place).Map(static watch => watch.IsNone))
           from changed in when(!retired.IsEmpty || !starting.IsEmpty,
               Calls.Each(retired.Map(place => Scopes.Clear(_watching, place))
                   + starting.Map(place => Scopes.Replace(_watching, place, Watch(place)).Map(unit) | @catch(Lasting, Failed))).Map(unit)
               >> _held.Exchange(held => held with { Listed = held.Listed.Filter((listed, _) => places.Exists(place => place == listed)) }).Map(unit)
               >> Signalled([])).As()
           select unit;

    private IO<LiveView<Seq<DocumentEntry<PresetRecord>>>> Watch(PresetLocation place)
        => Scopes.Started<LiveView<Seq<DocumentEntry<PresetRecord>>>>(publish => IO.lift(() => Address(place)).Bind(address => address.Use(now, store =>
            _files.Live(store).Using(snapshot =>
                from changes in snapshot.Subscribe()
                from started in Serialized(snapshot.Read.Bind((LiveReading<Seq<DocumentEntry<PresetRecord>>> initial) => Retained(place, Entries(place, initial.Value))))
                from ready in publish(snapshot)
                from watched in changes.ReduceIO(unit, (_, next) => (next.State switch {
                    LiveState.Live => Serialized(snapshot.Read.Bind((LiveReading<Seq<DocumentEntry<PresetRecord>>> latest) => Retained(place, Entries(place, latest.Value))))
                        .Bind(((Option<Seq<PresetEntry<T>>> Before, Seq<PresetEntry<T>> After) kept) => Differences(kept.Before, kept.After, None) is { IsEmpty: false } others ? Signalled(others) : unitIO) | @catch(Lasting, Failed),
                    LiveState.Reconnecting or LiveState.Failed or LiveState.Disposed => next.Cause.Match(Some: Failed, None: static () => unitIO),
                }).Map(static _ => Reduced.Continue(unit)))
                select unit))));

    private IO<Unit> Refreshed(Seq<PresetLocation> folders, Guid settled)
        => Serialized(folders.MapM(place => Read(place).Bind(rows => Retained(place, rows, Some(settled)))
                .Map(kept => Differences(kept.Before, kept.After, Some(settled)))))
            .Bind(changes => Signalled(changes.Flatten().Strict()))
            | @catch(Lasting, error => Failed(error) >> Signalled([]));

    private IO<(Option<Seq<PresetEntry<T>>> Before, Seq<PresetEntry<T>> After)> Retained(PresetLocation place, Seq<PresetEntry<T>> current, Option<Guid> settled = default) {
        return _held.Exchange(held => held with { Listed = held.Listed.AddOrUpdate(place, Kept(held)) }).Map(prior => (prior.Listed.Find(place), Kept(prior)));

        Seq<PresetEntry<T>> Kept(Held held) {
            bool Writing(PresetEntry<T> row) => settled != Some(row.Id) && held.Writing.Contains(Claimed(row.Id));
            return Ordered(current.Filter(row => !Writing(row)) + held.Listed.Find(place).IfNone([]).Filter(Writing));
        }
    }

    private static Seq<(Option<PresetEntry<T>> Before, Option<PresetEntry<T>> After)> Differences(Option<Seq<PresetEntry<T>>> prior, Seq<PresetEntry<T>> current, Option<Guid> settled) {
        HashMap<Guid, PresetEntry<T>> after = Keyed(current);
        return prior.Map(Keyed).ToSeq().Bind(before => toSeq(before.Keys.Union(after.Keys)).Filter(id => settled != Some(id)).Map(id => (Before: before.Find(id), After: after.Find(id))))
            .Filter(static row => row.Before.Bind(static held => held.File) != row.After.Bind(static held => held.File)).Strict();

        static HashMap<Guid, PresetEntry<T>> Keyed(Seq<PresetEntry<T>> rows) => toHashMap(rows.DistinctBy(static row => row.Id).Select(static row => (row.Id, row)));
    }

    private IO<Unit> Signalled(Seq<(Option<PresetEntry<T>> Before, Option<PresetEntry<T>> After)> others) => _changes.SwapIO(held => (held.Serial + 1, others)).Map(unit);

    private IO<TOut> Serialized<TOut>(IO<TOut> work)
        => IO.liftVAsync(scope => _gate.Writer.WriteAsync(unit, scope.Token).ToUnit()).Using(_ => work, _ => IO.lift(() => ignore(_gate.Reader.TryRead(out _))));

    private static bool Lasting(Error error) => !error.IsCancellation && !error.Is(Errors.Cancelled);

    private static IO<Unit> Failed(Error error) => IO.lift(() => Session.Failed(error));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PresetEntry {
    public static Option<PresetEntry<T>> Stepped<T>(Seq<PresetEntry<T>> listed, Option<Guid> current, int steps) where T : notnull {
        int at = current.Bind(id => toSeq(listed.Index()).Find(row => row.Item.Id == id)).Map(static row => row.Index).IfNone(steps > 0 ? -1 : 0);
        return listed.At((int)Euclid.Modulus((long)at + steps, int.Max(listed.Count, 1)));
    }
}
