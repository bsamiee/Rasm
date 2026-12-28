using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Parts;
using Rasm.Traversals;

namespace Darkroom.Output.Delivery;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CompanionRows {
    private static readonly Field<Bound<bool>, bool> s_included = new Field<Bound<bool>, bool>(new Property<Bound<bool>, bool>(new Key.Named(nameof(OutputExport)), nameof(OutputExport),
        static option => option.Value) {
        Write = Some<Func<Bound<bool>, bool, Fin<Bound<bool>>>>(static (option, on) => option with { Value = Some(on) }),
    }).Styled(control: ControlKind.Check);

    internal static View Body(Workspace workspace, Form<Workspace> form) {
        bool editable = workspace.Delivery.Active.IsNone;
        Option<DeliveryPlan> plan = workspace.Delivery.Plan;
        (Bound<bool> Toggle, bool Table)[] options = [
            (Property.Of(static (Workspace state) => state.Queue.Output.ExportLut).In(form.State) with {
                Name = Wording.Write(LocalText.Culture, "Files.Lut", ("look", FileRows.LookName(workspace))), Settable = editable,
            }, true),
            (Property.Of(static (Workspace state) => state.Queue.Output.ExportStMap).In(form.State) with {
                Name = Wording.Write(LocalText.Culture, "Files.LensMap"), Settable = editable,
            }, false),
        ];
        Seq<PlannedFile.Auxiliary> files = plan.Map(static held => toSeq(held.Files.OfType<PlannedFile.Auxiliary>()).Strict()).IfNone([]);
        HashMap<Key, (bool Table, Seq<PlannedFile.Auxiliary> Files, FileProgress<PlannedFile.Auxiliary> Status)> families = toHashMap(options.Select(option => {
            Seq<PlannedFile.Auxiliary> candidates = files.Filter(file => (file.Export is OutputExport.Lut) == option.Table).Strict();
            return (option.Toggle.Key, (option.Table, candidates, new FileProgress<PlannedFile.Auxiliary>(workspace.Delivery, candidates)));
        }));
        Seq<Bound<bool>> toggles = toSeq(options).Map(static option => option.Toggle);
        Key key = new Key.Named(nameof(OutputExport));
        string title = Wording.Write(LocalText.Culture, "Files.Include");
        Selection selection = new Selection.One(toggles.Find(option => families[option.Key].Status.Writing).Map(static option => option.Key));
        return PanelLayout.Section(title, [new CollectionView<Bound<bool>>(new Bound<Seq<Bound<bool>>>(key, title, Some(toggles),
            edit => edit.Phase == EditPhase.Commit
                ? IO.lift(edit.Change(toggles)).Bind(next => next.Filter(option => !toggles.Exists(held => held.Key == option.Key && held.Value == option.Value))
                    .MapM(static option => option.Write(EditPhase.Commit, option.Value.Exists(static on => on))).Map(unit))
                : unitIO) { Settable = editable }, option => {
                (bool Table, Seq<PlannedFile.Auxiliary> Files, FileProgress<PlannedFile.Auxiliary> Status) family = families[option.Key];
                return Face(workspace, plan, option, family.Table, family.Files, family.Status);
            }, static option => option.Key) {
            Arrangement = PanelLayout.Thumbnails(54f, 36f),
            Chosen = Some(new Bound<Selection>(key, title, Some(selection), static _ => unitIO)),
            Ordered = false, Removable = false, Pictures = form.Pictures,
            Activated = Conversions.Present<Func<Bound<bool>, IO<Unit>>>(editable, static option => option.Write(EditPhase.Commit, !option.Value.Exists(static on => on))),
        }]);
    }

    private static Item<Bound<bool>> Face(Workspace workspace, Option<DeliveryPlan> plan, Bound<bool> option, bool table,
        Seq<PlannedFile.Auxiliary> files, FileProgress<PlannedFile.Auxiliary> status) {
        Option<Error> error = status.Failure.Map(static failure => failure.Error);
        Seq<string> excluded = table ? workspace.Picture.LutOmitted.Map(static effect => effect.Kind.Name).Distinct().Strict() : [];
        string detail = table ? excluded.IsEmpty ? Wording.Write(LocalText.Culture, "Files.LutPointColor") : Wording.LutOmitted(excluded, LocalText.Culture)
            : Wording.Write(LocalText.Culture, "Files.Coordinates");
        Option<string> unavailable = plan.Filter(held => !table && held.Unmapped > 0).Map(held => Wording.Write(LocalText.Culture, "Files.MapUnavailable", ("count", held.Unmapped)));
        Option<ItemPicture> picture = table
            ? workspace.Picture.Frame.Map<ItemPicture>(_ => new ItemPicture.Live((option.Key, workspace.Picture.SourceId, workspace.Picture.Revision, workspace.Stack, workspace.Picture.LutOmitted),
                size => RenderPicture.Frame(PictureCache.Of(workspace.Document), workspace,
                    EffectChain.Validated(toSeq(workspace.Stack.Effects.Except(workspace.Picture.LutOmitted))), None, size)))
            : from held in plan
              from first in files.Head
              select (ItemPicture)new ItemPicture.Drawn(ProofImages.CoordinatePreview(held, first));
        return new Item<Bound<bool>>(option.Name) {
            Omitted = !option.Value.Exists(static on => on),
            On = Some(s_included with { Name = option.Name }),
            Reading = Some(status.Count > 1 ? Wording.Write(LocalText.Culture, "Files.Count", ("count", status.Count))
                : table ? LutFormat.Cube.Extension : OutputTarget.Exr.Suffix.To()),
            Note = Some(string.Join(" · ", status.Reading.ToSeq().Add(detail) + unavailable.ToSeq() + error.Map(static failure => failure.Message).ToSeq())),
            Progress = status.Indicator(error),
            Actions = plan.Map(held => status.Actions<Bound<bool>>(workspace, held, error)).IfNone([])
                + (from held in plan
                   from first in files.Head
                   where !table && status.Written.IsEmpty
                   select (Command<Bound<bool>>)Row.Run<Bound<bool>>(Wording.Write(LocalText.Culture, "Files.Proof.Inspect"),
                       _ => OutputProof.Select(workspace, held, first))).ToSeq(),
        }.Styled(picture: picture);
    }
}
