using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;

namespace Darkroom.Output.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FileProgress<T>(DeliveryReading delivery, Seq<T> files) where T : PlannedFile {
    internal Seq<T> Written { get; } = files.Filter(static file => file.Receipt.IsSome).Strict();
    internal Option<(FilePath Path, Error Error)> Failure { get; } = files.Choose(file =>
        delivery.Refused.Find(file.Destination).Map(error => (file.Destination, error))).Head;
    internal bool Writing { get; } = files.Exists(file => delivery.Writing == Some(file.Destination));
    internal bool Finished => !files.IsEmpty && Written.Count == files.Count;
    internal int Count => files.Count;
    internal string CountReading => DarkroomWords.Write(LocalText.Culture, "Files.Progress", ("done", Written.Count), ("total", Count));

    internal Option<string> Reading => (Writing, Finished, Written.Count) switch {
        (true, _, _) => DarkroomWords.Write(LocalText.Culture, "Files.Active"),
        (_, true, _) => DarkroomWords.Write(LocalText.Culture, "Files.Written"),
        (_, _, 0) => None,
        _ => CountReading,
    };

    internal Option<Progress> Indicator(Option<Error> failure)
        => failure.Map<Progress>(static error => new Progress.Failed(error))
            || Conversions.Present<Progress>(Writing, new Progress.Running(Some((Done: (long)Written.Count, Total: (long)files.Count))));

    internal Seq<Command<TItem>> Actions<TItem>(DarkroomState room, DeliveryPlan plan, Option<Error> failure, Option<T> selected = default) where TItem : notnull
        => failure.Bind(error => FileRows.Recovery<TItem>(room, error)).ToSeq()
            + (selected || Written.Head).Filter(static file => file.Receipt.IsSome
                && file.Identity is not FileIdentity.Companion { Export: OutputExport.Lut }).Map(file => (Command<TItem>)Row.Run<TItem>(
                DarkroomWords.Write(LocalText.Culture, "Files.Open"), _ => OutputProof.Open(room, plan, file))).ToSeq()
            + Conversions.Present<Command<TItem>>(!Written.IsEmpty, Row.Run<TItem>(DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"),
                _ => FileViewer.Reveal(Written.Map(static file => file.Destination)))).ToSeq();

    internal DeliverySize Size => DeliverySize.Of(files);
}
