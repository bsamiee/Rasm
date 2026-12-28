using System.Globalization;
using Darkroom.Cameras;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Storage.Files;
using Rhino.UI;
using Rhino;
using SkiaSharp;

namespace Darkroom.Output.Proofs;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProofRows {
    internal static bool HasProof(DarkroomState room, SessionView session)
        => room.View.OutputProof.IsSome || Preview(room, session.Hover.Map(static held => held.Key)).IsSome;

    private static Option<(DeliveryPlan Plan, PlannedFile File, Option<OutputProof.Planned> Pin)> Preview(DarkroomState room, Option<Key> hovered)
        => from plan in room.Delivery.Plan
           let pin = room.View.OutputProof.Bind(static proof => proof is OutputProof.Planned planned ? Some(planned) : None)
           from file in pin.Match(
               Some: pinned => pinned.Locate(plan),
               None: () => {
                   Seq<Seq<PlannedFile.Print>> groups = PrintRows.Groups(toSeq(plan.Files.OfType<PlannedFile.Print>()));
                   return (hovered.Bind(key => groups.Find(series => key.Within(PrintRows.Identity(series)))) || groups.Head)
                       .Map<PlannedFile>(series => PrintRows.Representative(series, None));
               })
           select (plan, file, pin);

    internal static Group<DarkroomState> Exploded { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.Map(room => {
            CultureInfo culture = snapshot.Format.Culture;
            Seq<Row<DarkroomState>> Planned() => Preview(room, snapshot.Hovered).Map(selected => selected.File switch {
                PlannedFile.Print print => PlannedPrint(room, selected.Plan, print, selected.Pin, culture),
                PlannedFile.Auxiliary { Export: OutputExport.StMap } map => PlannedMap(room, selected.Plan, map, culture),
                PlannedFile.Auxiliary => [],
            }).IfNone(() => room.View.OutputProof.Map(
                proof => Header(room, proof.Path, None, culture, DarkroomWords.Write(culture, "Files.Unavailable"))).ToSeq());
            return room.View.OutputProof.Match(
                Some: proof => proof switch {
                    OutputProof.Reading reading => Seq(Header(room, reading.Path, Located(room, reading), culture, DarkroomWords.Write(culture, "Files.Reading"))),
                    OutputProof.Read actual => Opened(room, actual, culture),
                    OutputProof.Planned => Planned(),
                },
                None: Planned);
        }).IfNone([]),
    };

    private static Seq<Row<DarkroomState>> PlannedPrint(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print,
        Option<OutputProof.Planned> selected, CultureInfo culture) {
        OutputTarget target = print.Output;
        return plan.Grade(print).Match(
            Succ: stack => {
                Option<Seq<RenderChannel>> channels = Some(print.Channels.IfNone([]));
                Seq<LayerKey> layers = target.Layers(stack, channels).Strict();
                Seq<string> absent = target.UnavailableGuides(stack, channels.IfNone([])).Map(key => key.Title(stack, culture)).Strict();
                string Name(LayerKey layer) => target.SupportsLayers ? layer.Title(stack, culture) : DarkroomWords.Write(culture, "Files.Layer.Picture");
                IO<Unit> Choose(Option<LayerKey> layer) => OutputProof.Plan(room, print, layer.Map(key => (key, 0f)));
                Option<(LayerKey Layer, float Exposure)> focused = selected.Bind(static proof => proof.Focus).Filter(focus => layers.Exists(layer => layer == focus.Layer));
                string summary = string.Join(" · ", [
                    DarkroomWords.Write(culture, target.SupportsLayers ? "Files.WhatOneFileHolds" : "Files.OnePictureAlone"),
                    .. PrintDescription(print, culture).ToSeq(),
                    .. Conversions.Present(!absent.IsEmpty,
                        DarkroomWords.Write(culture, "Files.GuidesUnavailable", ("layers", DarkroomWords.FormatList(absent, culture)))).ToSeq(),
                ]);
                return Header(room, print.Destination, Some<(DeliveryPlan, PlannedFile)>((plan, print)), culture, summary, CanOpen(room, plan, print, culture))
                    .Cons(focused.Map(focus => Seq(Focused(room, print, target, stack, layers, Choose, Name(focus.Layer), focus, culture)))
                        .IfNone(() => Slides(culture, layers, print.Extent, static key => new Key.Named(key.ToString()), Name,
                            layer => PlannedSheet(room, print, target, stack, channels, layer, Name(layer), culture), static _ => true, Choose)));
            },
            Fail: error => Seq(Header(room, print.Destination, Some<(DeliveryPlan, PlannedFile)>((plan, print)), culture, error.Message)));
    }

