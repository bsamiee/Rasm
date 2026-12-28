using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Queue.Planning;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Storage.Files;

namespace Darkroom.Output.Delivery;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FileRows {
    private static readonly Seq<(Seq<NameField> Fields, string Label)> s_naming = [
        ([NameField.View, NameField.Look], "Files.Naming.ViewLook"),
        ([NameField.Project, NameField.View, NameField.Look], "Files.Naming.ProjectViewLook"),
        ([NameField.View, NameField.Date], "Files.Naming.ViewDate"),
        ([NameField.View], "Files.Naming.ViewAlone"),
    ];

    public static Seq<Group<DarkroomState>> Groups => [new(OpenFile, Export, Marked)];

    private static View Heading(DarkroomState room, string waiting)
        => PanelLayout.Heading(DarkroomWords.Write(LocalText.Culture, "Files.Title"),
            room.Delivery.Plan.Filter(static plan => !plan.Files.IsEmpty).Map(plan => DarkroomWords.Write(LocalText.Culture, "Files.Summary",
                ("count", plan.Files.Count), ("size", SizeText(plan.Size)))).IfNone(waiting),
            room.Delivery.Plan.Map<View>(plan => new View.Text(DarkroomWords.Write(LocalText.Culture, "Files.Free", ("size", Bytes(plan.FreeBytes)))) {
                Role = TypeRole.Note,
            }).ToSeq());

    internal static View Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        OutputCapture files = room.Delivery.Active.Bind(_ => room.Delivery.Plan).Map(static plan => plan.Capture).IfNone(room.Queue.Output);
        DeliveryReading delivery = room.Delivery;
        Option<DeliveryPlan> plan = delivery.Plan;
        bool busy = delivery.Active.IsSome;
        int selected = room.Deliverable.Count;
        bool empty = selected is 0 && !files.ExportLut && !files.ExportStMap;
        bool missing = plan.Exists(static current => current.Files.IsEmpty);
        View heading = Heading(room, DarkroomWords.Write(LocalText.Culture, empty ? "Files.Empty" : missing ? "Files.NoApplicable"
            : delivery.Failure.IsSome ? "Files.Unavailable" : "Files.Preparing"));

        View Clause<T>(string caption, T current, Seq<T> choices, Func<T, string> label, Func<OutputCapture, T, OutputCapture> write) where T : notnull
            => PanelLayout.Setting(DarkroomWords.Write(LocalText.Culture, caption), current, busy ? [] : choices, label, value =>
                Change(room, caption, capture => write(capture, value)));

