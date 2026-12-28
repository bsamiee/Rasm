using System.ComponentModel;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How far a set of files written one after another has come: where each goes, receipts of those written, and the write a stop cut off")]
public sealed record PublicationJournal(Seq<FilePath> Paths, Seq<FileReceipt> Written, Option<StagedSet> Pending = default) {
    public static StoreCodec<PublicationJournal> Codec { get; } = StoreCodec.Json<PublicationJournal>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    [Description("Receipts of every file that can hold what was written, the one cut off included")]
    public Seq<FileReceipt> Receipts => Pending.ToSeq().Bind(static stage => stage.Receipts) + Written;
}

[Description("Writes the files of a journal. What an earlier run wrote and nobody changed since stays, and the write it left half done is settled first")]
public sealed class PublicationRun {
    private static readonly NamePart s_purpose = NamePart.Create("publication");

    private readonly Store _store;
    private readonly FilePath _file;
    private readonly FolderPath _folder;
    private readonly Option<Precondition> _condition;
    private readonly Atom<PublicationJournal> _journal;

    private PublicationRun(Store store, FilePath file, FolderPath folder, FileWriteMode mode, PublicationJournal journal)
        => (_store, _file, _folder, _condition, _journal) = (store, file, folder, Precondition.Of(mode), Atom(journal));

    public PublicationJournal Journal => _journal.Value;

    private string Stage => Path.GetFileNameWithoutExtension(_file.To());

    [Description("Runs one set at a time in a folder. The first journal is planned once the folder is held, so two sets never take one name")]
    public static IO<T> Open<T>(FilePath file, FolderPath folder, FileWriteMode mode, IO<Instant> now, IO<PublicationJournal> first, Func<PublicationRun, IO<T>> body) {
        FolderAddress address = new(folder, Owner: FolderOwner.Caller);
        return FilePublication.Serialized(address, s_purpose,
            from noted in FilePublication.Read(file, PublicationJournal.Codec)
            from journal in noted.Match(Some: IO.pure, None: () => first)
            from inside in IO.lift(Fault.Unless(journal.Paths.ForAll(path => folder.RelativeKey(path).IsSucc), StorageReason.Corrupt, file))
            from result in address.Use(now, store => Opened(new PublicationRun(store, file, folder, mode, journal)))
            select result);

        IO<T> Opened(PublicationRun run) => run.Settled.Bind(_ => body(run));
    }

    [Description("Writes one file of the set and notes its receipt")]
    public IO<FileReceipt> Write(FilePath path, BlobSource source)
        => from key in IO.lift(_folder.RelativeKey(path))
           from held in _journal.ValueIO
           from settled in unless(held.Pending.ForAll(static stage => stage.State.Phase is StagePhase.Prepared), Settled).As()
           from published in StagedSet.Publish(_store, Guid.CreateVersion7(), Stage, [(key, source)],
               checkpoint: Some<Func<StagedSet, IO<Unit>>>(stage => Noted(journal => journal with { Pending = Some(stage) })), condition: _condition)
           from receipt in IO.lift(published.Receipts.Head.ToFin(Fault.Of(StorageReason.Corrupt, path)))
           from noted in Noted(journal => new PublicationJournal(journal.Paths,
               journal.Written.Filter(prior => !string.Equals(prior.Key, key, StringComparison.Ordinal)).Add(receipt)))
           select receipt;

    private IO<Unit> Settled
        => from held in _journal.ValueIO
           from pending in held.Pending.Traverse(stage => _store.Run(stage.Recover(_condition))).As()
           from recovered in _store.Run(StagedSet.Recover(Stage, NodaTime.Duration.Zero, _condition))
           from standing in FileReceipt.Standing(_store, (pending.Flatten().ToSeq() + recovered).Bind(static stage => stage.Receipts) + held.Receipts)
           from noted in Noted(_ => new PublicationJournal(held.Paths, standing))
           select noted;

    private IO<Unit> Noted(Func<PublicationJournal, PublicationJournal> change)
        => _journal.SwapIO(change).Bind(next => FilePublication.Write(_file, next, PublicationJournal.Codec));
}
