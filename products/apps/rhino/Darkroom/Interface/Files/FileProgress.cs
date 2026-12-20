using Darkroom.Output;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;

namespace Darkroom.Interface.Files;

internal sealed class FileProgress<T>(DeliveryReading delivery, Seq<T> files) where T : PlannedFile {
    internal Seq<T> Written { get; } = files.Filter(file => delivery.Written.ContainsKey(file.Destination)).Strict();
    internal Option<(FilePath Path, Error Error)> Failure { get; } = files.Choose(file =>
        delivery.Refused.Find(file.Destination).Map(error => (file.Destination, error))).Head;
    internal bool Writing { get; } = files.Exists(file => delivery.Writing == Some(file.Destination));
    internal bool Finished => !files.IsEmpty && Written.Count == files.Count;
    internal int Count => files.Count;
    internal string CountReading => DarkroomWords.Write("Files.Progress", ("done", Written.Count), ("total", Count));

    internal Option<string> Reading => (Writing, Finished, Written.Count) switch {
        (true, _, _) => DarkroomWords.Write("Files.Active"),
        (_, true, _) => DarkroomWords.Write("Files.Written"),
        (_, _, 0) => None,
        _ => CountReading,
    };

    internal Option<Progress> Indicator(Option<Error> failure)
        => failure.Map<Progress>(static error => new Progress.Failed(error))
            || Conversions.Present<Progress>(Writing, new Progress.Running(Some((Done: (long)Written.Count, Total: (long)files.Count))));

    internal Seq<Command<TItem>> Actions<TItem>(DarkroomState room, Guid plan, Option<Error> failure) where TItem : notnull
        => failure.Bind(error => FileRows.Recovery<TItem>(room, error)).ToSeq()
            + Written.Find(static file => file is not PlannedFile.Auxiliary { Export: OutputExport.Lut }).Map(file => (Command<TItem>)Row.Run<TItem>(
                DarkroomWords.Write("Files.Open"), _ => OutputProof.Open(room, file.Destination, Some(plan)))).ToSeq()
            + Conversions.Present<Command<TItem>>(!Written.IsEmpty, Row.Run<TItem>(DarkroomWords.Write("Files.ShowInFinder"),
                _ => FileViewer.Reveal(Written.Map(static file => file.Destination)))).ToSeq();

    internal long Bytes => long.CreateSaturating(files.Map(file => (Int128)delivery.Written.Find(file.Destination).IfNone(file.EstimatedBytes)).Sum());
}
