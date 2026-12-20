using Darkroom.Interface.Views;
using Darkroom.Interface.Cameras;
using System.Globalization;
using Darkroom.Output;
using Darkroom.Queue.Planning;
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

namespace Darkroom.Interface.Files;

internal static class ProofRows {
    internal static bool HasProof(DarkroomState room, SessionView session)
        => room.View.OutputProof.Exists(static proof => proof is OutputProof.Reading or OutputProof.Read)
            || Preview(room, session.Hover.Map(static held => held.Key)).IsSome;

    private static Option<(DeliveryPlan Plan, PlannedFile File, Option<OutputProof.Planned> Pin)> Preview(DarkroomState room, Option<Key> hovered)
        => from plan in room.Delivery.Plan
           let pin = room.View.OutputProof.Bind(static proof => proof is OutputProof.Planned planned ? Some(planned) : None)
           let pinned = pin.Bind(proof => proof.Locate(plan))
           let prints = plan.Files.Filter(file => file is PlannedFile.Print print && plan.Capture.Targets.At(print.Index).IsSome)
           from file in pinned || hovered.Bind(key => prints.Find(print => key.Within(PrintRows.KeyOf(print.Destination)))) || prints.Head
           select (plan, file, pin.Filter(_ => pinned == Some(file)));

    internal static Group<DarkroomState> Exploded { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.Map(room => {
            CultureInfo culture = snapshot.Format.Culture;
            Seq<Row<DarkroomState>> Planned() => Preview(room, snapshot.Hovered).Map(selected => selected.File switch {
                PlannedFile.Print print => PlannedPrint(room, selected.Plan, print, selected.Pin, culture),
                PlannedFile.Auxiliary { Export: OutputExport.StMap } map => PlannedMap(room, selected.Plan, map, culture),
                PlannedFile.Auxiliary => [],
            }).IfNone([]);
            return room.View.OutputProof.Match(
                Some: proof => proof switch {
                    OutputProof.Reading reading => Seq(Header(room, reading.Path, reading.Delivery, culture, DarkroomWords.Write(culture, "Files.Reading"))),
                    OutputProof.Read actual => Opened(room, actual, culture),
                    OutputProof.Planned => Planned(),
                },
                None: Planned);
        }).IfNone([]),
    };

    private static Seq<Row<DarkroomState>> PlannedPrint(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print,
        Option<OutputProof.Planned> selected, CultureInfo culture)
        => plan.Capture.Targets.At(print.Index).Map(target =>
            PrintRows.Grade(plan, target, print).Match(
                Succ: stack => {
                    Option<Seq<RenderChannel>> channels = Some(print.Channels.IfNone([]));
                    Seq<LayerKey> layers = target.Layers(stack, channels).Strict();
                    Seq<string> absent = target.UnavailableGuides(stack, channels.IfNone([])).Map(key => key.Title(stack, culture)).Strict();
                    string Name(LayerKey layer) => target.SupportsLayers ? layer.Title(stack, culture) : DarkroomWords.Write(culture, "Files.Layer.Picture");
                    IO<Unit> Choose(Option<LayerKey> layer) => OutputProof.Plan(room, plan.Key, print, layer.Map(key => (key, 0f)));
                    Option<(LayerKey Layer, float Exposure)> focused = selected.Bind(static proof => proof.Focus).Filter(focus => layers.Exists(layer => layer == focus.Layer));
                    string summary = string.Join(" · ", [
                        DarkroomWords.Write(culture, target.SupportsLayers ? "Files.WhatOneFileHolds" : "Files.OnePictureAlone"),
                        .. PrintDescription(print, culture).ToSeq(),
                        .. Conversions.Present(!absent.IsEmpty,
                            DarkroomWords.Write(culture, "Files.GuidesUnavailable", ("layers", DarkroomWords.FormatList(absent, culture)))).ToSeq(),
                    ]);
                    return Header(room, print.Destination, Some(plan.Key), culture, summary, CanOpen(room, plan, print.Destination, culture))
                        .Cons(focused.Map(focus => Seq(Focused(room, plan, print, target, stack, layers, Choose, Name(focus.Layer), focus, culture)))
                            .IfNone(() => Slides(culture, layers, print.Extent, static key => new Key.Named(key.ToString()), Name,
                                layer => PlannedSheet(room, print, target, stack, channels, layer, Name(layer), culture), static _ => true, Choose)));
                },
                Fail: error => Seq(Header(room, print.Destination, Some(plan.Key), culture, error.Message)))).IfNone([]);

    private static Seq<Row<DarkroomState>> PlannedMap(DarkroomState room, DeliveryPlan plan, PlannedFile.Auxiliary file, CultureInfo culture)
        => [
            Header(room, file.Destination, Some(plan.Key), culture, DarkroomWords.Write(culture, "Files.Coordinates"), CanOpen(room, plan, file.Destination, culture)),
            Row.Show<DarkroomState>(nameof(OutputProof.Sheet), _ => ProofImages.CoordinatePreview(plan, file).Grown()),
        ];

