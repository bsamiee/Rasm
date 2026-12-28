using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Storage.Files;

namespace Darkroom.Output.Delivery;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PrintRows {
    internal static CollectionView<Seq<PlannedFile.Print>> Listed(Workspace workspace, DeliveryPlan plan, Seq<PlannedFile.Print> prints, Form<Workspace> form) {
        Seq<Seq<PlannedFile.Print>> rows = Groups(prints);
        Key key = new Key.Named(nameof(DeliveryPlan.Files));
        string label = Wording.Write(LocalText.Culture, "Files.Prints");
        Option<PlannedFile> selected = workspace.View.OutputProof.Bind(proof => proof.Locate(plan));
        Option<Key> chosen = selected.Bind(file => rows.Find(series => series.Exists(print => print.Identity == file.Identity))).Map(Identity);
        IO<Unit> Activate(Seq<PlannedFile.Print> series) => OutputProof.Select(workspace, plan, Representative(series, selected));

        return new CollectionView<Seq<PlannedFile.Print>>(Bound.ReadOnly(key, label, rows),
            series => Face(workspace, plan, series, Representative(series, selected)), Identity) {
            Arrangement = PanelLayout.Thumbnails(54f, 36f), Hover = form.State.Hovered, Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = Some(Activate),
        }.WithSelection(chosen, Activate);
    }

    internal static Seq<Seq<PlannedFile.Print>> Groups(Seq<PlannedFile.Print> prints)
        => toSeq(prints.GroupBy(static file => (file.View, file.Output.Recipe), static (_, files) => toSeq(files).Strict())).Strict();

    internal static PlannedFile.Print Representative(Seq<PlannedFile.Print> series, Option<PlannedFile> selected)
        => (selected.Bind(held => series.Find(file => file.Identity == held.Identity))
            || series.Find(static file => file.Receipt.IsSome)).IfNone(() => series[0]);

    internal static Key Identity(Seq<PlannedFile.Print> series)
        => new Key.Path([new Key.Named(series[0].View.ToString("N")), new Key.Named(series[0].Output.Recipe.ToString("N"))]);

    private static Item<Seq<PlannedFile.Print>> Face(Workspace workspace, DeliveryPlan plan, Seq<PlannedFile.Print> series, PlannedFile.Print file) {
        FileProgress<PlannedFile.Print> status = new(workspace.Delivery, series);
        OutputTarget target = file.Output;
        Fin<EffectChain> grade = plan.Grade(file);
        Option<EffectChain> preview = grade.ToOption();
        Option<(FilePath Path, Error Error)> failure = status.Failure || grade.Match(Succ: static _ => None, Fail: Some)
            .Map(error => (Path: file.Destination, Error: error));
        Option<Error> error = failure.Map(static held => held.Error);
        Seq<LayerKey> layers = preview.Map(stack => target.IncludedLayers(stack, Some(file.Channels.IfNone([])))).IfNone([]);
        bool beside = workspace.View.OutputProof.Exists(proof => proof is OutputProof.Beside held && held.Prints.Exists(version => version == new OutputProof.ComparedPrint(file.Identity)));
        return new Item<Seq<PlannedFile.Print>>(file.DisplayName) {
            Note = Some(string.Join(" · ", [
                .. status.Reading.ToSeq(), FileRows.SizeText(status.Size),
                .. Count("Files.FrameCount", series.Count).ToSeq(),
                .. layers.Exists(static layer => layer is LayerKey.Matte) ? Seq<string>() : Count("Files.LayerCount", layers.Count).ToSeq(),
                .. ProofRows.PrintDescription(file, LocalText.Culture).ToSeq(),
                .. failure.Map(held => series.Count > 1
                    ? Wording.Write(LocalText.Culture, "Files.FrameFailed", ("name", Path.GetFileName(held.Path.To())), ("reason", held.Error.Message))
                    : held.Error.Message).ToSeq(),
            ])),
            Progress = status.Indicator(error),
            Actions = status.Actions<Seq<PlannedFile.Print>>(workspace, plan, error, Some(file)).Add(Row.Run<Seq<PlannedFile.Print>>(
                Wording.Write(LocalText.Culture, beside ? "Files.Proof.TakeOut" : "Files.Proof.Compare"), _ => OutputProof.Beside.Toggle(workspace, plan, file))),
        }.Styled(picture: from stack in preview
                          from cover in target.Cover(stack, layers)
                          select (ItemPicture)new ItemPicture.Drawn(ProofImages.Displayed(
                              ProofImages.Print(workspace.Document, file, stack, cover), file.DisplayName, ProofImages.Mapping(target, cover))));
    }

    private static Option<string> Count(string key, int count)
        => Conversions.Present(count > 1, Wording.Write(LocalText.Culture, key, ("count", count)));
}
