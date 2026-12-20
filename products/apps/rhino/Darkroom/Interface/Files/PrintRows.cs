using Rasm.Skia.Editing.Properties;
using Darkroom.Output;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia;
using Rasm.Storage.Files;

namespace Darkroom.Interface.Files;

internal static class PrintRows {
    internal static CollectionView<Seq<PlannedFile.Print>> Listed(DarkroomState room, DeliveryPlan plan, Seq<PlannedFile.Print> prints, Form<DarkroomState> form) {
        Seq<Seq<PlannedFile.Print>> rows = toSeq(prints.GroupBy(static file => (file.View, file.Index), static (_, files) => toSeq(files).Strict())).Strict();
        Key key = new Key.Named(nameof(DeliveryPlan.Files));
        string label = DarkroomWords.Write("Files.Prints");
        Option<FilePath> selected = room.View.OutputProof.Bind(proof => proof switch {
            OutputProof.Planned pinned => pinned.Locate(plan).Map(static file => file.Destination),
            _ => Conversions.Present(proof.Delivery == Some(plan.Key), proof.Path),
        });
        Option<Key> chosen = selected.Bind(path => rows.Find(series => series.Exists(file => file.Destination == path))).Map(Identity);
        IO<Unit> Activate(Seq<PlannedFile.Print> series) => (selected.Bind(path => series.Find(file => file.Destination == path))
            || series.Find(file => room.Delivery.Written.ContainsKey(file.Destination)) || series.Head).Map(file => OutputProof.Select(room, file.Destination, plan.Key)).IfNone(unitIO);

        return new CollectionView<Seq<PlannedFile.Print>>(Bound.ReadOnly(key, label, rows),
            series => Face(room, plan, series), Identity) {
            Arrangement = PanelLayout.Thumbnails(54f, 36f), Hover = form.State.Hovered, Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = Some<Func<Seq<PlannedFile.Print>, IO<Unit>>>(Activate),
        }.WithSelection(chosen, Activate);
    }

    internal static Key.Named KeyOf(FilePath path) => new(path.To());

    internal static Fin<EffectChain> Grade(DeliveryPlan plan, OutputTarget target, PlannedFile.Print file)
        => target.UsesGrade ? plan.Grade(file.View) : EffectChain.Empty;

    private static Key Identity(Seq<PlannedFile.Print> series) => KeyOf(series[0].Destination);

    private static Item<Seq<PlannedFile.Print>> Face(DarkroomState room, DeliveryPlan plan, Seq<PlannedFile.Print> series) {
        PlannedFile.Print first = series[0];
        FileProgress<PlannedFile.Print> status = new(room.Delivery, series);
        Option<(OutputTarget Target, Fin<EffectChain> Stack)> graded = plan.Capture.Targets.At(first.Index)
            .Map(target => (target, Grade(plan, target, first)));
        Option<(OutputTarget Target, EffectChain Stack)> preview = graded.Bind(proof => proof.Stack.ToOption().Map(stack => (proof.Target, stack)));
        Option<(FilePath Path, Error Error)> failure = status.Failure || graded.Bind(proof =>
            proof.Stack.Match<Option<Error>>(Succ: static _ => None, Fail: Some)).Map(error => (first.Destination, error));
        Option<Error> error = failure.Map(static held => held.Error);
        int layers = preview.Map(proof => proof.Target.IncludedLayers(proof.Stack, Some(first.Channels.IfNone([]))).Count).IfNone(0);
        return new Item<Seq<PlannedFile.Print>>(first.DisplayName) {
            Picture = preview.Map<ItemPicture>(proof => new ItemPicture.Drawn(ProofImages.Displayed(
                ProofImages.Print(room.Document, first, proof.Target, proof.Stack, new LayerKey.Beauty()), first.DisplayName, None))),
            Note = Some(string.Join(" · ", [
                .. status.Reading.ToSeq(), FileRows.SizeText(status.Bytes, !status.Finished),
                .. Count("Files.FrameCount", series.Count).ToSeq(), .. Count("Files.LayerCount", layers).ToSeq(),
                .. ProofRows.PrintDescription(first, LocalText.Culture).ToSeq(),
                .. failure.Map(held => series.Count > 1
                    ? DarkroomWords.Write("Files.FrameFailed", ("name", Path.GetFileName(held.Path.To())), ("reason", held.Error.Message))
                    : held.Error.Message).ToSeq(),
            ])),
            Progress = status.Indicator(error),
            Actions = status.Actions<Seq<PlannedFile.Print>>(room, plan.Key, error),
        };
    }

    private static Option<string> Count(string key, int count)
        => Conversions.Present(count > 1, DarkroomWords.Write(key, ("count", count)));
}
