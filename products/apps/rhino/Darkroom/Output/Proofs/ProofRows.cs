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
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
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
        => workspace.View.OutputProof.IsSome || Preview(workspace, session.Hover.Map(static held => held.Key)).IsSome;

    private static Option<(DeliveryPlan Plan, PlannedFile File, Option<OutputProof.Planned> Pin)> Preview(Workspace workspace, Option<Key> hovered)
        => from plan in workspace.Delivery.Plan
           let pin = workspace.View.OutputProof.Bind(static proof => proof is OutputProof.Planned planned ? Some(planned) : None)
           from file in pin.Match(
               Some: pinned => pinned.Locate(plan),
               None: () => {
                   Seq<Seq<PlannedFile.Print>> groups = PrintRows.Groups(toSeq(plan.Files.OfType<PlannedFile.Print>()));
                   return (hovered.Bind(key => groups.Find(series => key.Within(PrintRows.Identity(series)))) || groups.Head)
                       .Map<PlannedFile>(series => PrintRows.Representative(series, None));
               })
           select (plan, file, pin);

    internal static Group<Workspace> Exploded { get; } = new() {
        Content = static (snapshot, _) => snapshot.Targets.Head.Map(workspace => {
            CultureInfo culture = snapshot.Format.Culture;
            Seq<Row<Workspace>> Planned() => Preview(workspace, snapshot.Hovered).Map(selected => selected.File switch {
                PlannedFile.Print print => PlannedPrint(workspace, selected.Plan, print, selected.Pin, culture),
                PlannedFile.Auxiliary { Export: OutputExport.StMap } map => PlannedMap(workspace, selected.Plan, map, culture),
                PlannedFile.Auxiliary => [],
            }).IfNone(() => workspace.View.OutputProof.Map(
                proof => Header(workspace, proof.Path, None, culture, Wording.Write(culture, "Files.Unavailable"))).ToSeq());
            return workspace.View.OutputProof.Match(
                Some: proof => proof switch {
                    OutputProof.Reading reading => Seq(Header(workspace, reading.Path, Located(workspace, reading), culture, Wording.Write(culture, "Files.Reading"))),
                    OutputProof.Read actual => Opened(workspace, actual, culture),
                    OutputProof.Comparison comparison => Compared(workspace, comparison, snapshot),
                    OutputProof.Planned => Planned(),
                },
                None: Planned);
        }).IfNone([]),
    };

    private static Seq<Row<Workspace>> Compared(Workspace workspace, OutputProof.Comparison proof, Snapshot<Workspace> snapshot) {
        CultureInfo culture = snapshot.Format.Culture;
        RhinoDoc doc = workspace.Document;
        string Word(string key) => Wording.Write(culture, key);
        IO<Unit> Change(Func<OutputProof.Comparison, Option<OutputProof.Comparison>> change) => OutputProof.Comparison.Change(doc, change);
        Bound<UnitPoint> place = Bound.OnCommit(new Key.Named(nameof(OutputProof.Comparison.At)), Word("Files.Proof.Place"), proof.At,
            at => Change(held => held with { At = at }));
        Seq<ImageOverlay> marks = proof.Enlarged ? [] : [new ImageMark.Point(place)];

        return workspace.Delivery.Plan.Map(plan => (Plan: plan, Prints: proof.Shown(plan))).Filter(static shown => !shown.Prints.IsEmpty).Match(
            Some: shown => {
                bool joined = shown.Prints.Count > 1 && proof.Layout != ComparisonLayout.SideBySide;
                double finest = shown.Prints.Map(static row => row.Print.Resolution.PerInch).Max(0d);
                Seq<Fin<(string Title, LivePicture Whole, LivePicture Shown)>> pictures = shown.Prints.Map(row => row.Version.Grade(workspace, shown.Plan, row.Print).Map(grade => {
                    LivePicture whole = Picture(row.Print, grade, None);
                    string title = Titled(row.Version, row.Print);
                    return (Title: shown.Prints.Count(other => string.Equals(Titled(other.Version, other.Print), title, StringComparison.Ordinal)) > 1 ? Rendered(row.Print) : title,
                        Whole: whole, Shown: proof.Enlarged
                        ? Picture(row.Print, grade, Some((proof.At, row.Print.Resolution.PerInch is > 0d and var own ? finest / own : 1d)))
                        : whole);
                })).Strict();
                Seq<View> described = shown.Prints.Map(row => Described(row.Version, row.Current, row.Print)).Strict();
                return Seq<Row<Workspace>>(
                    Row.Show<Workspace>(nameof(OutputProof.Comparison), _ => new View.Flex(PhysicalAxis.Vertical, [
                        new View.Text(Wording.Write(culture, "Files.Proof.Compared", ("count", shown.Prints.Count))) {
                            Role = TypeRole.Title, MaxLines = 1, Spoken = Accessible.Derived with { Role = AccessRole.Heading },
                        },
                        PanelLayout.Note(Word(shown.Prints.Count is 1 ? "Files.Proof.CompareHint"
                            : proof.Layout.Hint.IfNone(proof.Enlarged ? "Files.Proof.EnlargedHint" : "Files.Proof.PlaceHint"))),
                        .. Conversions.Present(shown.Prints.Count > 1, PanelLayout.Setting(Word("Files.Proof.Layout"), proof.Layout, toSeq(ComparisonLayout.Items),
                            layout => Word(layout.Caption), layout => Change(held => held with { Layout = layout }))).ToSeq(),
                        .. Conversions.Present(joined && proof.Layout == ComparisonLayout.Difference, PanelLayout.Setting(Word("Files.Proof.Gain"), proof.Gain, [1f, 4f, 16f],
                            gain => Wording.Write(culture, "Files.Proof.GainOf", ("gain", gain)), gain => Change(held => held with { Gain = gain }))).ToSeq(),
                        new View.Flex(PhysicalAxis.Horizontal,
                            PanelLayout.Button(Word(proof.Enlarged ? "Files.Proof.WholePrints" : "Files.Proof.PrintPixels"),
                                Some(Change(static held => held with { Enlarged = !held.Enlarged }))),
                            PanelLayout.Button(Word("Pill.Done"), Some(OutputProof.Close(doc)))) { Gap = Gap.Inner },
                    ]) { Gap = Gap.Inner }),
                    Row.Show<Workspace>(nameof(OutputProof.Comparison.Prints), _ => joined
                        ? new View.Flex(PhysicalAxis.Vertical, pictures.Traverse(identity).As().Match<View>(Succ: Joined, Fail: static error => PanelLayout.Note(error.Message)).Grown(),
                            new View.Flex(PhysicalAxis.Horizontal, described.Map(static view => view.Stretched(PhysicalAxis.Horizontal))) { Gap = Gap.Group }) { Gap = Gap.Inner }.Grown()
                        : new View.Flex(PhysicalAxis.Horizontal, pictures.Zip(described).Map(View (row) => new View.Flex(PhysicalAxis.Vertical,
                            row.First.Match<View>(Succ: Single, Fail: static error => PanelLayout.Note(error.Message)).Grown(), row.Second) { Gap = Gap.Inner }.Grown())) {
                            Gap = Gap.Group,
                        }.Grown()));
            },
            None: () => Seq(Header(workspace, proof.Path, None, culture, Word("Files.Unavailable"))));

        string Titled(OutputProof.ComparedPrint version, PlannedFile.Print print)
            => version.Look.Bind(workspace.Looks.FindStack).Map(look => look.DisplayName(culture)).IfNone(print.DisplayName);

        string Rendered(PlannedFile.Print print)
            => Wording.Write(culture, "Files.Proof.Rendered", ("when", Instant.FromDateTimeUtc(print.Source.Written).InZone(DarkroomPlugIn.Zone).LocalDateTime.ToString("g", culture)));

        LivePicture Picture(PlannedFile.Print print, EffectChain grade, Option<(UnitPoint At, double Scale)> detail) {
            LayerKey layer = print.Output.Cover(grade, print.Output.IncludedLayers(grade, Some(print.Channels.IfNone([])))).IfNone(static () => new LayerKey.Beauty());
            return ProofImages.Displayed(ProofImages.Print(doc, print, grade, layer, detail: detail), string.Join(" · ", print.DisplayName, Rendered(print)),
                ProofImages.Mapping(print.Output, layer), detail.IsSome);
        }

        View Placed(LivePicture whole, View shown)
            => proof.Enlarged
                ? new View.Layers(shown.Grown(), new ImageView(whole.Picture) {
                    Rules = whole.Rules, Spoken = whole.Spoken, Overlays = [new ImageMark.Point(place)],
                    BoxSizing = new BoxSizing(PanelInterface.Fixed(120f), PanelInterface.Fixed(90f)),
                }) { Align = UnitPoint.Start }
                : shown;

        View Single((string Title, LivePicture Whole, LivePicture Shown) picture)
            => Placed(picture.Whole, new ImageView(picture.Shown.Picture) { Rules = picture.Shown.Rules, Spoken = picture.Shown.Spoken, Overlays = marks });

        View Joined(Seq<(string Title, LivePicture Whole, LivePicture Shown)> pictures) {
            (string title, LivePicture whole, LivePicture last) = pictures[^1];
            return Placed(whole, new ImageView(last.Picture) {
                Rules = last.Rules,
                Caption = title,
                Overlays = marks,
                Compared = new ImageComparison(pictures.Init.Map(static row => new ComparedPicture(row.Shown.Picture) { Name = row.Title, Rules = row.Shown.Rules })) {
                    Shown = proof.Layout == ComparisonLayout.Difference
                        ? new ComparisonMode.Difference { Gain = Factor.Clamped(proof.Gain) }
                        : new ComparisonMode.Wipe(Dividers(proof.Divided(pictures.Count))),
                },
            });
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
                new View.Opening(new View.Layers(new View.Text(Word("Files.Proof.With")) { Role = TypeRole.Body, MaxLines = 1 }) {
                    Align = UnitPoint.Center, Style = StyleRole.Button,
                    Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Word("Files.Proof.With") },
                }, new Lazy<View>(() => new Menu<Workspace>([
                    Row.Run<Workspace>(Word("Files.Proof.Earlier"), state => OutputProof.Comparison.AddEarlier(state.Document, version, print)),
                    .. workspace.Looks.Stacks.Map<Row<Workspace>>(other => Row.Run<Workspace>(other.DisplayName(culture), _ =>
                        Change(held => held.Toggled(version with { Look = Some(other.Id) })))),
                ], snapshot))),
                .. version.Render.Map<View>(render => PanelLayout.Button(Word("Files.Proof.UseRender"), Some(OutputProof.Comparison.Use(doc, current, render)))).ToSeq(),
                .. version.Look.Bind(workspace.Looks.FindStack).Map<View>(held => PanelLayout.Button(Word("Files.Proof.UseLook"), Some(Used(print, held)))).ToSeq(),
                PanelLayout.Button(Word("Files.Proof.TakeOut"), Some(Change(held => held.Toggled(version)))),
            ]) { Gap = Gap.Inner };

        IO<Unit> Used(PlannedFile.Print print, Looks.Look.Stack look)
            => IO.lift(workspace.Queue.Entries.Find(entry => entry.Id == print.View).ToFin(Fault.Of(FinishingReason.Missing, print.View)))
                .Bind(view => ViewRows.Edited(doc, Wording.Write(culture, "Undo.View.Look", ("view", view.Label), ("look", look.DisplayName(culture))),
                    queue => queue.Entries.Find(entry => entry.Id == view.Id).ToFin(Fault.Of(FinishingReason.Missing, view.Id))
                        .Map(entry => queue.Replaced(entry with { Look = Some(look.Id) }))));
    }

    private static Seq<Row<Workspace>> PlannedPrint(Workspace workspace, DeliveryPlan plan, PlannedFile.Print print,
        Option<OutputProof.Planned> selected, CultureInfo culture) {
        OutputTarget target = print.Output;
        return plan.Grade(print).Match(
            Succ: stack => {
                Option<Seq<RenderChannel>> channels = Some(print.Channels.IfNone([]));
                Seq<LayerKey> layers = target.Layers(stack, channels).Strict();
                Seq<string> absent = target.UnavailableGuides(stack, channels.IfNone([])).Map(key => key.Title(stack, culture)).Strict();
                string Name(LayerKey layer) => target.SupportsLayers ? layer.Title(stack, culture) : Wording.Write(culture, "Files.Layer.Picture");
                IO<Unit> Choose(Option<LayerKey> layer) => OutputProof.Plan(workspace, print, layer.Map(key => (key, 0f)));
                Option<(LayerKey Layer, float Exposure)> focused = selected.Bind(static proof => proof.Focus).Filter(focus => layers.Exists(layer => layer == focus.Layer));
                string summary = string.Join(" · ", [
                    Wording.Write(culture, target.SupportsLayers ? "Files.WhatOneFileHolds" : "Files.OnePictureAlone"),
                    .. PrintDescription(print, culture).ToSeq(),
                    .. Conversions.Present(!absent.IsEmpty,
                        Wording.Write(culture, "Files.GuidesUnavailable", ("layers", Wording.FormatList(absent, culture)))).ToSeq(),
                ]);
                return Header(workspace, print.Destination, Some<(DeliveryPlan, PlannedFile)>((plan, print)), culture, summary, CanOpen(workspace, plan, print, culture))
                    .Cons(focused.Map(focus => Seq(Focused(workspace, print, target, stack, layers, Choose, Name(focus.Layer), focus, culture)))
                        .IfNone(() => Slides(culture, layers, print.Extent, static key => new Key.Named(key.ToString()), Name,
                            layer => PlannedSheet(workspace, print, target, stack, channels, layer, Name(layer), culture), static _ => true, Choose)));
            },
            Fail: error => Seq(Header(workspace, print.Destination, Some<(DeliveryPlan, PlannedFile)>((plan, print)), culture, error.Message)));
    }

    private static Seq<Row<Workspace>> PlannedMap(Workspace workspace, DeliveryPlan plan, PlannedFile.Auxiliary file, CultureInfo culture)
        => [
            Header(workspace, file.Destination, Some<(DeliveryPlan, PlannedFile)>((plan, file)), culture, Wording.Write(culture, "Files.Coordinates"),
                CanOpen(workspace, plan, file, culture)),
            Row.Show<Workspace>(nameof(OutputProof.Sheet), _ => ProofImages.CoordinatePreview(plan, file).Grown()),
        ];

    private static Option<View> CanOpen(Workspace workspace, DeliveryPlan plan, PlannedFile file, CultureInfo culture)
        => Conversions.Present<View>(workspace.View.OutputProof.IsSome && file.Receipt.IsSome,
            PanelLayout.Button(Wording.Write(culture, "Files.Open"), OutputProof.Open(workspace, plan, file)));

    private static Option<(DeliveryPlan Plan, PlannedFile File)> Located(Workspace workspace, OutputProof proof)
        => from plan in workspace.Delivery.Plan
           from file in proof.Locate(plan)
           select (plan, file);

    private static Row<Workspace> Header(Workspace workspace, FilePath path, Option<(DeliveryPlan Plan, PlannedFile File)> selected, CultureInfo culture,
        string detail, Option<View> action = default, bool opened = false)
        => Row.Show<Workspace>(nameof(OutputProof), _ => {
            FileProgress<PlannedFile> status = new(workspace.Delivery, selected.Map(static held => held.File).ToSeq());
            Option<string> reading = status.Failure.Map(static failure => failure.Error.Message)
                || (status.Finished ? status.Reading.Map(text => string.Join(" · ", text, FileRows.Bytes(status.Size.WrittenBytes))) : status.Reading);
            return new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Path.GetFileName(path.To())) { Role = TypeRole.Title, MaxLines = 2, Spoken = Accessible.Derived with { Role = AccessRole.Heading } },
                new View.Text(string.Join(" · ", reading.ToSeq().Add(detail))) {
                    Role = TypeRole.Note, MaxLines = 3, Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
                },
                .. selected.Bind(held => Series(workspace, held.Plan, held.File, culture)).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    .. action.ToSeq(),
                    .. Conversions.Present(status.Finished || opened, PanelLayout.Button(Wording.Write(culture, "Files.ShowInFinder"),
                        FileViewer.Reveal([path]))).ToSeq(),
                    .. Conversions.Present(workspace.View.OutputProof.IsSome, PanelLayout.Button(Wording.Write(culture, "Pill.Done"),
                        OutputProof.Close(workspace.Document))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ]) { Gap = Gap.Inner };
        });

    private static Option<View> Series(Workspace workspace, DeliveryPlan plan, PlannedFile picked, CultureInfo culture)
        => from frame in picked.Frame
           let files = plan.Files.Filter(file => file.Target == picked.Target
               && file.Frame.Exists(source => source.Entry == frame.Entry)).Strict()
           where files.Count > 1 && workspace.View.OutputProof.Exists(proof => proof.Locate(plan) == Some(picked))
           let index = files.TakeWhile(file => file.Identity != picked.Identity).Count()
           let inspect = workspace.View.OutputProof.Exists(static proof => proof is OutputProof.Reading or OutputProof.Read)
           select (View)new View.Flex(PhysicalAxis.Horizontal, [
               PanelLayout.Button(Wording.Write(culture, "Files.PreviousFrame"),
                   files.Take(index).Last.Map(file => OutputProof.Select(workspace, plan, file, inspect))),
               new View.Text(Wording.Write(culture, "Files.FrameOf", ("frame", index + 1), ("total", files.Count))) { Role = TypeRole.Note },
               PanelLayout.Button(Wording.Write(culture, "Files.NextFrame"),
                   files.At(index + 1).Map(file => OutputProof.Select(workspace, plan, file, inspect))),
           ]) { Gap = Gap.Inner };

    private static Item<LayerKey> PlannedSheet(Workspace workspace, PlannedFile.Print print, OutputTarget target, EffectChain stack,
        Option<Seq<RenderChannel>> channels, LayerKey layer, string title, CultureInfo culture) {
        bool omitted = target.SupportsLayers && target.Omissions.Contains(layer);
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
        Option<DifferenceGain> difference = Conversions.Present(layer is LayerKey.Effect, Wording.FilmGain(hovered: false));
        return new Item<LayerKey>(title) {
            Omitted = omitted,
            Note = note.Map(key => Wording.Write(culture, key)),
            Actions = Conversions.Present<Command<LayerKey>>(target.SupportsLayers && workspace.Delivery.Active.IsNone && workspace.View.OutputProof.IsSome,
                Row.Run<LayerKey>(Wording.Write(culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", title)),
                    next => FileRows.UpdateTarget(workspace, "Files.Layers", target, live => {
                        OutputTarget changed = live.ToggledLayer(next);
                        return Fault.Unless(live.Layers(stack, channels).Exists(key => !changed.Omissions.Contains(key)), FinishingReason.Missing, nameof(OutputTarget.Layers))
                            .Map(_ => Some(changed));
                    }))).ToSeq(),
        }.Styled(picture: Some<ItemPicture>(new ItemPicture.Drawn(ProofImages.Displayed(
            ProofImages.Print(workspace.Document, print, stack, layer, difference), title, difference.IsSome ? None : ProofImages.Mapping(target, layer)))));
    }

    private static Row<Workspace> Focused(Workspace workspace, PlannedFile.Print print, OutputTarget target, EffectChain stack,
        Seq<LayerKey> layers, Func<Option<LayerKey>, IO<Unit>> choose, string name, (LayerKey Layer, float Exposure) focus, CultureInfo culture) {
        Option<DisplayMapping> mapping = ProofImages.Mapping(target, focus.Layer);
        return Detail(culture, layers, focus.Layer, choose, name,
            string.Join(" · ", Wording.Write(culture, "Files.Proof.Proxy"), ProofImages.MappingNote(mapping, culture)),
            ProofImages.Print(workspace.Document, print, stack, focus.Layer, exposure: focus.Exposure), mapping,
            Exposure(culture, mapping, focus.Exposure, stops => OutputProof.Plan(workspace, print, Some((focus.Layer, stops)))));
    }

    private static Seq<Row<Workspace>> Opened(Workspace workspace, OutputProof.Read proof, CultureInfo culture)
        => proof.Result.Match(
            Succ: file => Header(workspace, proof.Path, Located(workspace, proof), culture, string.Join(" · ", [
                Wording.Write(culture, "Files.FromFolder", ("folder", proof.Path.Folder.To())),
                .. OpenedExtent(workspace, proof, file).Map(size => Wording.PrintSize(new(size.Width, size.Height), file.Resolution, culture)).ToSeq(),
            ]), file.Camera.Map<View>(camera => PanelLayout.Button(Wording.Write(culture, "Files.RestoreCamera"),
                CameraNavigation.Start(workspace.Document, "Files.RestoreCamera", ViewRows.Stand(workspace.Document, camera)))), opened: true)
                .Cons(OpenedLayers(workspace, proof, file, culture)),
            Fail: error => Seq(Header(workspace, proof.Path, Located(workspace, proof), culture, error.Message, Some<View>(
                PanelLayout.Button(Wording.Write(culture, "Files.Retry"), OutputProof.Retry(workspace, proof))))));

    private static Option<PixelExtent> OpenedExtent(Workspace workspace, OutputProof.Read proof, OutputProof.Inspection file)
        => proof.Focus.Bind(focus => file.Sheets.Find(sheet => sheet.Source == focus.Sheet).Bind(static sheet => sheet.Extent))
            || file.Extent
            || Located(workspace, proof).Bind(static held => held.File is PlannedFile.Print print ? print.Extent : None);

    private static Seq<Row<Workspace>> OpenedLayers(Workspace workspace, OutputProof.Read proof, OutputProof.Inspection file, CultureInfo culture) {
        Seq<OutputProof.Sheet> readable = file.Sheets.Filter(static sheet => !sheet.Deep).Strict();
        IO<Unit> Choose(Option<OutputProof.Sheet> sheet) => OutputProof.SetFocus(workspace.Document, proof,
            _ => sheet.Map(static held => new OutputProof.Detail(held.Source)));

        return (from focus in proof.Focus
                from sheet in readable.Find(held => focus.Sheet == held.Source)
                select (focus, sheet)).Map(selected => {
                    (OutputProof.Detail focus, OutputProof.Sheet sheet) = selected;
                    IO<Unit> Change(Func<OutputProof.Detail, OutputProof.Detail> next) => OutputProof.SetFocus(workspace.Document, proof,
                        held => held.Filter(detail => detail.Sheet == focus.Sheet).Map(next) || held);
                    Option<IO<PixelFrame>> isolated = focus.Channel.Bind(channel => sheet.Components.Find(component => string.Equals(component.Name, channel, StringComparison.Ordinal)).Map(static component => component.Image));
                    Option<DisplayMapping> mapping = isolated.IsSome ? focus.Channel.Map<DisplayMapping>(channel => DisplayMapping.ForChannel(channel, sheet.Mapping)) : sheet.Mapping;
                    return Seq(Detail(culture, readable, sheet, Choose, sheet.Label, ProofImages.SheetNote(sheet, culture, mapping),
                        new ItemPicture.Live((proof.Request, focus), size => ProofImages.Mapped(isolated.IfNone(sheet.Image), size, mapping, focus.Exposure)), mapping,
                        (sheet.Components.IsEmpty ? Seq<View>() : Seq(PanelLayout.Setting(Wording.Write(culture, "Files.Proof.Channel"), focus.Channel,
                            Seq(Option<string>.None) + sheet.Components.Map(static component => Some(component.Name)),
                            channel => channel.IfNone(() => Wording.Write(culture, "Files.Proof.Grouped")),
                            channel => Change(detail => detail with { Channel = channel }))))
                        + Exposure(culture, mapping, focus.Exposure, stops => Change(detail => detail with { Exposure = stops }))));
                }).IfNone(() => Slides(culture, file.Sheets, file.Extent, static sheet => SheetKey(sheet.Source),
                    static sheet => sheet.Label, sheet => new Item<OutputProof.Sheet>(sheet.Label) {
                        Note = Some(ProofImages.SheetNote(sheet, culture)),
                    }.Styled(picture: Conversions.Present<ItemPicture>(!sheet.Deep, new ItemPicture.Drawn(ProofImages.Displayed(
                        new ItemPicture.Live((proof.Request, sheet.Source), size => ProofImages.Mapped(sheet.Image, size, sheet.Mapping)), sheet.Label, sheet.Mapping)))), static sheet => !sheet.Deep, Choose));
    }

    private static Key SheetKey(OutputProof.SheetSource source) => source switch {
        OutputProof.SheetSource.Picture => new Key.Named(nameof(OutputProof.SheetSource.Picture)),
        OutputProof.SheetSource.Document layer => new Key.Path([new Key.Ordinal((uint)layer.Layer),
            .. layer.Mask ? Seq<Key>(new Key.Named(nameof(layer.Mask))) : []]),
        OutputProof.SheetSource.Exr layer => new Key.Path([new Key.Ordinal((uint)layer.Part), .. layer.Layer.Map<Key>(static name => new Key.Named(name)).ToSeq(),
            .. layer.Channels.Map<Key>(static channel => new Key.Named(channel))]),
    };

    private static Seq<Row<Workspace>> Slides<T>(CultureInfo culture, Seq<T> layers, Option<PixelExtent> extent, Func<T, Key> identity,
        Func<T, string> name, Func<T, Item<T>> face, Func<T, bool> readable, Func<Option<T>, IO<Unit>> choose) where T : notnull {
        string label = Wording.Write(culture, "Files.Proof.Layer");
        string action = Wording.Write(culture, "Files.Proof.Inspect");
        Arrangement.Sheets sheets = PanelInterface.Sheets with {
            Aspect = extent.Map(static size => Factor.Clamped((float)size.Width / size.Height)).IfNone(Factor.Unit),
            Width = new StyleLength { Controls = 30f },
            WidthShare = Fraction.Create(0.64f),
            Rise = Some<StyleLength>(Gap.Row),
        };
        Seq<Option<T>> choices = layers.Filter(readable).Map(Some).Strict();
        return [
            Row.Show<Workspace>(nameof(OutputProof.Detail), _ => PanelLayout.Setting(label, Option<T>.None, choices,
                layer => layer.Map(name).IfNone(() => Wording.Write(culture, "Files.Proof.AllLayers")), choose)),
            new Items<Workspace, T>(new Property<Workspace, Seq<T>>(new Key.Named(nameof(OutputProof.Inspection.Sheets)), label, _ => Some(layers))) {
                Identity = Some(identity),
                Face = (_, layer) => {
                    Item<T> item = face(layer);
                    return readable(layer) ? item with { Actions = Row.Run<T>(action, next => choose(Some(next))).Cons(item.Actions) } : item;
                },
                Activated = Some<Func<Workspace, T, IO<Unit>>>((_, layer) => readable(layer) ? choose(Some(layer)) : unitIO),
                Removable = false, Ordered = false,
            }.Styled(arrangement: layers.Count switch {
                1 => sheets with { Tilt = SKMatrix.Identity, WidthShare = Fraction.Create(0.78f), Pitch = Limits.Open, Rise = None },
                > 8 => PanelLayout.Thumbnails(124f, 82f) with { Height = Sizing.Fill },
                _ => sheets,
            }),
        ];
    }

    private static Row<Workspace> Detail<T>(CultureInfo culture, Seq<T> layers, T layer, Func<Option<T>, IO<Unit>> choose, string title,
        string summary, ItemPicture.Live picture, Option<DisplayMapping> mapping, Seq<View> controls) where T : notnull {
        int index = layers.TakeWhile(held => !System.Collections.Generic.EqualityComparer<T>.Default.Equals(held, layer)).Count();
        return Row.Show<Workspace>(nameof(OutputProof.Detail), _ => new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                PanelLayout.Button(Wording.Write(culture, "Files.Proof.AllLayers"), choose(None)),
                PanelLayout.Button(Wording.Write(culture, "Files.Proof.PreviousLayer"), layers.Take(index).Last.Map(next => choose(Some(next)))),
                PanelLayout.Button(Wording.Write(culture, "Files.Proof.NextLayer"), layers.At(index + 1).Map(next => choose(Some(next)))),
            ]) { Gap = Gap.Inner },
            new View.Text(title) { Role = TypeRole.Heading, MaxLines = 2 },
            new View.Text(summary) { Role = TypeRole.Note, MaxLines = 2 },
            .. controls, ProofImages.Displayed(picture, title, mapping).Grown(),
        ]) { Gap = Gap.Inner }.Grown());
    }

    private static Seq<View> Exposure(CultureInfo culture, Option<DisplayMapping> mapping, float current, Func<float, IO<Unit>> apply)
        => mapping.ForAll(static mode => mode is DisplayMapping.Color)
            ? [PanelLayout.Setting(Wording.Write(culture, "Files.Proof.Exposure"), current, toSeq(Enumerable.Range(-6, 13)).Map(static stops => (float)stops),
                stops => Wording.Write(culture, "Files.Proof.Stops", ("stops", stops.ToString("+0;-0;0", culture))), apply)] : [];

    internal static Option<string> PrintDescription(PlannedFile.Print print, CultureInfo culture)
        => print.Extent.Map(size => Wording.PrintSize(new(size.Width, size.Height), Some(print.Resolution), culture));
}