    private static Seq<Row<DarkroomState>> PlannedMap(DarkroomState room, DeliveryPlan plan, PlannedFile.Auxiliary file, CultureInfo culture)
        => [
            Header(room, file.Destination, Some<(DeliveryPlan, PlannedFile)>((plan, file)), culture, DarkroomWords.Write(culture, "Files.Coordinates"),
                CanOpen(room, plan, file, culture)),
            Row.Show<DarkroomState>(nameof(OutputProof.Sheet), _ => ProofImages.CoordinatePreview(plan, file).Grown()),
        ];

    private static Option<View> CanOpen(DarkroomState room, DeliveryPlan plan, PlannedFile file, CultureInfo culture)
        => Conversions.Present<View>(room.View.OutputProof.IsSome && file.Receipt.IsSome,
            PanelLayout.Button(DarkroomWords.Write(culture, "Files.Open"), OutputProof.Open(room, plan, file)));

    private static Option<(DeliveryPlan Plan, PlannedFile File)> Located(DarkroomState room, OutputProof proof)
        => from plan in room.Delivery.Plan
           from file in proof.Locate(plan)
           select (plan, file);

    private static Row<DarkroomState> Header(DarkroomState room, FilePath path, Option<(DeliveryPlan Plan, PlannedFile File)> selected, CultureInfo culture,
        string detail, Option<View> action = default, bool opened = false)
        => Row.Show<DarkroomState>(nameof(OutputProof), _ => {
            FileProgress<PlannedFile> status = new(room.Delivery, selected.Map(static held => held.File).ToSeq());
            Option<string> reading = status.Failure.Map(static failure => failure.Error.Message)
                || (status.Finished ? status.Reading.Map(text => string.Join(" · ", text, FileRows.Bytes(status.Size.WrittenBytes))) : status.Reading);
            return new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Path.GetFileName(path.To())) { Role = TypeRole.Title, MaxLines = 2, Spoken = Accessible.Derived with { Role = AccessRole.Heading } },
                new View.Text(string.Join(" · ", reading.ToSeq().Add(detail))) {
                    Role = TypeRole.Note, MaxLines = 3, Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
                },
                .. selected.Bind(held => Series(room, held.Plan, held.File, culture)).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    .. action.ToSeq(),
                    .. Conversions.Present(status.Finished || opened, PanelLayout.Button(DarkroomWords.Write(culture, "Files.ShowInFinder"),
                        FileViewer.Reveal([path]))).ToSeq(),
                    .. Conversions.Present(room.View.OutputProof.IsSome, PanelLayout.Button(DarkroomWords.Write(culture, "Pill.Done"),
                        OutputProof.Close(room.Document))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ]) { Gap = Gap.Inner };
        });

    private static Option<View> Series(DarkroomState room, DeliveryPlan plan, PlannedFile picked, CultureInfo culture)
        => from frame in picked.Frame
           let files = plan.Files.Filter(file => file.Target == picked.Target
               && file.Frame.Exists(source => source.Entry == frame.Entry)).Strict()
           where files.Count > 1 && room.View.OutputProof.Exists(proof => proof.Locate(plan) == Some(picked))
           let index = files.TakeWhile(file => file.Identity != picked.Identity).Count()
           let inspect = room.View.OutputProof.Exists(static proof => proof is OutputProof.Reading or OutputProof.Read)
           select (View)new View.Flex(PhysicalAxis.Horizontal, [
               PanelLayout.Button(DarkroomWords.Write(culture, "Files.PreviousFrame"),
                   files.Take(index).Last.Map(file => OutputProof.Select(room, plan, file, inspect))),
               new View.Text(DarkroomWords.Write(culture, "Files.FrameOf", ("frame", index + 1), ("total", files.Count))) { Role = TypeRole.Note },
               PanelLayout.Button(DarkroomWords.Write(culture, "Files.NextFrame"),
                   files.At(index + 1).Map(file => OutputProof.Select(room, plan, file, inspect))),
           ]) { Gap = Gap.Inner };

    private static Item<LayerKey> PlannedSheet(DarkroomState room, PlannedFile.Print print, OutputTarget target, EffectChain stack,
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
        Option<DifferenceGain> difference = Conversions.Present(layer is LayerKey.Effect, DarkroomWords.FilmGain(hovered: false));
        return new Item<LayerKey>(title) {
            Omitted = omitted,
            Note = note.Map(key => DarkroomWords.Write(culture, key)),
            Picture = Some<ItemPicture>(new ItemPicture.Drawn(ProofImages.Displayed(
                ProofImages.Print(room.Document, print, stack, layer, difference), title, difference.IsSome ? None : ProofImages.Mapping(target, layer)))),
            Actions = Conversions.Present<Command<LayerKey>>(target.SupportsLayers && room.Delivery.Active.IsNone && room.View.OutputProof.IsSome,
                Row.Run<LayerKey>(DarkroomWords.Write(culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", title)),
                    next => FileRows.UpdateTarget(room, "Files.Layers", target, live => {
                        OutputTarget changed = live.ToggledLayer(next);
                        return Fault.Unless(live.Layers(stack, channels).Exists(key => !changed.Omissions.Contains(key)), DarkroomReason.Missing, nameof(OutputTarget.Layers))
                            .Map(_ => Some(changed));
                    }))).ToSeq(),
        };
    }

    private static Row<DarkroomState> Focused(DarkroomState room, PlannedFile.Print print, OutputTarget target, EffectChain stack,
        Seq<LayerKey> layers, Func<Option<LayerKey>, IO<Unit>> choose, string name, (LayerKey Layer, float Exposure) focus, CultureInfo culture) {
        Option<DisplayMapping> mapping = ProofImages.Mapping(target, focus.Layer);
        return Detail(culture, layers, focus.Layer, choose, name,
            string.Join(" · ", DarkroomWords.Write(culture, "Files.Proof.Proxy"), ProofImages.MappingNote(mapping, culture)),
            ProofImages.Print(room.Document, print, stack, focus.Layer, exposure: focus.Exposure), mapping,
            Exposure(culture, mapping, focus.Exposure, stops => OutputProof.Plan(room, print, Some((focus.Layer, stops)))));
    }

    private static Seq<Row<DarkroomState>> Opened(DarkroomState room, OutputProof.Read proof, CultureInfo culture)
        => proof.Result.Match(
            Succ: file => Header(room, proof.Path, Located(room, proof), culture, string.Join(" · ", [
                DarkroomWords.Write(culture, "Files.FromFolder", ("folder", proof.Path.Folder.To())),
                .. OpenedExtent(room, proof, file).Map(size => PrintDescription(size.Width, size.Height, file.Density, file.PrintUnit, culture)).ToSeq(),
            ]), file.Camera.Map<View>(camera => PanelLayout.Button(DarkroomWords.Write(culture, "Files.RestoreCamera"),
                CameraNavigation.Start(room.Document, "Files.RestoreCamera", ViewRows.Stand(room.Document, camera)))), opened: true)
                .Cons(OpenedLayers(room, proof, file, culture)),
            Fail: error => Seq(Header(room, proof.Path, Located(room, proof), culture, error.Message, Some<View>(
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Retry"), OutputProof.Retry(room, proof))))));

    private static Option<PixelExtent> OpenedExtent(DarkroomState room, OutputProof.Read proof, OutputProof.Inspection file)
        => proof.Focus.Bind(focus => file.Sheets.Find(sheet => sheet.Source == focus.Sheet).Bind(static sheet => sheet.Extent))
            || file.Extent
            || Located(room, proof).Bind(static held => held.File is PlannedFile.Print print ? print.Extent : None);

    private static Seq<Row<DarkroomState>> OpenedLayers(DarkroomState room, OutputProof.Read proof, OutputProof.Inspection file, CultureInfo culture) {
        Seq<OutputProof.Sheet> readable = file.Sheets.Filter(static sheet => !sheet.Deep).Strict();
        IO<Unit> Choose(Option<OutputProof.Sheet> sheet) => OutputProof.SetFocus(room.Document, proof,
            _ => sheet.Map(static held => new OutputProof.Detail(held.Source)));

        return (from focus in proof.Focus
                from sheet in readable.Find(held => focus.Sheet == held.Source)
                select (focus, sheet)).Map(selected => {
                    (OutputProof.Detail focus, OutputProof.Sheet sheet) = selected;
                    IO<Unit> Change(Func<OutputProof.Detail, OutputProof.Detail> next) => OutputProof.SetFocus(room.Document, proof,
                        held => held.Filter(detail => detail.Sheet == focus.Sheet).Map(next) || held);
                    Option<IO<PixelFrame>> isolated = focus.Channel.Bind(channel => sheet.Components.Find(component => string.Equals(component.Name, channel, StringComparison.Ordinal)).Map(static component => component.Image));
                    Option<DisplayMapping> mapping = isolated.IsSome ? focus.Channel.Map<DisplayMapping>(channel => DisplayMapping.ForChannel(channel, sheet.Mapping)) : sheet.Mapping;
                    return Seq(Detail(culture, readable, sheet, Choose, sheet.Label, ProofImages.SheetNote(sheet, culture, mapping),
                        new ItemPicture.Live((proof.Request, focus), size => ProofImages.Mapped(isolated.IfNone(sheet.Image), size, mapping, focus.Exposure)), mapping,
                        (sheet.Components.IsEmpty ? Seq<View>() : Seq(PanelLayout.Setting(DarkroomWords.Write(culture, "Files.Proof.Channel"), focus.Channel,
                            Seq(Option<string>.None) + sheet.Components.Map(static component => Some(component.Name)),
                            channel => channel.IfNone(() => DarkroomWords.Write(culture, "Files.Proof.Grouped")),
                            channel => Change(detail => detail with { Channel = channel }))))
                        + Exposure(culture, mapping, focus.Exposure, stops => Change(detail => detail with { Exposure = stops }))));
                }).IfNone(() => Slides(culture, file.Sheets, file.Extent, static sheet => SheetKey(sheet.Source),
                    static sheet => sheet.Label, sheet => new Item<OutputProof.Sheet>(sheet.Label) {
                        Note = Some(ProofImages.SheetNote(sheet, culture)),
                        Picture = Conversions.Present<ItemPicture>(!sheet.Deep, new ItemPicture.Drawn(ProofImages.Displayed(
                            new ItemPicture.Live((proof.Request, sheet.Source), size => ProofImages.Mapped(sheet.Image, size, sheet.Mapping)), sheet.Label, sheet.Mapping))),
                    }, static sheet => !sheet.Deep, Choose));
    }

    private static Key SheetKey(OutputProof.SheetSource source) => source switch {
        OutputProof.SheetSource.Picture => new Key.Named(nameof(OutputProof.SheetSource.Picture)),
        OutputProof.SheetSource.Document layer => new Key.Path([new Key.Ordinal((uint)layer.Layer),
            .. layer.Mask ? Seq<Key>(new Key.Named(nameof(layer.Mask))) : []]),
        OutputProof.SheetSource.Exr layer => new Key.Path([new Key.Ordinal((uint)layer.Part), .. layer.Layer.Map<Key>(static name => new Key.Named(name)).ToSeq(),
            .. layer.Channels.Map<Key>(static channel => new Key.Named(channel))]),
    };

    private static Seq<Row<DarkroomState>> Slides<T>(CultureInfo culture, Seq<T> layers, Option<PixelExtent> extent, Func<T, Key> identity,
        Func<T, string> name, Func<T, Item<T>> face, Func<T, bool> readable, Func<Option<T>, IO<Unit>> choose) where T : notnull {
        string label = DarkroomWords.Write(culture, "Files.Proof.Layer");
        string action = DarkroomWords.Write(culture, "Files.Proof.Inspect");
        Arrangement.Sheets sheets = DarkroomInterface.Sheets with {
            Aspect = extent.Map(static size => Factor.Clamped((float)size.Width / size.Height)).IfNone(Factor.Unit),
            Width = new Metric.Controls(30f),
            WidthShare = Fraction.Create(0.64f),
            Rise = Some<Metric>(Gap.Row),
        };
        Seq<Option<T>> choices = layers.Filter(readable).Map(Some).Strict();
        return [
            Row.Show<DarkroomState>(nameof(OutputProof.Detail), _ => PanelLayout.Setting(label, Option<T>.None, choices,
                layer => layer.Map(name).IfNone(() => DarkroomWords.Write(culture, "Files.Proof.AllLayers")), choose)),
            new Items<DarkroomState, T>(new Property<DarkroomState, Seq<T>>(new Key.Named(nameof(OutputProof.Inspection.Sheets)), label, _ => Some(layers))) {
                Arrangement = layers.Count switch {
                    1 => sheets with { Tilt = SKMatrix.Identity, WidthShare = Fraction.Create(0.78f), Pitch = Limits.Open, Rise = None },
                    > 8 => PanelLayout.Thumbnails(124f, 82f) with { Height = Sizing.Fill },
                    _ => sheets,
                },
                Identity = Some(identity),
                Face = (_, layer) => {
                    Item<T> item = face(layer);
                    return readable(layer) ? item with { Actions = Row.Run<T>(action, next => choose(Some(next))).Cons(item.Actions) } : item;
                },
                Activated = Some<Func<DarkroomState, T, IO<Unit>>>((_, layer) => readable(layer) ? choose(Some(layer)) : unitIO),
                Removable = false, Ordered = false,
            },
        ];
    }

    private static Row<DarkroomState> Detail<T>(CultureInfo culture, Seq<T> layers, T layer, Func<Option<T>, IO<Unit>> choose, string title,
        string summary, ItemPicture.Live picture, Option<DisplayMapping> mapping, Seq<View> controls) where T : notnull {
        int index = layers.TakeWhile(held => !System.Collections.Generic.EqualityComparer<T>.Default.Equals(held, layer)).Count();
        return Row.Show<DarkroomState>(nameof(OutputProof.Detail), _ => new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Proof.AllLayers"), choose(None)),
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Proof.PreviousLayer"), layers.Take(index).Last.Map(next => choose(Some(next)))),
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Proof.NextLayer"), layers.At(index + 1).Map(next => choose(Some(next)))),
            ]) { Gap = Gap.Inner },
            new View.Text(title) { Role = TypeRole.Heading, MaxLines = 2 },
            new View.Text(summary) { Role = TypeRole.Note, MaxLines = 2 },
            .. controls, ProofImages.Displayed(picture, title, mapping).Grown(),
        ]) { Gap = Gap.Inner }.Grown());
    }

    private static Seq<View> Exposure(CultureInfo culture, Option<DisplayMapping> mapping, float current, Func<float, IO<Unit>> apply)
        => mapping.ForAll(static mode => mode is DisplayMapping.Color)
            ? [PanelLayout.Setting(DarkroomWords.Write(culture, "Files.Proof.Exposure"), current, toSeq(Enumerable.Range(-6, 13)).Map(static stops => (float)stops),
                stops => DarkroomWords.Write(culture, "Files.Proof.Stops", ("stops", stops.ToString("+0;-0;0", culture))), apply)] : [];

    internal static Option<string> PrintDescription(PlannedFile.Print print, CultureInfo culture)
        => print.Extent.Map(size => PrintDescription(size.Width, size.Height, print.PrintDensity, print.PrintUnit, culture));

    private static string PrintDescription(int width, int height, Option<double> density, UnitSystem unit, CultureInfo culture) {
        double scale = unit is UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits ? 0d : RhinoMath.UnitScale(UnitSystem.Inches, unit);
        return density.Filter(static dpi => dpi is > 0d and < double.PositiveInfinity).Filter(_ => scale is > 0d and < double.PositiveInfinity)
            .Map(dpi => DarkroomWords.Write(culture, "Frame.PrintTag", ("w", width), ("h", height),
                ("printW", (width * scale / dpi).ToString("0.0##", culture)), ("printH", (height * scale / dpi).ToString("0.0##", culture)),
                ("unit", Localization.UnitSystemName(unit, capitalize: false, singular: true, abbreviate: true)), ("dpi", dpi)))
            .IfNone(() => DarkroomWords.Write(culture, "Frame.Pixels", ("w", width), ("h", height)));
    }
}
