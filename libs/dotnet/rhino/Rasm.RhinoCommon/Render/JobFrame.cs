using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One picture of a shot: its number, its moment, the camera it is taken through and what it changes in the settings of the job")]
public sealed record JobFrame(Option<SequenceNumber> Number = default, Option<NodaTime.Duration> Time = default) {
    public Seq<Step<RenderSettings>> Settings { get; init; }
    public Option<CameraView> Camera { get; init; }

    public SequenceNumber Position => Number.IfNone(SequenceNumber.MinValue);

    public static Fin<Seq<JobFrame>> Of(SunWindow window, double frameRate = 24d, Seq<Step<Sun>> site = default)
        => window.Frames.Map((local, index) => Numbered(index, frameRate).Map(frame => frame with {
            Settings = [RenderSettingsSource.Part(static settings => settings.Sun, SunSite.Shining(local, site))],
        })).Traverse(identity).As();

    public static IO<Seq<JobFrame>> Of(RhinoDoc doc, AnimationSequence sequence, double frameRate = 24d, Option<CameraView> opening = default)
        => sequence.Kind switch {
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => IO.lift(Of(window, frameRate, [SunSite.Located(place, north)])),
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Keyframes =>
                sequence.Resolve(doc, frameRate, opening).Bind(static frames => IO.lift(Of(frames))),
        };

    public static Fin<Seq<JobFrame>> Of(CameraSequence sequence)
        => toSeq(Enumerable.Range(0, sequence.Count)).Traverse(index => At(sequence, index)).As();

    public static Fin<JobFrame> At(CameraSequence sequence, int index)
        => from frame in Numbered(index, sequence.Rate)
           from camera in sequence.Frame(index)
           select frame with { Camera = Some(camera) };

    private static Fin<JobFrame> Numbered(int index, double frameRate)
        => from rate in Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
           from number in SequenceNumber.From(index)
           let seconds = index / frameRate
           from bounded in Fault.Unless(seconds <= NodaTime.Duration.MaxValue.TotalSeconds, RhinoReason.OutOfRange, (index, frameRate))
           select new JobFrame(Some(number), Some(NodaTime.Duration.FromSeconds(seconds)));
}

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write) {
    internal static NamePart Publication { get; } = NamePart.Create(nameof(StagedFile));

    public static StagedFile Encoded(FileExtension extension, Func<Stream, IO<Unit>> encode, Seq<NamePart> parts = default)
        => new(parts, extension, path => FilePublication.Write(path, encode, FileWriteMode.CreateNew));

    [Description("Writes files together or not at all, under the names an output gives them in a document")]
    public static IO<Seq<(OutputName Name, FilePath Path)>> Publish(RhinoDoc doc, FileOutput output, params Seq<StagedFile> files)
        => output.Address(doc).Bind(place => Publish(output, place, files, scopeParts: true)).Map(static published => published.Files);

    internal static IO<(Seq<(OutputName Name, FilePath Path)> Files, Option<StagedFrame> Receipt)> Publish(
        FileOutput output, OutputAddress place, Seq<StagedFile> files, Option<SequenceNumber> number = default, bool scopeParts = false,
        Option<(TimeProvider Clock, Func<StagedFrame, Option<OutputVersion>, IO<Unit>> Save)> journal = default) {
        Seq<OutputName> names = files.Map(file => scopeParts
            ? new OutputName(output.Scope + file.Parts, output.Version, [], number, file.Extension)
            : new OutputName(output.Scope, output.Version, file.Parts, number, file.Extension));
        return files.IsEmpty ? IO.pure((Seq<(OutputName, FilePath)>(), Option<StagedFrame>.None)) :
            output.Reserve(place, Publication, names, planned =>
                journal.Match(
                    Some: held => Recorded(planned, held.Clock, held.Save).Map(Some),
                    None: () => FilePublication.Together(Sources(planned), output.Mode).Map(Option<StagedFrame>.None))
                .Map(receipt => (planned, receipt)));

        Seq<(FilePath Path, BlobSource Source)> Sources(Seq<(OutputName Name, FilePath Path)> planned)
            => planned.Zip(files).Map<(FilePath Path, BlobSource Source)>(static row => (row.First.Path, new BlobSource.PathWriter(row.Second.Write, Some(row.Second.Extension))));

        IO<StagedFrame> Recorded(Seq<(OutputName Name, FilePath Path)> planned, TimeProvider clock, Func<StagedFrame, Option<OutputVersion>, IO<Unit>> save) {
            Option<OutputVersion> version = planned.Map(static row => row.Name.Version).Distinct() is [OutputVersioning.Pinned pinned] ? Some(pinned.Version) : None;
            return new FolderAddress(place.Folder, Owner: FolderOwner.Caller).Use(IO.lift(clock.GetCurrentInstant), store =>
                IO.lift(Sources(planned).Traverse(row => place.Folder.RelativeKey(row.Path).Map(key => (Key: key, row.Source))).As()).Bind(sources =>
                    StagedSet.Publish(store, Guid.CreateVersion7(), Publication.To(), sources,
                        checkpoint: Some<Func<StagedSet, IO<Unit>>>(manifest => save(new StagedFrame(number, output.Mode, manifest), version)), condition: Precondition.Of(output.Mode))))
                .Map(committed => new StagedFrame(number, output.Mode, committed));
        }
    }
}

internal sealed record StagedFrame(Option<SequenceNumber> Number, FileWriteMode Mode, StagedSet Manifest) {
    internal IO<Option<Seq<FileReceipt>>> Recover(FolderPath folder, TimeProvider clock) {
        FolderAddress address = new(folder, Owner: FolderOwner.Caller);
        return FilePublication.Serialized(address, StagedFile.Publication, address.Use(IO.lift(clock.GetCurrentInstant), store =>
            store.Run(Manifest.Recover(Precondition.Of(Mode))).Bind(recovered => recovered.Match(
                Some: static row => IO.pure(Some(row.Receipts)),
                None: () => FileReceipt.Standing(store, Manifest.Receipts).Map(standing =>
                    Conversions.Present(!standing.IsEmpty && standing.Count == Manifest.Receipts.Count, standing))))));
    }
}
