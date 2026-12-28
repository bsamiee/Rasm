using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write) {
    internal static NamePart Publication { get; } = NamePart.Create(nameof(StagedFile));

    public static IO<(Seq<(OutputName Name, FilePath Path)> Files, Option<StagedFrame> Receipt)> Publish(
        FileOutput output, OutputAddress place, Seq<StagedFile> files, Option<SequenceNumber> number = default, bool scopeParts = false,
        Option<(TimeProvider Clock, Func<StagedFrame, Option<OutputVersion>, IO<Unit>> Save)> journal = default) {
        Seq<OutputName> names = files.Map(file => scopeParts
            ? new OutputName(output.Scope + file.Parts, output.Version, [], number, file.Extension)
            : new OutputName(output.Scope, output.Version, file.Parts, number, file.Extension));
        return files.IsEmpty ? IO.pure((Seq<(OutputName, FilePath)>(), Option<StagedFrame>.None)) :
            output.Reserve(place, Publication, names, planned =>
                journal.Match(
                    Some: held => Recorded(planned, held.Clock, held.Save).Map(Some),
                    None: () => FilePublication.Together(planned.Zip(files).Map<(FilePath Target, BlobSource Source)>(static row =>
                        (row.First.Path, new BlobSource.PathWriter(row.Second.Write, Some(row.Second.Extension)))), output.Mode)
                        .Map(Option<StagedFrame>.None))
                .Map(receipt => (planned, receipt)));

        IO<StagedFrame> Recorded(Seq<(OutputName Name, FilePath Path)> planned, TimeProvider clock, Func<StagedFrame, Option<OutputVersion>, IO<Unit>> save) {
            Option<OutputVersion> version = planned.Map(static row => row.Name.Version).Distinct() is [OutputVersioning.Pinned pinned] ? Some(pinned.Version) : None;
            return new FolderAddress(place.Folder, Owner: FolderOwner.Caller).Use(IO.lift(clock.GetCurrentInstant), store =>
                StagedSet.PublishFiles(store, place.Folder, Guid.CreateVersion7(), Publication.To(),
                    planned.Zip(files).Map(static pair => (pair.First.Path, pair.Second.Write)),
                    manifest => save(new StagedFrame(number, output.Mode, manifest), version), Condition(output.Mode)))
                .Map(committed => new StagedFrame(number, output.Mode, committed));
        }
    }

    internal static Option<Precondition> Condition(FileWriteMode mode)
        => mode switch {
            FileWriteMode.CreateNew => Some<Precondition>(new Precondition.Absent()),
            FileWriteMode.Overwrite => None,
        };
}

public sealed record StagedFrame(Option<SequenceNumber> Number, FileWriteMode Mode, StageManifest Manifest) {
    public IO<Option<Seq<FileReceipt>>> Recover(FolderPath folder, TimeProvider clock) {
        FolderAddress address = new(folder, Owner: FolderOwner.Caller);
        return FilePublication.Serialized(address, StagedFile.Publication, address.Use(IO.lift(clock.GetCurrentInstant), store =>
            store.Run(Manifest.Recover(StagedFile.Condition(Mode))).Bind(recovered =>
                recovered.Filter(static row => row.State is StageState.Published).Match(
                    Some: static row => IO.pure(Some(row.Receipts)),
                    None: () => {
                        Seq<FileReceipt> files = recovered.Map(static row => row.Receipts).IfNone(Manifest.Receipts);
                        return files.MapM(receipt => store.Run(receipt.Confirm())).Map(rows =>
                            Conversions.Present(!rows.IsEmpty && rows.ForAll(identity), files));
                    }))));
    }
}