        View output = PanelLayout.Section(DarkroomWords.Write(LocalText.Culture, "Files.Output"), [
            PanelLayout.Line(DarkroomWords.Write(LocalText.Culture, "Files.Look"), PanelLayout.Button(LookName(room), Some(DarkroomPanel.Page(room, DarkroomInterface.Picture)))),
            .. files.Targets.Map((target, index) => Format(room, target, index, busy, form.State)),
            Clause("Files.Name", files.Naming, s_naming.Map(static preset => preset.Fields),
                static fields => s_naming.Find(preset => preset.Fields == fields).Map(preset => DarkroomWords.Write(LocalText.Culture, preset.Label))
                    .IfNone(() => DarkroomWords.FormatList(fields.Map(static field => field.Key), LocalText.Culture)),
                static (capture, fields) => capture with { Naming = fields }),
            Clause("Files.Existing", files.Overwrite, [false, true],
                static replace => DarkroomWords.Write(LocalText.Culture, replace ? "Files.Overwrite.Replace" : "Files.Overwrite.Keep"),
                static (capture, replace) => capture with { Overwrite = replace }),
            PanelLayout.Setting(DarkroomWords.Write(LocalText.Culture, "Files.Folder"), Some(files.Folder), busy ? [] : delivery.Recent.Map(static held => Some<OutputFolder>(new OutputFolder.Absolute(held)))
                    .Add(Some<OutputFolder>(new OutputFolder.BesideDocument([]))).Add(None),
                option => option.Match(Some: path => path switch {
                    OutputFolder.Absolute absolute => Shown(new DirectoryInfo(absolute.Folder.To())),
                    OutputFolder.BesideDocument { Segments.IsEmpty: true } => DarkroomWords.Write(LocalText.Culture, "Files.BesideModel"),
                    OutputFolder.BesideDocument beside => DarkroomWords.Write(LocalText.Culture, "Files.ModelSubfolder",
                        ("folder", Path.Join([.. beside.Segments.Map(static segment => segment.To())]))),
                }, None: static () => DarkroomWords.Write(LocalText.Culture, "Files.ChooseFolder")),
                next => next.Match(Some: path => Change(room, "Files.Folder", capture => capture with { Folder = path }), None: () => Browse(room))),
        ], Some(Form.Button(AddFormat, form.State)));
        Seq<PlannedFile.Print> prints = plan.Map(static current => toSeq(current.Files.OfType<PlannedFile.Print>()).Strict()).IfNone([]);
        FileProgress<PlannedFile.Print> progress = new(delivery, prints);
        string count = progress.Finished ? DarkroomWords.Write(LocalText.Culture, "Files.Written")
            : busy || !progress.Written.IsEmpty ? progress.CountReading : selected.ToString(LocalText.Culture);
        View rows = PanelLayout.Section(DarkroomWords.Write(LocalText.Culture, "Files.Prints"), [
            .. plan.Filter(_ => !prints.IsEmpty).Map(current => PrintRows.Listed(room, current, prints, form)).ToSeq(),
            .. delivery.Failure.Filter(_ => delivery.Refused.IsEmpty).Map(error => PanelLayout.Line(error.Message,
                IsFolderFailure(error) ? PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Files.ChangeFolder"), Some(Browse(room))) : new View.Layers())).ToSeq(),
        ], Some<View>(new View.Text(count) { Role = TypeRole.Note }));
        string verb = (delivery.Failure.IsSome, selected) switch {
            (true, _) => DarkroomWords.Write(LocalText.Culture, "Files.Retry"),
            (_, 0) => DarkroomWords.Write(LocalText.Culture, "Files.Deliver"),
            _ => DarkroomWords.Write(LocalText.Culture, "Morning.Deliver", ("count", selected)),
        };
        View button = delivery.Active.Map<View>(active => PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Files.Writing",
            ("current", int.Min(active.Total, active.Done + 1)), ("total", active.Total)), None))
            .IfNone(() => (empty, plan.IsNone, missing, delivery.Failure.IsSome) switch {
                (true, _, _, _) or (_, _, true, false) => PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Files.Choose"), DarkroomPanel.Page(room, DarkroomInterface.Views,
                    view => room.Prints.IsEmpty ? view : view with { Wall = new WallState.Morning(view.Wall.Seen) })),
                (_, true, _, true) or (_, _, true, true) => PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Files.Retry"), DeliveryReading.Refresh(room.Document)),
                (_, true, _, _) => PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Files.Preparing"), None),
                _ => Form.Button(plan.Exists(delivery.AllWritten) ? Reveal : Deliver with { Name = verb }, form.State),
            });
        return PanelLayout.Stage(layout, heading, [output, .. empty ? Seq<View>() : Seq(rows), CompanionRows.Body(room, form)],
            [button, Form.Button(OpenFile, form.State), Form.Button(Export, form.State)]);
    }

    private static View Format(DarkroomState room, OutputTarget target, int index, bool busy, Snapshot<DarkroomState> state) {
        string Word(string key) => DarkroomWords.Write(state.Format.Culture, key);
        string Title(OutputTarget output) => output.Title(state.Format.Culture);
        string ordinal = DarkroomWords.Write(state.Format.Culture, "Files.Target", ("index", index + 1));
        View Clause<T>(string key, T current, Seq<T> choices, Func<T, string> title, Func<T, OutputTarget> changed) where T : notnull
            => PanelLayout.Setting(Word(key), current, busy ? [] : choices, title,
                next => UpdateTarget(room, key, target, _ => Some(changed(next))));

        View Toggle(string key, bool active, Func<bool, OutputTarget> edit)
            => Clause(key, active, [false, true], on => Word(on ? "Files.Option.On" : "Files.Option.Off"), edit);
        View Quality(int quality, Func<int, OutputTarget> edit) => PanelLayout.Line(Word("Files.Quality"),
            PanelLayout.Button(quality.ToString(state.Format.Culture), Conversions.Present(!busy,
                new ValueDialog<int>(LocalText.Of(Word("Files.Quality")), new ValueKind<int>.Number(RasterCodec.Jpeg.Qualities)) { Initial = Some(quality) }
                    .Ask(Some(room.Document)).Bind(value => UpdateTarget(room, "Files.Quality", target, _ => Some(edit(value)))))));
        Seq<View> specific = target switch {
            OutputTarget.Exr exr => [Clause("Files.Layers", exr.HasLayers, [false, true], enabled => Word(enabled ? "Files.Layers.DepthMattes" : "Files.Layers.PictureAlone"),
                enabled => enabled ? exr with { ExtraLayers = true } : exr with { ExtraLayers = false, Position = false, Reader = None }),
                .. exr.HasLayers ? Seq(
                    Clause("Files.LayerReader", exr.Reader, Seq<Option<LayerReader>>(None) + toSeq(LayerReader.Items).Map(Some),
                        reader => reader.Map(held => Word($"Files.LayerReader.{held.Key}")).IfNone(() => Word("Files.LayerReader.Single")),
                        reader => exr with { Reader = reader, ExtraLayers = true }),
                    Toggle("Files.Mattes", exr.Mattes, enabled => exr with { Mattes = enabled }),
                    Toggle("Files.Position", exr.Position, enabled => exr with { Position = enabled })) : [],
                Clause("Files.Compression", exr.Codec, toSeq(ExrCompression.Items), codec => codec == ExrCompression.Pxr24 && exr.HasLayers
                        ? Word("Files.Compression.Pxr24DataZip") : codec.Key.ToUpperInvariant(), codec => exr with { Codec = codec })],
            OutputTarget.Layered layered => [Clause("Files.Layers", layered.Mode, toSeq(LayeredMode.Items),
                mode => Word(mode.Map(byEffect: "Files.Layers.ByEffect", byStage: "Files.Layers.ByStage", mattesOnly: "Files.Layers.MattesOnly")),
                mode => layered with { Mode = mode }),
                .. Conversions.Present(layered.Mode != LayeredMode.MattesOnly,
                    Toggle("Files.Position", layered.Position, enabled => layered with { Position = enabled })).ToSeq()],
            OutputTarget.Jpeg jpeg => [Quality(jpeg.Quality, value => jpeg with { Quality = value })],
            OutputTarget.Heic heic => [Quality(heic.Quality, value => heic with { Quality = value })],
            OutputTarget.GainMap gain => [Quality(gain.Quality, value => gain with { Quality = value })],
            OutputTarget.Targa targa => [Toggle("Files.RunLength", targa.RunLength, enabled => targa with { RunLength = enabled })],
            OutputTarget.Png or OutputTarget.Tiff or OutputTarget.Dng or OutputTarget.Bmp => [],
        };
        bool multiple = room.Queue.Output.Targets.Count > 1;
        View remove = PanelLayout.Button(Word("Files.RemoveFormat"), Conversions.Present(!busy, UpdateTarget(room, "Files.RemoveFormat", target,
            static _ => Option<OutputTarget>.None)));
        return new View.Flex(PhysicalAxis.Vertical, [.. multiple ? Seq(PanelLayout.Line(ordinal, remove, TypeRole.Note)) : [],
            Clause("Files.Format", target.Format(), OutputTarget.Offered, Title, target.Retyped),
            .. Conversions.Present(target.OfferedDepths.Count > 1, Clause("Files.Depth", target.BitDepth, target.OfferedDepths,
                depth => DarkroomWords.Write(state.Format.Culture, depth.Levels.IsSome ? "Files.Depth.Integer" : "Files.Depth.Float", ("bits", depth.Bits)),
                target.WithDepth)).ToSeq(),
            PanelLayout.Line(Word("Files.Color"), new View.Text(Word(target switch {
                OutputTarget.Dng => "Files.Color.Raw",
                OutputTarget.Heic heic when heic.Depth == OutputDepth.UInt10 => "Files.Color.Hdr",
                OutputTarget.GainMap => "Files.Color.GainMap",
                OutputTarget.Layered layered when layered.Depth.Levels.IsNone => "Files.Color.LinearLayers",
                OutputTarget.Layered => "Files.Color.IntegerLayers",
                OutputTarget.Png or OutputTarget.Tiff or OutputTarget.Exr or OutputTarget.Jpeg or OutputTarget.Heic or OutputTarget.Bmp or OutputTarget.Targa
                    => target.BitDepth.Levels.IsNone ? "Files.Color.Linear" : "Files.Color.Display",
            })) { Role = TypeRole.Note }),
            .. target.AlphaChannel.Map(alpha => Toggle("Files.Alpha", alpha, target.WithAlpha)).ToSeq(),
            .. specific]) {
            Key = new Key.Named(target.Recipe.ToString("N")),
            Gap = Gap.Row,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    internal static IO<Unit> UpdateTarget(DarkroomState room, string label, OutputTarget target, Func<OutputTarget, Fin<Option<OutputTarget>>> change)
        => Change(room, label, capture =>
            from current in capture.Targets.Find(live => live == target).ToFin(Fault.Of(DarkroomReason.Missing, target))
            from changed in change(current)
            select capture with {
                Targets = capture.Targets.Bind(live => live.Recipe == current.Recipe
                ? changed.Map(next => next with { Recipe = current.Recipe }).ToSeq() : Seq(live)).Strict()
            });

    private static IO<Unit> Change(DarkroomState room, string label, Func<OutputCapture, Fin<OutputCapture>> write)
        => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, label),
            queue => write(queue.Output).Map(output => queue with { Output = output })));

    private static Offer<DarkroomState, OutputTarget> AddFormat { get; } = Row.Choose<DarkroomState, OutputTarget>(
        DarkroomWords.Write(LocalText.Culture, "Files.AddFormat"), static _ => OutputTarget.Offered,
        static (room, format) => room with { Queue = room.Queue with { Output = room.Queue.Output.Added(format) } }) with {
        Shown = static room => room.Delivery.Active.IsNone,
        Face = static (_, target) => new Item<OutputTarget>(target.Title(LocalText.Culture)),
    };

    private static IO<Unit> Browse(DarkroomState room)
        => new ValueDialog<FilePath>(LocalText.Of(DarkroomWords.Write(LocalText.Culture, "Files.Folder")),
            new ValueKind<FilePath>.File(new FileRules(FileChoice.Folder), static path => Some(path), static picked => picked.Head.ToFin(Errors.Cancelled)) {
                InitialFolder = room.Delivery.Folder || Optional(room.Queue.Output.Folder as OutputFolder.Absolute).Map(static absolute => absolute.Folder),
            })
            .Ask(Some(room.Document))
            .Bind(path => Change(room, "Files.Folder", capture => OutputFolder.Validated(path.To()).Map(next => capture with { Folder = next })));

    private static string Shown(DirectoryInfo folder) => Path.Join(folder.Parent?.Name, folder.Name);

    private static bool IsFolderFailure(Error failure) => failure.HasException<IOException>() || failure.HasException<UnauthorizedAccessException>()
        || failure.Only(RhinoReason.Taken, RhinoReason.Unwritable) || StorageReason.AccessDenied.IsCauseOf(failure) || StorageReason.Taken.IsCauseOf(failure);

    internal static Option<Command<T>> Recovery<T>(DarkroomState room, Error failure) where T : notnull
        => (room.Delivery.Active.IsSome, IsFolderFailure(failure), failure.IsType<Fault<DarkroomReason>>()) switch {
            (true, _, _) => None,
            (_, true, _) => Some<Command<T>>(Row.Run<T>(DarkroomWords.Write(LocalText.Culture, "Files.ChangeFolder"), _ => Browse(room)) with { Emphasis = Emphasis.Primary }),
            (_, _, true) => Some<Command<T>>(Row.Run<T>(DarkroomWords.Write(LocalText.Culture, "Files.ReviewViews"), _ => DarkroomPanel.Page(room, DarkroomInterface.Views))),
            _ => None,
        };

    internal static string LookName(DarkroomState room) => room.Now.LookName(room.Looks, room.ActiveLook, room.Stack).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Files.Lut.Default"));

    public static Command<DarkroomState> Deliver { get; } = Row.Run<DarkroomState>(nameof(Deliver), static room =>
        room.Delivery.Plan.Filter(plan => room.Delivery.Active.IsNone && !plan.Files.IsEmpty && !room.Delivery.AllWritten(plan))
            .ToFin(room.Delivery.Failure.IfNone(Fault.Of(DarkroomReason.Missing, nameof(DeliveryPlan))))
            .Map(plan => IO.lift(() => ignore(Session.StartAsync(DeliveryReading.Deliver(room.Document, plan), nameof(Deliver)))))) with {
        Emphasis = Emphasis.Primary,
        Shown = static room => room.Delivery.Active.IsNone && room.Delivery.Plan.Exists(plan => !plan.Files.IsEmpty && !room.Delivery.AllWritten(plan)),
    };

    public static Command<DarkroomState> Reveal { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"), static room =>
        room.Delivery.Plan.Filter(room.Delivery.AllWritten).ToFin(Fault.Of(DarkroomReason.Missing, nameof(DeliveryPlan)))
            .Map(plan => FileViewer.Reveal(plan.Files.Map(static file => file.Destination))));

    public static Command<DarkroomState> Marked { get; } = Deliver with { Name = DarkroomWords.Write(LocalText.Culture, "Morning.DeliverTitle"), Emphasis = Emphasis.Standard };

    public static Command<DarkroomState> Export { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.Export"), static room =>
        DarkroomPanel.Interface.Ask(room.Document, new Question<OutputExport>(DarkroomWords.Write(LocalText.Culture, "Files.Export"),
            OutputExport.Lut.Default, Group.Derived<OutputExport>()) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Files.Export")) },
            export => export.Run(room.Document)));

    private static Command<DarkroomState> OpenFile { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.OpenFile"), static room =>
        new ValueDialog<FilePath>(LocalText.Of(DarkroomWords.Write(LocalText.Culture, "Files.OpenFile")), ValueKind.File(new FileRules(FileChoice.Open)))
            .Ask(Some(room.Document)).Bind(path => DarkroomPanel.Page(room, DarkroomInterface.Files) >> OutputProof.Open(room, path)));

    internal static string Bytes(long bytes) => DarkroomWords.FormatBytes(bytes, LocalText.Culture);

    internal static string SizeText(DeliverySize size)
        => string.Join(" · ", [
            .. Conversions.Present(size.WrittenCount > 0,
                string.Join(" ", DarkroomWords.Write(LocalText.Culture, "Files.Written"), Bytes(size.WrittenBytes))).ToSeq(),
            .. Conversions.Present(size.WrittenCount < size.Count, DarkroomWords.Write(LocalText.Culture, "Files.Estimated", ("size", Bytes(size.RemainingBytes)))).ToSeq(),
        ]);
}