    private static Option<View> CanOpen(DarkroomState room, DeliveryPlan plan, FilePath path, CultureInfo culture)
        => Conversions.Present<View>(room.View.OutputProof.IsSome && room.Delivery.Written.ContainsKey(path),
            PanelLayout.Button(DarkroomWords.Write(culture, "Files.Open"), OutputProof.Open(room, path, Some(plan.Key))));

    private static Row<DarkroomState> Header(DarkroomState room, FilePath path, Option<Guid> delivery, CultureInfo culture, string detail, Option<View> action = default)
        => Row.Show<DarkroomState>(nameof(OutputProof), _ => {
            Option<DeliveryPlan> current = room.Delivery.Plan.Filter(plan => delivery == Some(plan.Key));
            Option<PlannedFile> file = current.Bind(plan => plan.Files.Find(file => file.Destination == path));
            FileProgress<PlannedFile> status = new(room.Delivery, file.ToSeq());
            bool written = status.Finished || room.View.OutputProof.Exists(proof => proof.Path == path && proof is OutputProof.Read { Result.IsSucc: true });
            Option<string> reading = status.Failure.Map(static failure => failure.Error.Message)
                || (status.Finished ? status.Reading.Map(text => string.Join(" · ", text, FileRows.Bytes(status.Bytes))) : status.Reading);
            return new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Path.GetFileName(path.To())) { Role = TypeRole.Title, MaxLines = 2, Spoken = Accessible.Derived with { Role = AccessRole.Heading } },
                new View.Text(string.Join(" · ", reading.ToSeq().Add(detail))) {
                    Role = TypeRole.Note, MaxLines = 3, Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
                },
                .. current.Bind(plan => file.Bind(picked => Series(room, plan, picked, culture))).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    .. action.ToSeq(),
                    .. Conversions.Present(written, PanelLayout.Button(DarkroomWords.Write(culture, "Files.ShowInFinder"), FileViewer.Reveal([path]))).ToSeq(),
                    .. Conversions.Present(room.View.OutputProof.IsSome, PanelLayout.Button(DarkroomWords.Write(culture, "Pill.Done"),
                        OutputProof.Close(room.Document))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ]) { Gap = Gap.Inner };
        });

    private static Option<View> Series(DarkroomState room, DeliveryPlan plan, PlannedFile picked, CultureInfo culture)
        => from frame in picked.Frame
           let files = plan.Files.Filter(file => file.Target == picked.Target && file.Frame.Exists(source => source.Entry == frame.Entry)).Strict()
           where files.Count > 1 && room.View.OutputProof.Exists(proof => proof is OutputProof.Planned selected
               ? selected.Locate(plan) == Some(picked) : proof.Path == picked.Destination)
           let index = files.FindIndex(file => file.Destination == picked.Destination)
           let inspect = room.View.OutputProof.Exists(static proof => proof is OutputProof.Reading or OutputProof.Read)
           select (View)new View.Flex(PhysicalAxis.Horizontal, [
               PanelLayout.Button(DarkroomWords.Write(culture, "Files.PreviousFrame"),
                   files.At(index - 1).Map(file => OutputProof.Select(room, file.Destination, plan.Key, inspect))),
               new View.Text(DarkroomWords.Write(culture, "Files.FrameOf", ("frame", index + 1), ("total", files.Count))) { Role = TypeRole.Note },
               PanelLayout.Button(DarkroomWords.Write(culture, "Files.NextFrame"),
                   files.At(index + 1).Map(file => OutputProof.Select(room, file.Destination, plan.Key, inspect))),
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
                ProofImages.Print(room.Document, print, target, stack, layer, difference), title, difference.IsSome ? None : ProofImages.Mapping(target, layer)))),
            Actions = Conversions.Present<Command<LayerKey>>(target.SupportsLayers && room.Delivery.Active.IsNone && room.View.OutputProof.IsSome,
                Row.Run<LayerKey>(DarkroomWords.Write(culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", title)),
                    next => FileRows.UpdateTarget(room, "Files.Layers", print.Index, target, live => {
                        OutputTarget changed = live.ToggledLayer(next);
                        return Fault.Unless(live.Layers(stack, channels).Exists(key => !changed.Omissions.Contains(key)), DarkroomReason.Missing, nameof(OutputTarget.Layers))
                            .Map(_ => Some(changed));
                    }))).ToSeq(),
        };
    }

    private static Row<DarkroomState> Focused(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print, OutputTarget target, EffectChain stack,
        Seq<LayerKey> layers, Func<Option<LayerKey>, IO<Unit>> choose, string name, (LayerKey Layer, float Exposure) focus, CultureInfo culture) {
        Option<DisplayMapping> mapping = ProofImages.Mapping(target, focus.Layer);
        return Detail(culture, layers, focus.Layer, choose, name,
            string.Join(" · ", DarkroomWords.Write(culture, "Files.Proof.Proxy"), ProofImages.MappingNote(mapping, culture)),
            ProofImages.Print(room.Document, print, target, stack, focus.Layer, exposure: focus.Exposure), mapping,
            Exposure(culture, mapping, focus.Exposure, stops => OutputProof.Plan(room, plan.Key, print, Some((focus.Layer, stops)))));
    }

    private static Seq<Row<DarkroomState>> Opened(DarkroomState room, OutputProof.Read proof, CultureInfo culture)
        => proof.Result.Match(
            Succ: file => Header(room, proof.Path, proof.Delivery, culture, string.Join(" · ", [
                DarkroomWords.Write(culture, "Files.FromFolder", ("folder", proof.Path.Folder.To())),
                .. file.Camera.Map(camera => PrintDescription(camera.Pixels.Width, camera.Pixels.Height, file.Density, file.PrintUnit, culture)).ToSeq(),
            ]), file.Camera.Map<View>(camera => PanelLayout.Button(DarkroomWords.Write(culture, "Files.RestoreCamera"),
                CameraNavigation.Start(room.Document, "Files.RestoreCamera", ViewRows.Stand(room.Document, camera)))))
                .Cons(OpenedLayers(room, proof, file, culture)),
            Fail: error => Seq(Header(room, proof.Path, proof.Delivery, culture, error.Message, Some<View>(
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Retry"), OutputProof.Open(room, proof.Path, proof.Delivery))))));

    private static Seq<Row<DarkroomState>> OpenedLayers(DarkroomState room, OutputProof.Read proof, OutputProof.Inspection file, CultureInfo culture) {
        Seq<int> indices = toSeq(Enumerable.Range(0, file.Sheets.Count));
        bool CanInspect(int index) => !file.Sheets[index].Deep;
        Seq<int> readable = indices.Filter(CanInspect).Strict();
        IO<Unit> Choose(Option<int> index) => OutputProof.Focus(room.Document, proof, _ => index.Map(static held => new OutputProof.Detail(held)));

        return proof.Focus.Filter(focus => readable.Exists(index => index == focus.Sheet)).Map(focus => {
            OutputProof.Sheet sheet = file.Sheets[focus.Sheet];
            IO<Unit> Change(Func<OutputProof.Detail, OutputProof.Detail> next) => OutputProof.Focus(room.Document, proof,
                held => held.Filter(detail => detail.Sheet == focus.Sheet).Map(next) || held);
            Option<IO<PixelFrame>> isolated = focus.Channel.Bind(channel => sheet.Components.Find(component => component.Name == channel).Map(static component => component.Image));
            Option<DisplayMapping> mapping = isolated.IsSome ? focus.Channel.Map<DisplayMapping>(channel => DisplayMapping.ForChannel(channel, sheet.Mapping)) : sheet.Mapping;
            return Seq(Detail(culture, readable, focus.Sheet, Choose, sheet.Label, ProofImages.SheetNote(sheet, culture, mapping),
                new ItemPicture.Live((proof.Request, focus), size => ProofImages.Mapped(isolated.IfNone(sheet.Image), size, mapping, focus.Exposure)), mapping,
                (sheet.Components.IsEmpty ? Seq<View>() : Seq(PanelLayout.Setting(DarkroomWords.Write(culture, "Files.Proof.Channel"), focus.Channel,
                    Seq(Option<string>.None) + sheet.Components.Map(static component => Some(component.Name)),
                    channel => channel.IfNone(() => DarkroomWords.Write(culture, "Files.Proof.Grouped")),
                    channel => Change(detail => detail with { Channel = channel }))))
                + Exposure(culture, mapping, focus.Exposure, stops => Change(detail => detail with { Exposure = stops }))));
        }).IfNone(() => Slides(culture, indices, file.Sheets.Choose(static sheet => sheet.Extent).Head,
            static index => new Key.Ordinal((uint)index), index => file.Sheets[index].Label, index => {
                OutputProof.Sheet sheet = file.Sheets[index];
                return new Item<int>(sheet.Label) {
                    Note = Some(ProofImages.SheetNote(sheet, culture)),
                    Picture = Conversions.Present<ItemPicture>(!sheet.Deep, new ItemPicture.Drawn(ProofImages.Displayed(
                        new ItemPicture.Live((proof.Request, index), size => ProofImages.Mapped(sheet.Image, size, sheet.Mapping)), sheet.Label, sheet.Mapping))),
                };
            }, CanInspect, Choose));
    }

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
                    return readable(layer) ? item with { Actions = ((Command<T>)Row.Run<T>(action, next => choose(Some(next)))).Cons(item.Actions) } : item;
                },
                Activated = Some<Func<DarkroomState, T, IO<Unit>>>((_, layer) => readable(layer) ? choose(Some(layer)) : unitIO),
                Removable = false, Ordered = false,
            },
        ];
    }

    private static Row<DarkroomState> Detail<T>(CultureInfo culture, Seq<T> layers, T layer, Func<Option<T>, IO<Unit>> choose, string title,
        string summary, ItemPicture.Live picture, Option<DisplayMapping> mapping, Seq<View> controls) where T : notnull {
        int index = layers.FindIndex(held => EqualityComparer<T>.Default.Equals(held, layer));
        return Row.Show<DarkroomState>(nameof(OutputProof.Detail), _ => new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Proof.AllLayers"), choose(None)),
                PanelLayout.Button(DarkroomWords.Write(culture, "Files.Proof.PreviousLayer"), layers.At(index - 1).Map(next => choose(Some(next)))),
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
