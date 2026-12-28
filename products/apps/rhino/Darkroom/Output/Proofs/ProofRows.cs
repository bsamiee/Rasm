using System.Globalization;
using Darkroom.Cameras;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using Rhino;
using SkiaSharp;

namespace Darkroom.Output.Proofs;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProofRows {
    internal static bool HasProof(Workspace workspace, SessionView session)
        => workspace.View.OutputProof.IsSome || Previewed(workspace, session.Hover.Map(static held => held.Key)).IsSome;

    internal static Group<Workspace> Exploded { get; } = new() {
        Content = static (snapshot, _) => snapshot.Targets.Head.Map(workspace => Shown(workspace, snapshot)).IfNone([]),
    };

    private static Seq<Row<Workspace>> Shown(Workspace workspace, Snapshot<Workspace> snapshot) {
        CultureInfo culture = snapshot.Format.Culture;
        return workspace.View.OutputProof.Match(
            Some: proof => proof switch {
                OutputProof.Reading => Seq(Header(workspace, proof.Path, Located(workspace, proof), culture, Wording.Write(culture, "Files.Reading"))),
                OutputProof.Read read => Opened(workspace, read, culture),
                OutputProof.Comparison comparison => Compared(workspace, comparison, snapshot),
                OutputProof.Planned => Hovered(),
            },
            None: Hovered);

        Seq<Row<Workspace>> Hovered()
            => Previewed(workspace, snapshot.Hovered).Map(shown => Planned(workspace, shown.Plan, shown.File, shown.Focus, culture))
                .IfNone(() => workspace.View.OutputProof.Map(proof => Unavailable(workspace, proof, culture)).ToSeq());
    }

    private static Option<(DeliveryPlan Plan, PlannedFile File, Option<OutputProof.Detail> Focus)> Previewed(Workspace workspace, Option<Key> hovered)
        => from plan in workspace.Delivery.Plan
           let pin = workspace.View.OutputProof.Bind(static proof => proof is OutputProof.Planned planned ? Some(planned) : None)
           let series = plan.Series
           from file in pin.Match(
               Some: pinned => pinned.Locate(plan),
               None: () => (hovered.Bind(key => series.Find(files => key.Within(KeyOf(files)))) || series.Head).Map<PlannedFile>(static files => Representative(files, None)))
           select (plan, file, pin.Bind(static held => held.Focus));

    private static Option<(DeliveryPlan Plan, PlannedFile File)> Located(Workspace workspace, OutputProof proof)
        => workspace.Delivery.Plan.Bind(plan => proof.Locate(plan).Map(file => (plan, file)));

    private static Row<Workspace> Unavailable(Workspace workspace, OutputProof proof, CultureInfo culture)
        => Header(workspace, proof.Path, None, culture, Wording.Write(culture, "Files.Unavailable"));

    // --- [HEADERS]

    private static Row<Workspace> Header(Workspace workspace, FilePath path, Option<(DeliveryPlan Plan, PlannedFile File)> selected, CultureInfo culture,
        string detail, Option<View> action = default, bool opened = false)
        => Row.Show<Workspace>(nameof(OutputProof), _ => {
            FileProgress<PlannedFile> status = new(workspace.Delivery, selected.Map(static held => held.File).ToSeq());
            Option<string> reading = status.Failure.Map(static failure => failure.Error.Message)
                || (status.Finished ? status.Reading.Map(text => string.Join(" · ", text, FileRows.Bytes(status.Size.WrittenBytes))) : status.Reading);
            return new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Path.GetFileName(path.To())) { Role = TypeRole.Title, MaxLines = 2, Accessibility = new() { Role = AccessibilityRole.Heading } },
                new View.Text(string.Join(" · ", reading.ToSeq().Add(detail))) {
                    Role = TypeRole.Note, MaxLines = 3, Accessibility = new() { Role = AccessibilityRole.Status, Live = LiveRegion.Polite },
                },
                .. selected.Bind(held => Frames(workspace, held.Plan, held.File, culture)).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    .. action.ToSeq(),
                    .. Conversions.Present(status.Finished || opened, PanelLayout.Button(Wording.Write(culture, "Files.ShowInFinder"),
                        FileViewer.Reveal([path]))).ToSeq(),
                    .. Conversions.Present(workspace.View.OutputProof.IsSome, PanelLayout.Button(Wording.Write(culture, "Pill.Done"),
                        OutputProof.Close(workspace.Document))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ]) { Gap = Gap.Inner };
        });

    private static Option<View> Frames(Workspace workspace, DeliveryPlan plan, PlannedFile picked, CultureInfo culture)
        => from frame in picked.Frame
           let files = plan.Files.Filter(file => file.Target == picked.Target
               && file.Frame.Exists(source => source.Entry == frame.Entry)).Strict()
           where files.Count > 1 && workspace.View.OutputProof.Exists(proof => proof.Locate(plan) == Some(picked))
           let index = files.TakeWhile(file => file.Identity != picked.Identity).Count()
           let inspect = workspace.View.OutputProof.Exists(static proof => proof is OutputProof.Reading or OutputProof.Read)
           let steps = Steps(culture, files, index, "Files.PreviousFrame", "Files.NextFrame", file => OutputProof.Select(workspace, plan, file, inspect))
           select (View)new View.Flex(PhysicalAxis.Horizontal, [
               steps.Previous,
               new View.Text(Wording.Write(culture, "Files.FrameOf", ("frame", index + 1), ("total", files.Count))) { Role = TypeRole.Note },
               steps.Next,
           ]) { Gap = Gap.Inner };

    private static (View Previous, View Next) Steps<T>(CultureInfo culture, Seq<T> items, int index, string previous, string next, Func<T, IO<Unit>> choose)
        => (PanelLayout.Button(Wording.Write(culture, previous), items.Take(index).Last.Map(choose).ToFin(Wording.Reason(culture, "Refusal.First"))),
            PanelLayout.Button(Wording.Write(culture, next), items.At(index + 1).Map(choose).ToFin(Wording.Reason(culture, "Refusal.Last"))));

    private static Option<string> PrintDescription(PlannedFile.Print print, CultureInfo culture)
        => print.Extent.Map(size => Wording.PrintSize(new(size.Width, size.Height), Some(print.Resolution), culture));

    // --- [PRINTS]

    internal static CollectionView<Seq<PlannedFile.Print>> Listed(Workspace workspace, DeliveryPlan plan, Form<Workspace> form) {
        Seq<Seq<PlannedFile.Print>> series = plan.Series;
        Option<PlannedFile> selected = workspace.View.OutputProof.Bind(proof => proof.Locate(plan));
        Option<Key> chosen = selected.Bind(file => series.Find(files => files.Exists(print => print.Identity == file.Identity))).Map(KeyOf);
        IO<Unit> Activate(Seq<PlannedFile.Print> files) => OutputProof.Select(workspace, plan, Representative(files, selected));

        return new CollectionView<Seq<PlannedFile.Print>>(Bound.ReadOnly(new Key.Named(nameof(DeliveryPlan.Files)), Wording.Write(LocalText.Culture, "Files.Prints"), series),
            files => Listed(workspace, plan, files, Representative(files, selected)), KeyOf) {
            Arrangement = PanelLayout.Thumbnails(54f, 36f), Hover = form.State.Hovered, Ordered = false, Removable = false,
            Activated = Some(Activate),
        }.WithSelection(chosen, Activate);
    }

    private static PlannedFile.Print Representative(Seq<PlannedFile.Print> files, Option<PlannedFile> selected)
        => (selected.Bind(held => files.Find(file => file.Identity == held.Identity))
            || files.Find(static file => file.Receipt.IsSome)).IfNone(() => files[0]);

    private static Key KeyOf(Seq<PlannedFile.Print> files)
        => new Key.Path([new Key.Named(files[0].View.ToString("N")), new Key.Named(files[0].Output.Recipe.ToString("N"))]);

    private static Item<Seq<PlannedFile.Print>> Listed(Workspace workspace, DeliveryPlan plan, Seq<PlannedFile.Print> files, PlannedFile.Print file) {
        FileProgress<PlannedFile.Print> status = new(workspace.Delivery, files);
        OutputTarget target = file.Output;
        Fin<EffectChain> grade = plan.Grade(file);
        Option<EffectChain> preview = grade.ToOption();
        Option<(FilePath Path, Error Error)> failure = status.Failure || grade.Match(Succ: static _ => None, Fail: Some)
            .Map(error => (Path: file.Destination, Error: error));
        Option<Error> error = failure.Map(static held => held.Error);
        Seq<LayerKey> layers = preview.Map(stack => target.IncludedLayers(stack, Some(file.Channels.IfNone([])))).IfNone([]);
        bool compared = workspace.View.OutputProof.Exists(proof => proof is OutputProof.Comparison held && held.Prints.Exists(version => version == OutputProof.ComparedPrint.Of(file)));
        return new Item<Seq<PlannedFile.Print>>(file.DisplayName) {
            Note = Some(string.Join(" · ", [
                .. status.Reading.ToSeq(), FileRows.SizeText(status.Size),
                .. Count("Files.FrameCount", files.Count).ToSeq(),
                .. layers.Exists(static layer => layer is LayerKey.Matte) ? Seq<string>() : Count("Files.LayerCount", layers.Count).ToSeq(),
                .. PrintDescription(file, LocalText.Culture).ToSeq(),
                .. failure.Map(held => files.Count > 1
                    ? Wording.Write(LocalText.Culture, "Files.FrameFailed", ("name", Path.GetFileName(held.Path.To())), ("reason", held.Error.Message))
                    : held.Error.Message).ToSeq(),
            ])),
            Progress = status.Indicator(error),
            Actions = status.Actions<Seq<PlannedFile.Print>>(workspace, plan, error, Some(file)).Add(Row.Run<Seq<PlannedFile.Print>>(
                Wording.Write(LocalText.Culture, compared ? "Files.Proof.TakeOut" : "Files.Proof.Compare"), _ => OutputProof.Comparison.Toggle(workspace, plan, file))),
        }.Styled(picture: from stack in preview
                          from cover in target.Cover(stack, layers)
                          select (ItemPicture)new ItemPicture.Drawn(ProofImages.Displayed(
                              ProofImages.Print(workspace.Document, file, stack, cover), file.DisplayName, ProofImages.Mapping(target, cover))));

        static Option<string> Count(string key, int count)
            => Conversions.Present(count > 1, Wording.Write(LocalText.Culture, key, ("count", count)));
    }

    // --- [COMPARISON]

    private static Seq<Row<Workspace>> Compared(Workspace workspace, OutputProof.Comparison proof, Snapshot<Workspace> snapshot) {
        CultureInfo culture = snapshot.Format.Culture;
        RhinoDoc doc = workspace.Document;
        string Word(string key) => Wording.Write(culture, key);
        IO<Unit> Change(Func<OutputProof.Comparison, Option<OutputProof.Comparison>> change) => OutputProof.Comparison.Change(doc, change);
        Bound<UnitPoint> place = Bound.OnCommit(new Key.Named(nameof(OutputProof.Comparison.At)), Word("Files.Proof.Place"), proof.At,
            at => Change(held => held with { At = at }));

        return workspace.Delivery.Plan.Map(plan => (Plan: plan, Prints: proof.Shown(plan))).Filter(static shown => !shown.Prints.IsEmpty)
            .Map(shown => Arranged(shown.Plan, shown.Prints)).IfNone(() => Seq(Unavailable(workspace, proof, culture)));

        Seq<Row<Workspace>> Arranged(DeliveryPlan plan, Seq<(OutputProof.ComparedPrint Version, PlannedFile.Print Current, PlannedFile.Print Print)> prints) {
            bool joined = prints.Count > 1 && proof.Layout != ComparisonLayout.SideBySide;
            double finest = prints.Map(static row => row.Print.Resolution.PerInch).Max(0d);
            Seq<Fin<(string Title, LivePicture Whole, LivePicture Shown)>> pictures = prints.Map(row => row.Version.Grade(workspace, plan, row.Print).Map(grade => {
                LivePicture whole = Picture(row.Print, grade, None);
                string title = Titled(row.Version, row.Print);
                return (Title: prints.Count(other => string.Equals(Titled(other.Version, other.Print), title, StringComparison.Ordinal)) > 1 ? Rendered(row.Print) : title,
                    Whole: whole, Shown: proof.Enlarged
                    ? Picture(row.Print, grade, Some((proof.At, row.Print.Resolution.PerInch is > 0d and var own ? finest / own : 1d)))
                    : whole);
            })).Strict();
            Seq<View> described = prints.Map(row => Described(row.Version, row.Current, row.Print)).Strict();
            return Seq<Row<Workspace>>(
                Row.Show<Workspace>(nameof(OutputProof.Comparison), _ => new View.Flex(PhysicalAxis.Vertical, [
                    new View.Text(Wording.Write(culture, "Files.Proof.Compared", ("count", prints.Count))) {
                        Role = TypeRole.Title, MaxLines = 1, Accessibility = new() { Role = AccessibilityRole.Heading },
                    },
                    PanelLayout.Note(Word(prints.Count is 1 ? "Files.Proof.CompareHint"
                        : proof.Layout.Hint.IfNone(proof.Enlarged ? "Files.Proof.EnlargedHint" : "Files.Proof.PlaceHint"))),
                    .. Conversions.Present(prints.Count > 1, PanelLayout.Setting(Word("Files.Proof.Layout"), proof.Layout, toSeq(ComparisonLayout.Items),
                        layout => Word(layout.Caption), layout => Change(held => held with { Layout = layout }))).ToSeq(),
                    .. Conversions.Present(joined && proof.Layout == ComparisonLayout.Difference, PanelLayout.Setting(Word("Files.Proof.Gain"), proof.Gain, [1f, 4f, 16f],
                        gain => Wording.Write(culture, "Files.Proof.GainOf", ("gain", gain)), gain => Change(held => held with { Gain = gain }))).ToSeq(),
                    new View.Flex(PhysicalAxis.Horizontal,
                        PanelLayout.Button(Word(proof.Enlarged ? "Files.Proof.WholePrints" : "Files.Proof.PrintPixels"),
                            Change(static held => held with { Enlarged = !held.Enlarged })),
                        PanelLayout.Button(Word("Pill.Done"), OutputProof.Close(doc))) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner }),
                Row.Show<Workspace>(nameof(OutputProof.Comparison.Prints), _ => joined
                    ? new View.Flex(PhysicalAxis.Vertical, pictures.Traverse(identity).As().Match<View>(Succ: Drawn, Fail: static error => PanelLayout.Note(error.Message)).Grown(),
                        new View.Flex(PhysicalAxis.Horizontal, described.Map(static view => view.Stretched(PhysicalAxis.Horizontal))) { Gap = Gap.Group }) { Gap = Gap.Inner }.Grown()
                    : new View.Flex(PhysicalAxis.Horizontal, pictures.Zip(described).Map(View (row) => new View.Flex(PhysicalAxis.Vertical,
                        row.First.Match<View>(Succ: picture => Drawn([picture]), Fail: static error => PanelLayout.Note(error.Message)).Grown(), row.Second) { Gap = Gap.Inner }.Grown())) {
                        Gap = Gap.Group,
                    }.Grown()));
        }

        string Titled(OutputProof.ComparedPrint version, PlannedFile.Print print)
            => version.Look.Bind(workspace.Looks.FindStack).Map(look => look.DisplayName(culture)).IfNone(print.DisplayName);

        string Rendered(PlannedFile.Print print)
            => Wording.Write(culture, "Files.Proof.Rendered", ("when", Instant.FromDateTimeUtc(print.Source.Written).InZone(DarkroomPlugIn.Zone).LocalDateTime.ToString("g", culture)));

        LivePicture Picture(PlannedFile.Print print, EffectChain grade, Option<(UnitPoint At, double Scale)> detail) {
            LayerKey layer = print.Output.Cover(grade, print.Output.IncludedLayers(grade, Some(print.Channels.IfNone([])))).IfNone(static () => new LayerKey.Beauty());
            return ProofImages.Displayed(ProofImages.Print(doc, print, grade, layer, detail: detail), string.Join(" · ", print.DisplayName, Rendered(print)),
                ProofImages.Mapping(print.Output, layer), detail.IsSome);
        }

        View Drawn(Seq<(string Title, LivePicture Whole, LivePicture Shown)> pictures) {
            (string title, LivePicture whole, LivePicture last) = pictures[^1];
            Seq<ImageOverlay> mark = [new ImageMark.Point(place)];
            ImageView picture = new(last.Picture) { Rules = last.Rules, Overlays = proof.Enlarged ? [] : mark };
            View shown = pictures.Count is 1 ? picture with { Accessibility = last.Accessibility } : picture with {
                Caption = title,
                Compared = new ImageComparison(pictures.Init.Map(static row => new ComparedPicture(row.Shown.Picture) { Name = row.Title, Rules = row.Shown.Rules })) {
                    Shown = proof.Layout == ComparisonLayout.Difference
                        ? new ComparisonMode.Difference { Gain = Factor.Clamped(proof.Gain) }
                        : new ComparisonMode.Wipe(Dividers(proof.Divided(pictures.Count))),
                },
            };
            return !proof.Enlarged ? shown : new View.Layers(shown.Grown(), new ImageView(whole.Picture) {
                Rules = whole.Rules, Accessibility = whole.Accessibility, Overlays = mark, Width = PanelInterface.Fixed(120f), Height = PanelInterface.Fixed(90f),
            }) { Align = UnitPoint.Start };
        }

        Seq<Bound<Fraction>> Dividers(Seq<Fraction> dividers)
            => dividers.Map((at, index) => new Bound<Fraction>(new Key.Ordinal((uint)index).Under(new Key.Named(nameof(OutputProof.Comparison.Dividers))), Word("Files.Proof.Divider"), Some(at),
                edit => IO.lift(() => edit.Change(at)).Bind(next => Change(held => held with { Dividers = dividers.Map((kept, other) => other == index ? next : kept).Strict() }))) {
                Settable = true,
            }).Strict();

        View Described(OutputProof.ComparedPrint version, PlannedFile.Print current, PlannedFile.Print print)
            => new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Titled(version, print)) { Role = TypeRole.Label, MaxLines = 1 },
                PanelLayout.Note(Rendered(print)),
                .. PrintDescription(print, culture).Map<View>(PanelLayout.Note).ToSeq(),
                new Group<Workspace>([
                    Row.Run<Workspace>(Word("Files.Proof.Earlier"), state => OutputProof.Comparison.AddEarlier(state.Document, version, print)),
                    .. workspace.Looks.Stacks.Map<Row<Workspace>>(other => Row.Run<Workspace>(other.DisplayName(culture), _ =>
                        Change(held => held.Toggled(version with { Look = Some(other.Id) })))),
                ]) { Name = Word("Files.Proof.With"), Folded = true }.Button(snapshot),
                .. version.Render.Map<View>(render => PanelLayout.Button(Word("Files.Proof.UseRender"), OutputProof.Comparison.Use(doc, current, render))).ToSeq(),
                .. version.Look.Bind(workspace.Looks.FindStack).Map<View>(held => PanelLayout.Button(Word("Files.Proof.UseLook"), Used(print, held))).ToSeq(),
                PanelLayout.Button(Word("Files.Proof.TakeOut"), Change(held => held.Toggled(version))),
            ]) { Gap = Gap.Inner };

        IO<Unit> Used(PlannedFile.Print print, Looks.Look.Stack look)
            => IO.lift(workspace.Queue.Entries.Find(entry => entry.Id == print.View).ToFin(Fault.Of(FinishingReason.Missing, print.View)))
                .Bind(view => ViewRows.Edited(doc, Wording.Write(culture, "Undo.View.Look", ("view", view.Label), ("look", look.DisplayName(culture))),
                    queue => queue.Entries.Find(entry => entry.Id == view.Id).ToFin(Fault.Of(FinishingReason.Missing, view.Id))
                        .Map(entry => queue.Replaced(entry with { Look = Some(look.Id) }))));
    }

    // --- [SHEETS]

    private static Seq<Row<Workspace>> Planned(Workspace workspace, DeliveryPlan plan, PlannedFile file, Option<OutputProof.Detail> focus, CultureInfo culture) {
        return file switch {
            PlannedFile.Print print => plan.Grade(print).Match(Succ: stack => Printed(print, stack), Fail: error => Seq(Titled(error.Message))),
            PlannedFile.Auxiliary { Export: OutputExport.StMap } map => [
                Titled(Wording.Write(culture, "Files.Coordinates")),
                Row.Show<Workspace>(nameof(OutputProof.Sheet), _ => ProofImages.CoordinatePreview(plan, map).Grown()),
            ],
            PlannedFile.Auxiliary => [],
        };

        Row<Workspace> Titled(string detail)
            => Header(workspace, file.Destination, Some((plan, file)), culture, detail, Conversions.Present<View>(workspace.View.OutputProof.IsSome && file.Receipt.IsSome,
                PanelLayout.Button(Wording.Write(culture, "Files.Open"), OutputProof.Open(workspace, plan, file))));

        Seq<Row<Workspace>> Printed(PlannedFile.Print print, EffectChain stack) {
            OutputTarget target = print.Output;
            Seq<RenderChannel> channels = print.Channels.IfNone([]);
            Seq<string> absent = target.UnavailableGuides(stack, channels).Map(key => key.Title(stack, culture)).Strict();
            return Titled(string.Join(" · ", [
                Wording.Write(culture, target.SupportsLayers ? "Files.WhatOneFileHolds" : "Files.OnePictureAlone"),
                .. PrintDescription(print, culture).ToSeq(),
                .. Conversions.Present(!absent.IsEmpty,
                    Wording.Write(culture, "Files.GuidesUnavailable", ("layers", Wording.FormatList(absent, culture)))).ToSeq(),
            ])).Cons(Sheets(culture, target.Layers(stack, Some(channels)).Map(layer => Layer(workspace, print, stack, channels, layer, culture)).Strict(), print.Extent, focus,
                detail => OutputProof.Show(workspace, new OutputProof.Planned(print.Destination, print.Identity) { Focus = detail })));
        }
    }

    private static OutputProof.Sheet Layer(Workspace workspace, PlannedFile.Print print, EffectChain stack, Seq<RenderChannel> channels, LayerKey layer, CultureInfo culture) {
        OutputTarget target = print.Output;
        string title = target.SupportsLayers ? layer.Title(stack, culture) : Wording.Write(culture, "Files.Layer.Picture");
        bool omitted = target.SupportsLayers && target.Omitted.Contains(layer);
        Option<string> note = layer switch {
            LayerKey.Matte => "Files.Layer.MatteEach",
            LayerKey.Raw => "Files.Layer.AsRendered",
            LayerKey.Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera } } => "Files.Layer.InMeters",
            LayerKey.InverseDepth => "Files.Layer.InverseMeters",
            LayerKey.Position => "Files.Layer.WorldMeters",
            LayerKey.Effect => "Files.Proof.EffectChange",
            LayerKey.Beauty when target.SupportsLayers => "Files.Layer.AsLeaves",
            LayerKey.Beauty or LayerKey.Stage or LayerKey.Channel => None,
        };
        return new(new Key.Named(layer.ToString()), title, detail => ProofImages.Print(workspace.Document, print, stack, layer,
            Conversions.Present(layer is LayerKey.Effect && detail.IsNone, Wording.FilmGain(hovered: false)), detail.Map(static held => held.Exposure).IfNone(0f))) {
            Mapping = ProofImages.Mapping(target, layer),
            Lead = Wording.Write(culture, "Files.Proof.Proxy"),
            Note = note.Map(key => Wording.Write(culture, key)),
            Omitted = omitted,
            Actions = Conversions.Present<Command<OutputProof.Sheet>>(target.SupportsLayers && workspace.Delivery.Active.IsNone && workspace.View.OutputProof.IsSome,
                Row.Run<OutputProof.Sheet>(Wording.Write(culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", title)),
                    _ => FileRows.UpdateTarget(workspace, "Files.Layers", target, live => {
                        OutputTarget changed = live.ToggledLayer(layer);
                        return Fault.Unless(live.Layers(stack, Some(channels)).Exists(key => !changed.Omitted.Contains(key)), FinishingReason.Missing, nameof(OutputTarget.Layers))
                            .Map(_ => Some(changed));
                    }))).ToSeq(),
        };
    }

    private static Seq<Row<Workspace>> Opened(Workspace workspace, OutputProof.Read proof, CultureInfo culture) {
        Option<(DeliveryPlan Plan, PlannedFile File)> located = Located(workspace, proof);
        return proof.Result.Match(
            Succ: file => Header(workspace, proof.Path, located, culture, string.Join(" · ", [
                Wording.Write(culture, "Files.FromFolder", ("folder", proof.Path.Folder.To())),
                .. (proof.Focus.Bind(focus => file.Sheets.Find(sheet => sheet.Key == focus.Sheet)).Bind(static sheet => sheet.Extent) || file.Extent
                    || located.Bind(static held => held.File is PlannedFile.Print print ? print.Extent : None))
                    .Map(size => Wording.PrintSize(new(size.Width, size.Height), file.Resolution, culture)).ToSeq(),
                .. Wording.Light(file.Metadata, culture),
            ]), file.Camera.Map<View>(camera => PanelLayout.Button(Wording.Write(culture, "Files.RestoreCamera"),
                CameraNavigation.Start(workspace.Document, "Files.RestoreCamera", ViewRows.Stand(workspace.Document, camera)))), opened: true)
                .Cons(Sheets(culture, file.Sheets, file.Extent, proof.Focus, detail => OutputProof.Show(workspace, proof with { Focus = detail }))),
            Fail: error => Seq(Header(workspace, proof.Path, located, culture, error.Message, Some<View>(
                PanelLayout.Button(Wording.Write(culture, "Files.Retry"), OutputProof.Open(workspace, proof.Path, proof.File.Publication))))));
    }

    private static Seq<Row<Workspace>> Sheets(CultureInfo culture, Seq<OutputProof.Sheet> sheets, Option<PixelExtent> extent,
        Option<OutputProof.Detail> focus, Func<Option<OutputProof.Detail>, IO<Unit>> choose) {
        Seq<OutputProof.Sheet> readable = sheets.Filter(static sheet => !sheet.Deep).Strict();
        string Word(string key) => Wording.Write(culture, key);
        IO<Unit> Choose(Option<OutputProof.Sheet> sheet) => choose(sheet.Map(static held => new OutputProof.Detail(held.Key)));

        return (from detail in focus
                from sheet in readable.Find(held => held.Key == detail.Sheet)
                select Seq<Row<Workspace>>(Row.Show<Workspace>(nameof(OutputProof.Detail), _ => Enlarged(detail, sheet)))).IfNone(Slides);

        View Enlarged(OutputProof.Detail detail, OutputProof.Sheet sheet) {
            Option<DisplayMapping> mapping = ProofImages.Mapping(sheet.Mapping, detail.Channel);
            (View previous, View next) = Steps(culture, readable, readable.TakeWhile(held => held.Key != sheet.Key).Count(),
                "Files.Proof.PreviousLayer", "Files.Proof.NextLayer", held => Choose(Some(held)));
            return new View.Flex(PhysicalAxis.Vertical, [
                new View.Flex(PhysicalAxis.Horizontal, [PanelLayout.Button(Word("Files.Proof.AllLayers"), Choose(None)), previous, next]) { Gap = Gap.Inner },
                new View.Text(sheet.Label) { Role = TypeRole.Heading, MaxLines = 2 },
                new View.Text(string.Join(" · ", sheet.Lead.ToSeq().Add(ProofImages.MappingNote(mapping, culture)))) { Role = TypeRole.Note, MaxLines = 2 },
                .. Conversions.Present(!sheet.Channels.IsEmpty, PanelLayout.Setting(Word("Files.Proof.Channel"), detail.Channel,
                    Seq(Option<string>.None) + sheet.Channels.Map(Some), channel => channel.IfNone(() => Word("Files.Proof.Grouped")),
                    channel => choose(detail with { Channel = channel }))).ToSeq(),
                .. Conversions.Present(mapping.ForAll(static mode => mode is DisplayMapping.Color), PanelLayout.Setting(Word("Files.Proof.Exposure"), detail.Exposure,
                    toSeq(Enumerable.Range(-6, 13)).Map(static stops => (float)stops), stops => Wording.Write(culture, "Files.Proof.Stops", ("stops", stops.ToString("+0;-0;0", culture))),
                    stops => choose(detail with { Exposure = stops }))).ToSeq(),
                ProofImages.Displayed(sheet.Picture(Some(detail)), sheet.Label, mapping).Grown(),
            ]) { Gap = Gap.Inner }.Grown();
        }

        Seq<Row<Workspace>> Slides() {
            Arrangement.Sheets fan = PanelInterface.Sheets with {
                Aspect = extent.Map(static size => Factor.Clamped((float)size.Width / size.Height)).IfNone(Factor.Unit),
                Width = new StyleLength { Controls = 30f },
                WidthShare = Fraction.Create(0.64f),
                Rise = Some<StyleLength>(Gap.Row),
            };
            return [
                Row.Show<Workspace>(nameof(OutputProof.Detail), _ => PanelLayout.Setting(Word("Files.Proof.Layer"), Option<OutputProof.Sheet>.None, readable.Map(Some).Strict(),
                    sheet => sheet.Map(static held => held.Label).IfNone(() => Word("Files.Proof.AllLayers")), Choose)),
                new Items<Workspace, OutputProof.Sheet>(new Property<Workspace, Seq<OutputProof.Sheet>>(new Key.Named(nameof(OutputProof.Inspection.Sheets)), Word("Files.Proof.Layer"), _ => Some(sheets))) {
                    Identity = Some<Func<OutputProof.Sheet, Key>>(static sheet => sheet.Key),
                    Face = (_, sheet) => new Item<OutputProof.Sheet>(sheet.Label) {
                        Omitted = sheet.Omitted, Note = sheet.Note,
                        Actions = Conversions.Present<Command<OutputProof.Sheet>>(!sheet.Deep, Row.Run<OutputProof.Sheet>(Word("Files.Proof.Inspect"), next => Choose(Some(next)))).ToSeq() + sheet.Actions,
                    }.Styled(picture: Conversions.Present<ItemPicture>(!sheet.Deep, new ItemPicture.Drawn(ProofImages.Displayed(sheet.Picture(None), sheet.Label, sheet.Mapping)))),
                    Activated = Some<Func<Workspace, OutputProof.Sheet, IO<Unit>>>((_, sheet) => sheet.Deep ? unitIO : Choose(Some(sheet))),
                    Removable = false, Ordered = false,
                }.Styled(arrangement: sheets.Count switch {
                    1 => fan with { Tilt = SKMatrix.Identity, WidthShare = Fraction.Create(0.78f), Pitch = Limits.Open, Rise = None },
                    > 8 => PanelLayout.Thumbnails(124f, 82f) with { Height = Sizing.Fill },
                    _ => fan,
                }),
            ];
        }
    }
}
