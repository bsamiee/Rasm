using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Render;
using Rhino.UI;
using SkiaSharp;
using SuperLinq;

namespace Darkroom.Interface;

internal closed record OutputProof(FilePath Path) {
    internal Option<Guid> Delivery { get; init; }
    internal sealed record Planned(FilePath Path) : OutputProof(Path) {
        internal Option<LayerKey> Focus { get; init; }
    }
    internal sealed record Reading(FilePath Path, Guid Request) : OutputProof(Path);
    internal sealed record Read(FilePath Path, Guid Request, Fin<Inspection> Result) : OutputProof(Path) {
        internal Option<Detail> Focus { get; init; }
    }

    internal sealed record Detail(int Sheet, Option<string> Channel = default, float Exposure = 0f);
    internal sealed record Sheet(string Label, IO<PixelFrame> Image, Option<DisplayMapping> Mapping = default) {
        internal Seq<(string Name, IO<PixelFrame> Image)> Components { get; init; }
        internal Option<PixelExtent> Extent { get; init; }
        internal bool Deep { get; init; }
    }
    internal sealed record Inspection(Option<CameraView> Camera, Option<double> Density, UnitSystem PrintUnit, Seq<Sheet> Sheets);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class FileRows {

    private static readonly ColorEncoding s_linear = ColorEncoding.Srgb with { Transfer = new Transfer.Linear() };
    private static readonly DisplayMapping.Coordinates s_coordinates = new(Some((Vector3.Zero, Vector3.One))) { UseAlpha = true };

    // --- [FILES]

    private static readonly Seq<(Seq<NameField> Fields, string Label)> s_naming = [
        ([NameField.View, NameField.Look], "Files.Naming.ViewLook"),
        ([NameField.Project, NameField.View, NameField.Look], "Files.Naming.ProjectViewLook"),
        ([NameField.View, NameField.Date], "Files.Naming.ViewDate"),
        ([NameField.View], "Files.Naming.ViewAlone"),
    ];

    private static readonly Field<Bound<bool>, bool> s_included = new(new Property<Bound<bool>, bool>(new Key.Named(nameof(OutputExport)), nameof(OutputExport),
        static option => option.Value) {
        Write = Some<Func<Bound<bool>, bool, Fin<Bound<bool>>>>(static (option, on) => option with { Value = Some(on) }),
    }) { Control = ControlForm.Check };

    public static Seq<Group<DarkroomState>> Groups => [new(OpenFile, Export, Marked)];

    private static View Heading(DarkroomState room, string waiting)
        => ViewRows.Heading(DarkroomWords.Write(LocalText.Culture, "Files.Title"),
            room.Delivery.Plan.Filter(static plan => !plan.Files.IsEmpty).Map(plan => DarkroomWords.Write(LocalText.Culture, "Files.Summary",
                ("count", plan.Files.Count), ("size", SizeText(room.Delivery.Bytes(plan), !room.Delivery.AllWritten(plan))))).IfNone(waiting),
            room.Delivery.Plan.Map<View>(plan => new View.Text(DarkroomWords.Write(LocalText.Culture, "Files.Free", ("size", Bytes(plan.FreeBytes)))) {
                Role = TypeRole.Note,
            }).ToSeq());

    internal static View Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        OutputCapture files = room.Delivery.Active.Bind(_ => room.Delivery.Plan).Map(static plan => plan.Capture).IfNone(room.Queue.Output);
        DeliveryReading delivery = room.Delivery;
        Option<DeliveryPlan> plan = delivery.Plan;
        Option<DeliveryPlan> finished = plan.Filter(delivery.AllWritten);
        bool busy = delivery.Active.IsSome;
        int selected = room.Deliverable.Count;
        bool empty = selected == 0 && !files.ExportLut && !files.ExportStMap;
        bool missing = plan.Exists(static current => current.Files.IsEmpty);
        string folder = DarkroomWords.Write(LocalText.Culture, "Files.Folder");
        View heading = Heading(room, DarkroomWords.Write(LocalText.Culture, empty ? "Files.Empty" : missing ? "Files.NoApplicable"
            : delivery.Failure.IsSome ? "Files.Unavailable" : "Files.Preparing"));

        View Clause<T>(string caption, T current, Seq<T> choices, Func<T, string> label, Func<OutputCapture, T, OutputCapture> write) where T : notnull
            => ViewRows.Setting(DarkroomWords.Write(LocalText.Culture, caption), current, busy ? [] : choices, label, value =>
                Change(room, caption, capture => write(capture, value)));

        View output = ViewRows.Section(DarkroomWords.Write(LocalText.Culture, "Files.Output"), [
            ViewRows.Line(DarkroomWords.Write(LocalText.Culture, "Files.Look"), ViewRows.Button(LookName(room), Some(ViewRows.Page(room, DarkroomInterface.Picture)))),
            .. files.Targets.Map((target, index) => Format(room, target, index, busy, form.State)),
            Clause("Files.Name", files.Naming, s_naming.Map(static preset => preset.Fields),
                static fields => s_naming.Find(preset => preset.Fields == fields).Map(preset => DarkroomWords.Write(LocalText.Culture, preset.Label))
                    .IfNone(() => DarkroomWords.FormatList(fields.Map(static field => field.Key), LocalText.Culture)),
                static (capture, fields) => capture with { Naming = fields }),
            Clause("Files.Existing", files.Overwrite, [false, true],
                static replace => DarkroomWords.Write(LocalText.Culture, replace ? "Files.Overwrite.Replace" : "Files.Overwrite.Keep"),
                static (capture, replace) => capture with { Overwrite = replace }),
            ViewRows.Setting(folder, Some(files.Folder), busy ? [] : delivery.Recent.Map(static held => Some<OutputFolder>(new OutputFolder.Absolute(held)))
                    .Add(Some<OutputFolder>(new OutputFolder.BesideDocument([]))).Add(None),
                option => option.Match(Some: path => path switch {
                    OutputFolder.Absolute absolute => Shown(new DirectoryInfo(absolute.Folder.To())),
                    OutputFolder.BesideDocument { Segments.IsEmpty: true } => DarkroomWords.Write(LocalText.Culture, "Files.BesideModel"),
                    OutputFolder.BesideDocument beside => DarkroomWords.Write(LocalText.Culture, "Files.ModelSubfolder",
                        ("folder", Path.Join([.. beside.Segments.Map(static segment => segment.To())]))),
                }, None: static () => DarkroomWords.Write(LocalText.Culture, "Files.ChooseFolder")),
                next => next.Match(Some: path => Change(room, "Files.Folder", capture => capture with { Folder = path }), None: () => Browse(room))),
        ], Some(Form.Button(AddFormat, form.State)));
        string includeTitle = DarkroomWords.Write(LocalText.Culture, "Files.Include");
        Bound<bool> table = Property.Of(static (DarkroomState state) => state.Queue.Output.ExportLut).In(form.State) with {
            Name = DarkroomWords.Write(LocalText.Culture, "Files.Lut", ("look", LookName(room))),
            Settable = !busy,
        };
        Bound<bool> lens = Property.Of(static (DarkroomState state) => state.Queue.Output.ExportStMap).In(form.State) with {
            Name = DarkroomWords.Write(LocalText.Culture, "Files.LensMap"),
            Settable = !busy,
        };
        Seq<Bound<bool>> options = [table, lens];
        Seq<string> excluded = room.Picture.LutOmitted.Map(static effect => effect.Kind.Name).Distinct().Strict();
        Seq<PlannedFile.Auxiliary> companions = plan.Map(static held => toSeq(held.Files.OfType<PlannedFile.Auxiliary>()).Strict()).IfNone([]);
        Seq<PlannedFile.Auxiliary> Tables(bool lut) => companions.Filter(file => (file.Export is OutputExport.Lut) == lut);
        bool Writing(bool lut) => Tables(lut).Exists(file => delivery.Writing == Some(file.Destination));
        View include = ViewRows.Section(includeTitle, [
            new CollectionView<Bound<bool>>(new Bound<Seq<Bound<bool>>>(new Key.Named(nameof(OutputExport)), includeTitle, Some(options),
                edit => edit.Phase == EditPhase.Commit
                    ? IO.lift(edit.Change(options)).Bind(next => next.Filter(option => !options.Exists(held => held.Key == option.Key && held.Value == option.Value))
                        .MapM(static option => option.Write(EditPhase.Commit, option.Value.Exists(static on => on))).Map(static _ => unit))
                    : unitIO) { Settable = !busy }, option => {
                bool lut = option.Key == table.Key;
                Seq<PlannedFile.Auxiliary> candidates = Tables(lut).Strict();
                Option<PlannedFile.Auxiliary> first = candidates.Head;
                Seq<PlannedFile.Auxiliary> saved = candidates.Filter(file => delivery.Written.ContainsKey(file.Destination)).Strict();
                Option<Error> failure = candidates.Choose(file => delivery.Refused.Find(file.Destination)).Head;
                string detail = !lut ? DarkroomWords.Write(LocalText.Culture, "Files.Coordinates")
                    : excluded.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Files.LutPointColor") : DarkroomWords.LutOmitted(excluded, LocalText.Culture);
                Option<string> unmapped = plan.Filter(static held => held.Unmapped > 0).Map(held =>
                    DarkroomWords.Write(LocalText.Culture, "Files.MapUnavailable", ("count", held.Unmapped)));
                Option<string> status = Writing(lut) ? Some(DarkroomWords.Write(LocalText.Culture, "Files.Active"))
                    : saved.IsEmpty ? None : Some(saved.Count == candidates.Count ? DarkroomWords.Write(LocalText.Culture, "Files.Written")
                        : DarkroomWords.Write(LocalText.Culture, "Files.Progress", ("done", saved.Count), ("total", candidates.Count)));
                return new Item<Bound<bool>>(option.Name) {
                    Picture = Conversions.Present<ItemPicture>(lut && room.Picture.Frame.IsSome || first.IsSome, new ItemPicture.Live(lut
                        ? (object)(option.Key, room.Picture.SourceId, room.Picture.Revision, room.Stack)
                        : (option.Key, first, plan.Map(static held => held.Key)), size => lut
                        ? RenderPicture.Frame(PictureCache.Of(room.Document), room,
                            EffectChain.Validated(toSeq(room.Stack.Effects.AsEnumerable().Except(room.Picture.LutOmitted))), None, size)
                        : SheetImage(from file in IO.lift(first.ToFin(Fault.Of(DarkroomReason.Missing, nameof(OutputExport.StMap))))
                                     from view in IO.lift(file.Camera.ToFin(Fault.Of(DarkroomReason.Missing, nameof(CameraView))))
                                     from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                                     from grade in IO.lift(file.LensFrame.Bind(frame => plan.Map(held => held.Grade(frame.Entry)))
                                         .IfNone(() => Fin.Succ(plan.Map(static held => held.Stack).IfNone(room.Stack))))
                                     from pixels in OutputExport.Coordinates(view, grade, extent, file.Region)
                                     select pixels, size, Some<DisplayMapping>(s_coordinates)))),
                    Omitted = !option.Value.Exists(static on => on),
                    On = Some(s_included with { Name = option.Name }),
                    Reading = Some(candidates.Count > 1 ? DarkroomWords.Write(LocalText.Culture, "Files.Count", ("count", candidates.Count))
                        : lut ? LutFormat.Cube.Extension : OutputTarget.Exr.Suffix.To()),
                    Note = Some(string.Join(" · ", status.ToSeq().Add(detail) + (lut ? [] : unmapped.ToSeq())
                        + failure.Map(static error => error.Message).ToSeq())),
                    Progress = failure.Map<Progress>(static error => new Progress.Failed(error)),
                    Actions = failure.Bind(error => Recovery<Bound<bool>>(room, error)).ToSeq()
                        + saved.Head.Bind(file => lut ? None : Some((Command<Bound<bool>>)Row.Run<Bound<bool>>(
                            DarkroomWords.Write(LocalText.Culture, "Files.Open"), _ => Open(room, file.Destination, plan.Map(static held => held.Key))))).ToSeq()
                        + Conversions.Present(!saved.IsEmpty, (Command<Bound<bool>>)Row.Run<Bound<bool>>(DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"),
                            _ => FileViewer.Reveal(saved.Map(static file => file.Destination)))).ToSeq(),
                };
            }, static option => option.Key) {
                Arrangement = ViewRows.Thumbnails(54f, 36f),
                Chosen = Some(new Bound<Selection>(new Key.Named(nameof(DeliveryReading.Writing)), includeTitle,
                    Some<Selection>(new Selection.One(options.Find(option => Writing(option.Key == table.Key))
                        .Map(static option => option.Key))), static _ => unitIO)),
                Ordered = false, Removable = false, Pictures = form.Pictures,
                Activated = Conversions.Present<Func<Bound<bool>, IO<Unit>>>(!busy, static option => option.Write(EditPhase.Commit, !option.Value.Exists(static on => on))),
            },
        ]);
        Option<View> progress = plan.Map<View>(current => {
            Seq<PlannedFile.Print> prints = toSeq(current.Files.OfType<PlannedFile.Print>()).Strict();
            int written = prints.Count(file => delivery.Written.ContainsKey(file.Destination));
            return new View.Text(prints.Count > 0 && written == prints.Count ? DarkroomWords.Write(LocalText.Culture, "Files.Written")
                : busy || written > 0 ? DarkroomWords.Write(LocalText.Culture, "Files.Progress", ("done", written), ("total", prints.Count))
                : selected.ToString(LocalText.Culture)) { Role = TypeRole.Note };
        });
        View rows = ViewRows.Section(DarkroomWords.Write(LocalText.Culture, "Files.Prints"), [
            .. plan.Filter(static current => !current.Files.IsEmpty).Map(current => Listed(room, current, form)).ToSeq(),
            .. delivery.Failure.Filter(_ => delivery.Refused.IsEmpty).Map(error => ViewRows.Line(error.Message,
                IsFolderFailure(error) ? ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.ChangeFolder"), Some(Browse(room)))
                    : new View.Layers())).ToSeq(),
        ], progress);
        string verb = (delivery.Failure.IsSome, selected) switch {
            (true, _) => DarkroomWords.Write(LocalText.Culture, "Files.Retry"),
            (_, 0) => DarkroomWords.Write(LocalText.Culture, "Files.Deliver"),
            _ => DarkroomWords.Write(LocalText.Culture, "Morning.Deliver", ("count", selected)),
        };
        View button = empty || missing && delivery.Failure.IsNone ? ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Choose"),
                ViewRows.Page(room, DarkroomInterface.Views) >> DarkroomState.Write(room.Document, view =>
                    room.Prints.IsEmpty ? view : view with { Wall = new WallState.Morning(view.Wall.Seen) }))
            : delivery.Active.Map<View>(active => ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Writing",
            ("current", int.Min(active.Total, active.Done + 1)), ("total", active.Total)), None))
            .IfNone(() => (plan.IsNone || missing, delivery.Failure.IsSome) switch {
                (true, true) => ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Retry"), DeliveryReading.Refresh(room.Document)),
                (true, false) => ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Preparing"), None),
                (false, _) => Form.Button(finished.IsSome ? Reveal : Deliver with { Name = verb }, form.State),
            });
        return ViewRows.Stage(layout, heading, [output, .. empty ? Seq<View>() : Seq(rows), include],
            [button, Form.Button(OpenFile, form.State), Form.Button(Export, form.State)]);
    }

    private static View Format(DarkroomState room, OutputTarget target, int index, bool busy, Snapshot<DarkroomState> state) {
        string Word(string key) => DarkroomWords.Write(state.Format.Culture, key);
        string Title(OutputTarget output) => output.Title(state.Format.Culture);
        string ordinal = DarkroomWords.Write(state.Format.Culture, "Files.Target", ("index", index + 1));
        View Clause<T>(string key, T current, Seq<T> choices, Func<T, string> title, Func<OutputTarget, T, OutputTarget> changed) where T : notnull
            => ViewRows.Setting(Word(key), current, busy ? [] : choices, title,
                next => UpdateTarget(room, key, index, target, live => Some(changed(live, next))));

        View Toggle(string key, bool active, Func<OutputTarget, bool, OutputTarget> edit)
            => Clause(key, active, [false, true], on => Word(on ? "Files.Option.On" : "Files.Option.Off"), edit);
        View Quality(int quality, Func<OutputTarget, int, OutputTarget> edit) => ViewRows.Line(Word("Files.Quality"),
            ViewRows.Button(quality.ToString(state.Format.Culture), Conversions.Present(!busy,
                new ValueDialog<int>(LocalText.Of(Word("Files.Quality")), new ValueKind<int>.Number(RasterCodec.Jpeg.Qualities)) { Initial = Some(quality) }
                    .Ask(Some(room.Document)).Bind(value => UpdateTarget(room, "Files.Quality", index, target, live => Some(edit(live, value)))))));
        Seq<View> specific = target switch {
            OutputTarget.Exr exr => [Clause("Files.Layers", exr.HasLayers, [false, true], enabled => Word(enabled ? "Files.Layers.DepthMattes" : "Files.Layers.PictureAlone"),
                (live, enabled) => live is OutputTarget.Exr held
                    ? enabled ? held with { ExtraLayers = true } : held with { ExtraLayers = false, Position = false, Reader = None }
                    : live),
                .. exr.HasLayers ? Seq(
                    Clause("Files.LayerReader", exr.Reader, Seq<Option<LayerReader>>(None) + toSeq(LayerReader.Items).Map(Some),
                        reader => reader.Map(held => Word($"Files.LayerReader.{held.Key}")).IfNone(() => Word("Files.LayerReader.Single")),
                        static (live, reader) => live is OutputTarget.Exr held ? held with { Reader = reader, ExtraLayers = true } : live),
                    Toggle("Files.Mattes", exr.Mattes, static (live, enabled) => live is OutputTarget.Exr held ? held with { Mattes = enabled } : live),
                    Toggle("Files.Position", exr.Position, static (live, enabled) => live is OutputTarget.Exr held ? held with { Position = enabled } : live)) : [],
                Clause("Files.Compression", exr.Codec, toSeq(ExrCompression.Items), codec => codec == ExrCompression.Pxr24 && exr.HasLayers
                        ? Word("Files.Compression.Pxr24DataZip") : codec.Key.ToUpperInvariant(),
                    static (live, codec) => live is OutputTarget.Exr held ? held with { Codec = codec } : live)],
            OutputTarget.Layered layered => [Clause("Files.Layers", layered.Mode, toSeq(LayeredMode.Items),
                mode => Word(mode.Map(byEffect: "Files.Layers.ByEffect", byStage: "Files.Layers.ByStage", mattesOnly: "Files.Layers.MattesOnly")),
                static (live, mode) => live is OutputTarget.Layered held ? held with { Mode = mode } : live),
                .. layered.Mode == LayeredMode.MattesOnly ? Seq<View>() : Seq(Toggle("Files.Position", layered.Position,
                    static (live, enabled) => live is OutputTarget.Layered held ? held with { Position = enabled } : live))],
            OutputTarget.Jpeg jpeg => [Quality(jpeg.Quality, static (live, value) => live is OutputTarget.Jpeg held ? held with { Quality = value } : live)],
            OutputTarget.Heic heic => [Quality(heic.Quality, static (live, value) => live is OutputTarget.Heic held ? held with { Quality = value } : live)],
            OutputTarget.GainMap gain => [Quality(gain.Quality, static (live, value) => live is OutputTarget.GainMap held ? held with { Quality = value } : live)],
            OutputTarget.Targa targa => [Toggle("Files.RunLength", targa.RunLength, static (live, enabled) => live is OutputTarget.Targa held
                ? held with { RunLength = enabled } : live)],
            OutputTarget.Png or OutputTarget.Tiff or OutputTarget.Dng or OutputTarget.Bmp => [],
        };
        bool multiple = room.Queue.Output.Targets.Count > 1;
        View remove = ViewRows.Button(Word("Files.RemoveFormat"), Conversions.Present(!busy, UpdateTarget(room, "Files.RemoveFormat", index, target,
            static _ => Option<OutputTarget>.None)));
        return new View.Flex(PhysicalAxis.Vertical, [.. multiple ? Seq(ViewRows.Line(ordinal, remove, TypeRole.Note)) : [],
            Clause("Files.Format", target.Format(), OutputTarget.Offered, Title, static (live, format) => live.Retyped(format)),
            .. Conversions.Present(target.OfferedDepths.Count > 1, Clause("Files.Depth", target.BitDepth, target.OfferedDepths,
                depth => DarkroomWords.Write(state.Format.Culture, depth.Levels.IsSome ? "Files.Depth.Integer" : "Files.Depth.Float", ("bits", depth.Bits)),
                static (live, depth) => live.WithDepth(depth))).ToSeq(),
            ViewRows.Line(Word("Files.Color"), new View.Text(Word(target switch {
                OutputTarget.Dng => "Files.Color.Raw",
                OutputTarget.Heic heic when heic.Depth == OutputDepth.UInt10 => "Files.Color.Hdr",
                OutputTarget.GainMap => "Files.Color.GainMap",
                OutputTarget.Layered layered when layered.Depth.Levels.IsNone => "Files.Color.LinearLayers",
                OutputTarget.Layered => "Files.Color.IntegerLayers",
                _ => target.BitDepth.Levels.IsNone ? "Files.Color.Linear" : "Files.Color.Display",
            })) { Role = TypeRole.Note }),
            .. target.AlphaChannel.Map(alpha => Toggle("Files.Alpha", alpha, static (live, next) => live.WithAlpha(next))).ToSeq(),
            .. specific]) {
            Key = new Key.Ordinal((uint)index),
            Gap = Gap.Row,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private static IO<Unit> UpdateTarget(DarkroomState room, string label, int index, OutputTarget target, Func<OutputTarget, Fin<Option<OutputTarget>>> change)
        => Change(room, label, capture => capture.Targets.At(index).Filter(live => live == target && capture.Targets == room.Queue.Output.Targets)
            .ToFin(Fault.Of(DarkroomReason.Missing, index))
            .Bind(change).Map(next => capture with { Targets = capture.Targets.Take(index) + next.ToSeq() + capture.Targets.Skip(index + 1) }));

    private static IO<Unit> Change(DarkroomState room, string label, Func<OutputCapture, Fin<OutputCapture>> write)
        => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, label),
            queue => write(queue.Output).Map(output => queue with { Output = output })));

    private static Offer<DarkroomState, OutputTarget> AddFormat { get; } = Row.Choose<DarkroomState, OutputTarget>(
        DarkroomWords.Write(LocalText.Culture, "Files.AddFormat"), static _ => OutputTarget.Offered,
        static (room, format) => Changed(room, room.Queue.Output.Added(format))) with {
        Shown = static room => room.Delivery.Active.IsNone,
        Face = static (_, target) => new Item<OutputTarget>(target.Title(LocalText.Culture)),
    };

    private static IO<Unit> Browse(DarkroomState room)
        => new ValueDialog<FilePath>(LocalText.Of(DarkroomWords.Write(LocalText.Culture, "Files.Folder")),
            new ValueKind<FilePath>.File(new FileRules(FileChoice.Folder), static path => Some(path), static picked => picked.Head.ToFin(Errors.Cancelled)) {
                InitialFolder = room.Delivery.Folder || Optional(room.Queue.Output.Folder as OutputFolder.Absolute).Map(static absolute => absolute.Folder),
            })
            .Ask(Some(room.Document))
            .Bind(path => Moved(room, path.To()));

    private static IO<Unit> Moved(DarkroomState room, string path)
        => IO.lift(OutputFolder.Validated(path)).Bind(next => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
            DarkroomWords.Write(LocalText.Culture, "Files.Folder"), queue => queue with { Output = queue.Output with { Folder = next } })));

    private static string Shown(DirectoryInfo folder) => Path.Join(folder.Parent?.Name, folder.Name);

    private static Command<T> Refolder<T>(DarkroomState room) where T : notnull
        => Row.Run<T>(DarkroomWords.Write(LocalText.Culture, "Files.ChangeFolder"),
            _ => Fault.Unless(room.Delivery.Active.IsNone, DarkroomReason.Busy, nameof(DeliveryReading.Active)).Map(_ => Browse(room))) with {
            Emphasis = Emphasis.Primary,
        };

    private static bool IsFolderFailure(Error failure) => failure.HasException<IOException>() || failure.HasException<UnauthorizedAccessException>()
        || failure.Only(RhinoReason.Taken, RhinoReason.Unwritable) || DataReason.AccessDenied.IsCauseOf(failure) || DataReason.Taken.IsCauseOf(failure);

    private static Option<Command<T>> Recovery<T>(DarkroomState room, Error failure) where T : notnull
        => room.Delivery.Active.IsSome ? None : IsFolderFailure(failure) ? Some(Refolder<T>(room))
            : Conversions.Present<Command<T>>(failure.IsType<Fault<DarkroomReason>>(), Row.Run<T>(
                DarkroomWords.Write(LocalText.Culture, "Files.ReviewViews"), _ => ViewRows.Page(room, DarkroomInterface.Views)));

    private static DarkroomState Changed(DarkroomState room, OutputCapture files) => room with { Queue = room.Queue with { Output = files } };

    private static string LookName(DarkroomState room) => room.Now.LookName(room.Looks, room.ActiveLook, room.Stack).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Files.Lut.Default"));

    // --- [DELIVERY]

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
        DarkroomPanel.Asked(room.Document, new Question<OutputExport>(DarkroomWords.Write(LocalText.Culture, "Files.Export"),
            new OutputExport.Lut(new EffectLut()), Group.Derived<OutputExport>()) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Files.Export")) },
            export => export.Run(room.Document)));

    private static Command<DarkroomState> OpenFile { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.OpenFile"), static room =>
        new ValueDialog<FilePath>(LocalText.Of(DarkroomWords.Write(LocalText.Culture, "Files.OpenFile")), ValueKind.File(new FileRules(FileChoice.Open)))
            .Ask(Some(room.Document)).Bind(path => ViewRows.Page(room, DarkroomInterface.Files) >> Open(room, path, None)));

    private static CollectionView<PlannedFile.Print> Listed(DarkroomState room, DeliveryPlan plan, Form<DarkroomState> form) {
        DeliveryReading delivery = room.Delivery;
        Seq<Seq<PlannedFile.Print>> groups = toSeq(plan.Files.OfType<PlannedFile.Print>().GroupBy(static file => (file.View, file.Index)))
            .Map(static group => toSeq(group).Strict()).Strict();
        Seq<PlannedFile.Print> rows = groups.Choose(static group => group.Head).Strict();
        HashMap<FilePath, Seq<PlannedFile.Print>> series = toHashMap(groups.Choose(static group => group.Head.Map(first => (first.Destination, group))));
        Key key = new Key.Named(nameof(DeliveryPlan.Files));
        string label = DarkroomWords.Write(LocalText.Culture, "Files.Prints");
        Selection chosen = new Selection.One(room.View.OutputProof.Filter(proof => proof.Delivery == Some(plan.Key)).Bind(proof =>
            rows.Find(first => series.Find(first.Destination).Exists(files => files.Exists(file => file.Destination == proof.Path)))
                .Map(first => FileKey(first.Destination))));
        return new CollectionView<PlannedFile.Print>(new Bound<Seq<PlannedFile.Print>>(key, label, Some(rows), static _ => unitIO), first => {
            Seq<PlannedFile.Print> files = series.Find(first.Destination).IfNone([first]);
            Seq<PlannedFile.Print> written = files.Filter(file => delivery.Written.ContainsKey(file.Destination)).Strict();
            Option<(FilePath Path, Error Error)> failure = files.Choose(file => delivery.Refused.Find(file.Destination).Map(error => (file.Destination, error))).Head
                || FailedGrade(plan, first).Map(error => (first.Destination, error));
            bool writing = files.Exists(file => delivery.Writing == Some(file.Destination));
            int layers = (from target in plan.Capture.Targets.At(first.Index)
                          from stack in target.UsesGrade ? plan.Grade(first.View).ToOption() : Some(EffectChain.Empty)
                          select target.IncludedLayers(stack, Some(first.Channels.IfNone([]))).Count).IfNone(0);
            long total = long.CreateSaturating(files.Map(file => (Int128)delivery.Written.Find(file.Destination).IfNone(file.EstimatedBytes)).Sum());
            string size = SizeText(total, written.Count != files.Count);
            Option<string> status = writing ? Some(DarkroomWords.Write(LocalText.Culture, "Files.Active"))
                : written.IsEmpty ? None : Some(written.Count == files.Count ? DarkroomWords.Write(LocalText.Culture, "Files.Written")
                    : DarkroomWords.Write(LocalText.Culture, "Files.Progress", ("done", written.Count), ("total", files.Count)));
            string detail = string.Join(" · ", status.ToSeq().Add(size)
                + Conversions.Present(files.Count > 1, DarkroomWords.Write(LocalText.Culture, "Files.FrameCount", ("count", files.Count))).ToSeq()
                + Conversions.Present(layers > 1, DarkroomWords.Write(LocalText.Culture, "Files.LayerCount", ("count", layers))).ToSeq()
                + PrintDescription(first).ToSeq()
                + failure.Map(held => files.Count > 1
                    ? DarkroomWords.Write(LocalText.Culture, "Files.FrameFailed", ("name", Path.GetFileName(held.Path.To())), ("reason", held.Error.Message))
                    : held.Error.Message).ToSeq());
            return new Item<PlannedFile.Print>(first.DisplayName) {
                Picture = from target in plan.Capture.Targets.At(first.Index)
                          from stack in target.UsesGrade ? plan.Grade(first.View).ToOption() : Some(EffectChain.Empty)
                          select (ItemPicture)new ItemPicture.Live((first.Source, stack, target),
                              size => Previewed(room, first, target, stack, new LayerKey.Beauty(), size)),
                Note = Some(detail),
                Progress = failure.Map<Progress>(static held => new Progress.Failed(held.Error))
                    || Conversions.Present<Progress>(writing, new Progress.Running(Some((Done: (long)written.Count, Total: (long)files.Count)))),
                Actions = failure.Bind(held => Recovery<PlannedFile.Print>(room, held.Error)).ToSeq()
                    + written.Find(file => Inspectable(room, file)).Map(file => (Command<PlannedFile.Print>)Row.Run<PlannedFile.Print>(
                        DarkroomWords.Write(LocalText.Culture, "Files.Open"), _ => Open(room, file.Destination, Some(plan.Key)))).ToSeq()
                    + Conversions.Present(!written.IsEmpty, (Command<PlannedFile.Print>)Row.Run<PlannedFile.Print>(DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"),
                        _ => FileViewer.Reveal(written.Map(static file => file.Destination)))).ToSeq(),
            };
        }, static file => FileKey(file.Destination)) {
            Arrangement = ViewRows.Thumbnails(54f, 36f),
            Hover = form.State.Hovered,
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Chosen = Some(new Bound<Selection>(key, label, Some(chosen), edit => edit.Phase == EditPhase.Commit
                ? IO.lift(edit.Change(chosen)).Bind(next => next.Lead
                    .Bind(picked => rows.Find(file => FileKey(file.Destination) == picked)).Map(first =>
                        series.Find(first.Destination).Bind(files => files.Find(file => Inspectable(room, file)))
                            .Map(file => Open(room, file.Destination, Some(plan.Key))).IfNone(() => Pin(room, first.Destination, plan.Key)))
                    .IfNone(unitIO))
                : unitIO) { Settable = true }),
            Activated = Some<Func<PlannedFile.Print, IO<Unit>>>(first => series.Find(first.Destination).Bind(files => files.Find(file => Inspectable(room, file)))
                .Map(file => Open(room, file.Destination, Some(plan.Key))).IfNone(() => Pin(room, first.Destination, plan.Key))),
        };
    }

    private static Key FileKey(FilePath path) => new Key.Named(path.To());

    private static Option<Error> FailedGrade(DeliveryPlan plan, PlannedFile.Print file)
        => from target in plan.Capture.Targets.At(file.Index).Filter(static held => held.UsesGrade)
           from error in plan.Grade(file.View).Match<Option<Error>>(Succ: static _ => None, Fail: Some)
           select error;

    private static bool Inspectable(DarkroomState room, PlannedFile file) => room.Delivery.Written.ContainsKey(file.Destination) && file is not PlannedFile.Auxiliary { Export: OutputExport.Lut };

    private static IO<Unit> Pin(DarkroomState room, FilePath path, Guid plan)
        => CancelInspection(room.Document) >> DarkroomState.Write(room.Document, view => view with {
            OutputProof = Some<OutputProof>(new OutputProof.Planned(path) { Delivery = Some(plan) }),
        });

    // --- [SHEETS]

    private static Group<DarkroomState> PlannedSheets(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print, OutputTarget target, EffectChain stack,
        Seq<LayerKey> layers, CultureInfo culture)
        => new(
            LayerMenu(culture, layers, key => LayerTitle(target, stack, key, culture), key => FocusPlan(room, plan, print, Some(key))),
            new Items<DarkroomState, LayerKey>(new Property<DarkroomState, Seq<LayerKey>>(new Key.Named(nameof(OutputTarget.Layers)), nameof(OutputTarget.Layers),
                _ => layers)) {
                Arrangement = ProofArrangement(layers.Count),
                Face = (held, key) => PlannedSheet(held, plan, print, target, stack, key),
                Identity = Some(LayerIdentity),
                Activated = Some<Func<DarkroomState, LayerKey, IO<Unit>>>((held, key) => FocusPlan(held, plan, print, Some(key))),
                Removable = false,
                Ordered = false,
            });

    internal static bool HasProof(DarkroomState room, SessionView session)
        => room.View.OutputProof.Exists(static proof => proof is OutputProof.Reading or OutputProof.Read)
            || Preview(room, session.Hover.Map(static held => held.Key)).IsSome;

    private static Option<PlannedFile.Print> Preview(DarkroomState room, Option<Key> hovered)
        => from plan in room.Delivery.Plan
           let prints = plan.Files.Choose(static file => Optional(file as PlannedFile.Print))
           let pinned = room.View.OutputProof.Filter(proof => proof.Delivery == Some(plan.Key))
               .Bind(proof => proof is OutputProof.Planned planned ? Some(FileKey(planned.Path)) : None)
           from print in (pinned || hovered).Bind(key => prints.Find(file => FileKey(file.Destination) == key)) || prints.Head
           where plan.Capture.Targets.At(print.Index).IsSome
           select print;

    public static Group<DarkroomState> Exploded { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.Map(room => room.View.OutputProof.Match<Seq<Row<DarkroomState>>>(
            Some: proof => proof switch {
                OutputProof.Reading reading => [Header(room, reading.Path, DarkroomWords.Write(snapshot.Format.Culture, "Files.Reading"), delivery: reading.Delivery)],
                OutputProof.Read actual => Reading(room, actual, snapshot.Format.Culture),
                OutputProof.Planned => Previewed(room, snapshot),
            },
            None: () => Previewed(room, snapshot))).IfNone([]),
    };

    private static Seq<Row<DarkroomState>> Previewed(DarkroomState room, Snapshot<DarkroomState> snapshot)
        => (from plan in room.Delivery.Plan
            from print in Preview(room, snapshot.Hovered)
            from target in plan.Capture.Targets.At(print.Index)
            select (Plan: plan, Print: print, Target: target)).Map(proof => {
            CultureInfo culture = snapshot.Format.Culture;
            string detail = string.Join(" · ", Seq(DarkroomWords.Write(culture,
                proof.Target.SupportsLayers ? "Files.WhatOneFileHolds" : "Files.OnePictureAlone")) + PrintDescription(proof.Print).ToSeq());
            Fin<EffectChain> grade = proof.Target.UsesGrade ? proof.Plan.Grade(proof.Print.View) : Fin.Succ(EffectChain.Empty);
            return grade.Match(Succ: stack => {
                Seq<string> absent = proof.Target.UnavailableGuides(stack, proof.Print.Channels.IfNone([]))
                    .Map(key => key.Title(stack, culture)).Strict();
                Seq<LayerKey> layers = proof.Target.Layers(stack, Some(proof.Print.Channels.IfNone([]))).Strict();
                string shown = absent.IsEmpty ? detail : string.Join(" · ", detail,
                    DarkroomWords.Write(culture, "Files.GuidesUnavailable", ("layers", DarkroomWords.FormatList(absent, culture))));
                Option<LayerKey> focused = room.View.OutputProof.Bind(picked => picked is OutputProof.Planned scheduled
                    && scheduled.Path == proof.Print.Destination && scheduled.Delivery == Some(proof.Plan.Key) ? scheduled.Focus.Filter(layers.Contains) : None);
                return Header(room, proof.Print.Destination, shown,
                    Conversions.Present(room.View.OutputProof.IsSome && Inspectable(room, proof.Print), Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Files.Open"),
                        held => Open(held, proof.Print.Destination, Some(proof.Plan.Key)))), Some(proof.Plan.Key))
                    .Cons(focused.Map(layer => Seq<Row<DarkroomState>>(PlannedFocus(room, proof.Plan, proof.Print, proof.Target, stack, layers, layer, culture)))
                        .IfNone(() => PlannedSheets(room, proof.Plan, proof.Print, proof.Target, stack, layers, culture).Rows));
            },
                Fail: error => Seq(Header(room, proof.Print.Destination, error.Message, delivery: Some(proof.Plan.Key))));
        }).IfNone([]);

    private static Row<DarkroomState> Header(DarkroomState room, FilePath path, string detail, Option<Operation<DarkroomState>> action = default,
        Option<Guid> delivery = default)
        => Row.Show<DarkroomState>(nameof(OutputProof), _ => new View.Flex(PhysicalAxis.Vertical, [
            new View.Text(Path.GetFileName(path.To())) {
                Role = TypeRole.Title, MaxLines = 2, Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            },
            new View.Text(string.Join(" · ", delivery.Filter(id => room.Delivery.Plan.Exists(plan => plan.Key == id))
                .Bind(id => FileStatus(room.Delivery, path)).ToSeq().Add(detail))) {
                Role = TypeRole.Note, MaxLines = 3, Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
            },
            .. room.View.OutputProof.Filter(proof => proof.Path == path && proof.Delivery == delivery)
                .Bind(_ => SeriesControls(room, path, delivery)).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, [
                .. action.Map(command => ViewRows.Button(command.Name.IfNone(string.Empty), command.Effect(room).ToOption())).ToSeq(),
                .. Conversions.Present((delivery.IsSome && room.Delivery.Plan.Exists(plan => delivery == Some(plan.Key)) && room.Delivery.Written.ContainsKey(path)) || room.View.OutputProof.Exists(proof =>
                    proof is OutputProof.Read { Result.IsSucc: true } && proof.Path == path), ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"),
                    FileViewer.Reveal([path]))).ToSeq(),
                .. room.View.OutputProof.IsSome
                    ? Seq(ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Pill.Done"),
                        CancelInspection(room.Document) >> Close(change => DarkroomState.Write(room.Document, change)))) : [],
            ]) { Gap = Gap.Inner },
        ]) { Gap = Gap.Inner });

    private static Option<View> SeriesControls(DarkroomState room, FilePath path, Option<Guid> delivery)
        => from plan in room.Delivery.Plan.Filter(plan => delivery == Some(plan.Key))
           from picked in plan.Files.Find(file => file.Destination == path)
           let files = plan.Files.Filter(file => SameSeries(picked, file)).Strict()
           let frame = files.FindIndex(file => file.Destination == path)
           where frame >= 0 && files.Count > 1
           select (View)new View.Flex(PhysicalAxis.Horizontal, [
               ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.PreviousFrame"), frame > 0 ? Some(MoveProof(room, files[frame - 1].Destination, plan.Key)) : None),
               new View.Text(DarkroomWords.Write(LocalText.Culture, "Files.FrameOf", ("frame", frame + 1), ("total", files.Count))) { Role = TypeRole.Note },
               ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.NextFrame"), files.At(frame + 1).Map(file => MoveProof(room, file.Destination, plan.Key))),
           ]) { Gap = Gap.Inner };

    private static bool SameSeries(PlannedFile selected, PlannedFile candidate)
        => (selected, candidate) switch {
            (PlannedFile.Print first, PlannedFile.Print next) => first.View == next.View && first.Index == next.Index,
            (PlannedFile.Auxiliary { Export: OutputExport.StMap, LensFrame: var first }, PlannedFile.Auxiliary { Export: OutputExport.StMap, LensFrame: var next })
                => first.Map(static frame => frame.Entry) == next.Map(static frame => frame.Entry),
            _ => false,
        };

    private static IO<Unit> MoveProof(DarkroomState room, FilePath path, Guid plan)
        => room.Delivery.Written.ContainsKey(path) && room.View.OutputProof.Exists(static proof => proof is OutputProof.Read or OutputProof.Reading)
            ? Open(room, path, Some(plan)) : Pin(room, path, plan);

    private static Option<string> FileStatus(DeliveryReading delivery, FilePath path)
        => delivery.Refused.Find(path).Map(static failure => failure.Message)
            || Conversions.Present(delivery.Writing == Some(path), DarkroomWords.Write(LocalText.Culture, "Files.Active"))
            || delivery.Written.Find(path).Map(static size => string.Join(" · ", DarkroomWords.Write(LocalText.Culture, "Files.Written"), Bytes(size)));

    private static Key LayerIdentity(LayerKey key) => new Key.Named(key.ToString());

    private static Fin<Option<OutputTarget>> Toggled(OutputTarget target, EffectChain stack, Option<Seq<RenderChannel>> channels, LayerKey layer) {
        OutputTarget toggled = target.ToggledLayer(layer);
        return Fault.Unless(target.Layers(stack, channels).Exists(key => !toggled.Omissions.Contains(key)), DarkroomReason.Missing, nameof(OutputTarget.Layers))
            .Map(_ => Some(toggled));
    }

    private static Item<LayerKey> PlannedSheet(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print, OutputTarget target, EffectChain stack, LayerKey key) {
        bool omitted = target.SupportsLayers && target.Omissions.Contains(key);
        string label = LayerTitle(target, stack, key, LocalText.Culture);
        Option<DifferenceGain> difference = Conversions.Present(key is LayerKey.Effect, DarkroomWords.FilmGain(hovered: false));
        return new Item<LayerKey>(label) {
            Omitted = omitted,
            Note = key switch {
                LayerKey.Matte => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.MatteEach")),
                LayerKey.Raw => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.AsRendered")),
                LayerKey.Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera } } =>
                    Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.InMeters")),
                LayerKey.InverseDepth => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.InverseMeters")),
                LayerKey.Position => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.WorldMeters")),
                LayerKey.Effect => Some(DarkroomWords.Write(LocalText.Culture, "Files.Proof.EffectChange")),
                LayerKey.Beauty when target.SupportsLayers => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.AsLeaves")),
                LayerKey.Beauty or LayerKey.Stage or LayerKey.Channel => None,
            },
            Picture = Some<ItemPicture>(new ItemPicture.Live((print.Source, stack, target, key, difference),
                size => Previewed(room, print, target, stack, key, size, difference))),
            Actions = Seq<Command<LayerKey>>(Row.Run<LayerKey>(DarkroomWords.Write(LocalText.Culture, "Files.Proof.Inspect"),
                layer => FocusPlan(room, plan, print, Some(layer)))) + Conversions.Present<Command<LayerKey>>(
                    target.SupportsLayers && room.Delivery.Active.IsNone && room.View.OutputProof.IsSome, Row.Run<LayerKey>(
                        DarkroomWords.Write(LocalText.Culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", label)),
                        layer => UpdateTarget(room, "Files.Layers", print.Index, target, live => Toggled(live, stack, Some(print.Channels.IfNone([])), layer)))).ToSeq(),
        };
    }

    private static Row<DarkroomState> PlannedFocus(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print, OutputTarget target,
        EffectChain stack, Seq<LayerKey> layers, LayerKey layer, CultureInfo culture)
        => Row.Show<DarkroomState>(nameof(OutputProof.Detail), _ => {
            int at = layers.FindIndex(key => key == layer);
            string label = LayerTitle(target, stack, layer, culture);
            IO<Unit> Choose(LayerKey next) => FocusPlan(room, plan, print, Some(next));
            return new View.Flex(PhysicalAxis.Vertical, [
                LayerNavigation(culture, FocusPlan(room, plan, print, None), layers.At(at - 1).Map(Choose), layers.At(at + 1).Map(Choose)),
                new View.Text(label) { Role = TypeRole.Heading, MaxLines = 2 },
                new View.Text(string.Join(" · ", DarkroomWords.Write(culture, "Files.Proof.Proxy"), MappingNote(PlannedMapping(layer), culture))) { Role = TypeRole.Note },
                ProofPicture(new ItemPicture.Live((print.Source, stack, target, layer), size => Previewed(room, print, target, stack, layer, size)),
                    label, PlannedMapping(layer)),
            ]) { Gap = Gap.Inner }.Grown();
        });

    private static IO<Unit> FocusPlan(DarkroomState room, DeliveryPlan plan, PlannedFile.Print print, Option<LayerKey> focus)
        => DarkroomState.Write(room.Document, view => view.OutputProof == room.View.OutputProof
            ? view with { OutputProof = Some<OutputProof>(new OutputProof.Planned(print.Destination) { Delivery = Some(plan.Key), Focus = focus }) } : view);

    private static string LayerTitle(OutputTarget target, EffectChain stack, LayerKey key, CultureInfo culture)
        => target.SupportsLayers ? key.Title(stack, culture) : DarkroomWords.Write(culture, "Files.Layer.Picture");

    private static IO<Rasm.UI.Media.ImageSource> Previewed(DarkroomState room, PlannedFile.Print print, OutputTarget target, EffectChain stack, LayerKey key,
        SKSizeI size, Option<DifferenceGain> difference = default)
        => PictureCache.Of(room.Document).KeptProxy(room.Document, print.Source, frame =>
            from output in IO.lift(frame.Print)
            from picture in SheetImage(target.Proof(output with { Time = output.Time || print.LegacyTime }, stack, key, difference), size, PlannedMapping(key))
            select picture);

    private static Option<DisplayMapping> PlannedMapping(LayerKey key) => key switch {
        LayerKey.InverseDepth => Some<DisplayMapping>(new DisplayMapping.Distance(Reciprocal: true)),
        LayerKey.Position => Some<DisplayMapping>(new DisplayMapping.Coordinates { UseAlpha = true }),
        LayerKey.Channel { Source: RenderChannel.Standard { Channel: var channel } } => channel switch {
            RenderWindow.StandardChannels.DistanceFromCamera => Some<DisplayMapping>(new DisplayMapping.Distance()),
            RenderWindow.StandardChannels.NormalXYZ => Some<DisplayMapping>(new DisplayMapping.Normal()),
            RenderWindow.StandardChannels.ObjectIds or RenderWindow.StandardChannels.MaterialIds => Some<DisplayMapping>(new DisplayMapping.Identifiers()),
            _ => Some<DisplayMapping>(new DisplayMapping.Color(None)),
        },
        LayerKey.Matte => Some<DisplayMapping>(new DisplayMapping.Color(None)),
        _ => None,
    };

    // --- [INSPECTION]

    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly FileExtension s_tif = FileExtension.Create(".tif");
    private static readonly FileExtension s_tiff = FileExtension.Create(".tiff");
    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();
    private static readonly ConditionalWeakTable<RhinoDoc, Inspector> s_inspectors = [];

    private sealed class Inspector {
        private readonly Lock _gate = new();
        private CancellationTokenSource? _active;

        internal CancellationTokenSource Start(CancellationToken token) {
            CancellationTokenSource next = CancellationTokenSource.CreateLinkedTokenSource(token);
            lock (_gate) {
                _active?.Cancel();
                _active = next;
            }
            return next;
        }

        internal void Finish(CancellationTokenSource finished) {
            lock (_gate) {
                _active = ReferenceEquals(_active, finished) ? null : _active;
                finished.Dispose();
            }
        }

        internal void Cancel() {
            lock (_gate) _active?.Cancel();
        }
    }

    private sealed record FileStamp(Option<(ulong VolumeId, ulong FileId)> Identity, long Length, DateTime Changed) {
        internal static IO<FileStamp> Read(FilePath path) => from identity in FilePublication.Identity(path, follow: true)
            from metadata in IO.lift(() => new FileInfo(path.To()))
            from result in IO.lift(() => new FileStamp(identity, metadata.Length, metadata.LastWriteTimeUtc))
            select result;

        internal IO<Unit> Check(FilePath path)
            => Read(path).Bind(current => IO.lift(Fault.Unless(current == this, DataReason.Contended, path)));

        internal IO<T> Held<T>(FilePath path, IO<T> read)
            => Check(path) >> read.Bind(value => Check(path).Map(_ => value));
    }

    internal static IO<Unit> Inspect(DarkroomState room, FilePath path)
        => Inspect(room.Document, path, None, background: false);

    private static IO<Unit> Open(DarkroomState room, FilePath path, Option<Guid> delivery)
        => Inspect(room.Document, path, delivery, background: true);

    private static IO<Unit> Inspect(RhinoDoc doc, FilePath path, Option<Guid> delivery, bool background)
        => from scope in IO.env
           from inspector in IO.lift(() => s_inspectors.GetOrCreateValue(doc))
           from cancellation in IO.lift(() => inspector.Start(scope.Token))
           let pending = new OutputProof.Reading(path, Guid.CreateVersion7()) { Delivery = delivery }
           let release = IO.lift(() => inspector.Finish(cancellation))
           from banner in DarkroomState.Write(doc, view => view with { OutputProof = Some<OutputProof>(pending) })
               .Catch(error => release >> IO.fail<Unit>(error)).As()
           let decode = (from started in Session.Detached(IO.liftVAsync(_ => ReadInspection(path).RunAsync(cancellation.Token)))
                         from result in IO.liftAsync(environment => started.WaitAsync(environment.Token))
                         from adopted in when(!cancellation.IsCancellationRequested, DarkroomState.Write(doc, view => view.OutputProof == Some<OutputProof>(pending)
                             ? view with { OutputProof = Some<OutputProof>(new OutputProof.Read(path, pending.Request, result) { Delivery = delivery }) } : view)).As()
                         select unit).Ensuring(release)
           from queued in background ? IO.lift(() => ignore(Session.StartAsync(decode, nameof(Inspect)))) : decode
           select unit;

    private static IO<OutputProof.Inspection> ReadInspection(FilePath path)
        => from stamp in FileStamp.Read(path)
           from metadata in ImageDecoding.Metadata(path.To())
           let camera = metadata.Fields.Find(nameof(CameraView)).Bind(text =>
               s_camera.Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text))).ToOption())
           let units = metadata.Fields.Find(nameof(Rhino.Render.RenderSettings.ImageUnitSystem)).Bind(static text =>
               Enum.TryParse(text, out UnitSystem held) ? Some(held) : None)
           from sheets in ReadSheets(path, metadata.Fields.ContainsKey(nameof(OutputExport.StMap)))
           from stable in stamp.Check(path)
           select new OutputProof.Inspection(camera, metadata.Density, units.IfNone(UnitSystem.Inches),
               sheets.Map(sheet => sheet with {
                   Image = stamp.Held(path, sheet.Image),
                   Components = sheet.Components.Map(component => (component.Name, stamp.Held(path, component.Image))).Strict(),
               }).Strict());

    internal static IO<Unit> CancelInspection(RhinoDoc doc)
        => IO.lift(() => {
            _ = s_inspectors.TryGetValue(doc, out Inspector? inspector);
            inspector?.Cancel();
        });

    internal static IO<Unit> Close(Func<Func<DarkroomView, DarkroomView>, IO<Unit>> write)
        => write(static view => view with { OutputProof = None });

    internal static IO<Unit> Back(Func<Func<DarkroomView, DarkroomView>, IO<Unit>> write)
        => write(static view => view with { OutputProof = view.OutputProof.Bind(static proof => proof switch {
            OutputProof.Planned { Focus.IsSome: true } plan => Some<OutputProof>(plan with { Focus = None }),
            OutputProof.Read { Focus.IsSome: true } opened => Some<OutputProof>(opened with { Focus = None }),
            _ => None,
        }) });

    private static Seq<Row<DarkroomState>> Reading(DarkroomState room, OutputProof.Read proof, CultureInfo culture)
        => proof.Result.Match(
            Succ: file => Header(room, proof.Path, string.Join(" · ",
                Seq(DarkroomWords.Write(culture, "Files.FromFolder", ("folder", proof.Path.Folder.To())))
                + file.Camera.Map(camera => PrintDescription(camera.Pixels.Width, camera.Pixels.Height, file.Density, file.PrintUnit, culture)).ToSeq()),
                file.Camera.Map(camera => Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Files.RestoreCamera"), held => ViewRows.Stand(held.Document, camera))), proof.Delivery)
                .Cons(proof.Focus.Bind(focus => file.Sheets.At(focus.Sheet).Map(sheet => Focused(room, proof, file, sheet, focus, culture)))
                    .Map(static row => Seq(row)).IfNone(() => Seq(
                        LayerMenu(culture, toSeq(Range(0, file.Sheets.Count)).Filter(index => !file.Sheets[index].Deep), index => file.Sheets[index].Label,
                            index => ChangeInspection(room.Document, proof, _ => Some(new OutputProof.Detail(index)))),
                        SheetList(proof, file, culture)))),
            Fail: error => Seq(Header(room, proof.Path, error.Message,
                Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Files.Retry"), held => Open(held, proof.Path, proof.Delivery)), proof.Delivery)));

    private static Row<DarkroomState> SheetList(OutputProof.Read proof, OutputProof.Inspection file, CultureInfo culture)
        => new Items<DarkroomState, int>(new Property<DarkroomState, Seq<int>>(new Key.Named(nameof(OutputProof.Inspection.Sheets)),
            nameof(OutputProof.Inspection.Sheets), _ => toSeq(Range(0, file.Sheets.Count)))) {
            Arrangement = ProofArrangement(file.Sheets.Count),
            Identity = Some<Func<int, Key>>(static index => new Key.Ordinal((uint)index)),
            Face = (room, index) => {
                OutputProof.Sheet sheet = file.Sheets[index];
                return new Item<int>(sheet.Label) {
                    Note = Some(SheetNote(sheet, culture)),
                    Picture = Conversions.Present<ItemPicture>(!sheet.Deep, new ItemPicture.Live((proof.Request, index), size => SheetImage(sheet.Image, size, sheet.Mapping))),
                    Actions = sheet.Deep ? [] : [Row.Run<int>(DarkroomWords.Write(culture, "Files.Proof.Inspect"), layer =>
                        ChangeInspection(room.Document, proof, _ => Some(new OutputProof.Detail(layer))))],
                };
            },
            Activated = Some<Func<DarkroomState, int, IO<Unit>>>((room, index) => file.Sheets[index].Deep ? unitIO
                : ChangeInspection(room.Document, proof, _ => Some(new OutputProof.Detail(index)))),
            Removable = false,
            Ordered = false,
        };

    private static Arrangement ProofArrangement(int layers)
        => layers > 8 ? ViewRows.Thumbnails(124f, 82f) with { Height = Sizing.Fill } : DarkroomInterface.Sheets;

    private static Row<DarkroomState> Focused(DarkroomState room, OutputProof.Read proof, OutputProof.Inspection file, OutputProof.Sheet sheet,
        OutputProof.Detail focus, CultureInfo culture)
        => Row.Show<DarkroomState>(nameof(OutputProof.Detail), _ => {
            IO<Unit> Change(Func<OutputProof.Detail, OutputProof.Detail> write)
                => ChangeInspection(room.Document, proof, live => live.Filter(detail => detail.Sheet == focus.Sheet).Map(write) || live);
            IO<Unit> Navigate(int index) => ChangeInspection(room.Document, proof, _ => Some(new OutputProof.Detail(index)));
            Option<int> before = SheetToward(file.Sheets, focus.Sheet, -1);
            Option<int> after = SheetToward(file.Sheets, focus.Sheet, 1);
            Option<IO<PixelFrame>> isolated = focus.Channel.Bind(channel => sheet.Components.Find(component => string.Equals(component.Name, channel, StringComparison.Ordinal))
                .Map(static component => component.Image));
            Option<DisplayMapping> mapping = isolated.IsSome ? focus.Channel.Map<DisplayMapping>(static channel => ComponentMapping(ChannelName(channel))) : sheet.Mapping;
            return new View.Flex(PhysicalAxis.Vertical, [
                LayerNavigation(culture, ChangeInspection(room.Document, proof, static _ => None), before.Map(Navigate), after.Map(Navigate)),
                new View.Text(sheet.Label) { Role = TypeRole.Heading, MaxLines = 2 },
                new View.Text(SheetNote(sheet, culture, mapping)) { Role = TypeRole.Note, MaxLines = 2 },
                .. sheet.Components.IsEmpty ? Seq<View>() : Seq(ViewRows.Setting(DarkroomWords.Write(culture, "Files.Proof.Channel"), focus.Channel,
                    Seq(Option<string>.None) + sheet.Components.Map(static component => Some(component.Name)),
                    channel => channel.IfNone(() => DarkroomWords.Write(culture, "Files.Proof.Grouped")),
                    channel => Change(detail => detail with { Channel = channel }))),
                .. isolated.IsNone && mapping.ForAll(static display => display is DisplayMapping.Color)
                    ? Seq(ViewRows.Setting(DarkroomWords.Write(culture, "Files.Proof.Exposure"), focus.Exposure, toSeq(Range(-6, 13)).Map(static stops => (float)stops),
                        stops => DarkroomWords.Write(culture, "Files.Proof.Stops", ("stops", stops.ToString("+0;-0;0", culture))),
                        stops => Change(detail => detail with { Exposure = stops }))) : [],
                ProofPicture(new ItemPicture.Live((proof.Request, focus), size => SheetImage(isolated.IfNone(sheet.Image), size, mapping, focus.Exposure)), sheet.Label, mapping),
            ]) { Gap = Gap.Inner }.Grown();
        });

    private static View LayerNavigation(CultureInfo culture, IO<Unit> all, Option<IO<Unit>> before, Option<IO<Unit>> after)
        => new View.Flex(PhysicalAxis.Horizontal, [
            ViewRows.Button(DarkroomWords.Write(culture, "Files.Proof.AllLayers"), all),
            ViewRows.Button(DarkroomWords.Write(culture, "Files.Proof.PreviousLayer"), before),
            ViewRows.Button(DarkroomWords.Write(culture, "Files.Proof.NextLayer"), after),
        ]) { Gap = Gap.Inner };

    private static Row<DarkroomState> LayerMenu<T>(CultureInfo culture, Seq<T> layers, Func<T, string> name, Func<T, IO<Unit>> choose) where T : notnull
        => Row.Show<DarkroomState>(nameof(OutputProof.Detail), _ => layers.IsEmpty ? new View.Layers()
            : ViewRows.Setting(DarkroomWords.Write(culture, "Files.Proof.Layer"), Option<T>.None, layers.Map(Some),
                layer => layer.Map(name).IfNone(() => DarkroomWords.Write(culture, "Files.Proof.AllLayers")),
                layer => layer.Map(choose).IfNone(unitIO)));

    private static View ProofPicture(ItemPicture.Live picture, string title, Option<DisplayMapping> mapping) {
        ImageRules rules = new() { Fit = ImageFit.Contain, Rendering = mapping.ForAll(static display => display is DisplayMapping.Color)
            ? ImageRendering.Auto : ImageRendering.CrispEdges };
        return new LivePicture(picture) {
            Rules = rules,
            Presentation = content => content.Drawn(source => new View.Image(source) { Rules = rules }.Grown()),
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = title },
        }.Grown();
    }

    private static Option<int> SheetToward(Seq<OutputProof.Sheet> sheets, int current, int increment)
        => toSeq(Enumerable.Range(1, sheets.Count - 1)).Map(distance => current + distance * increment)
            .Find(index => sheets.At(index).Exists(static sheet => !sheet.Deep));

    private static IO<Unit> ChangeInspection(RhinoDoc doc, OutputProof.Read expected, Func<Option<OutputProof.Detail>, Option<OutputProof.Detail>> update)
        => DarkroomState.Write(doc, view => view.OutputProof.Map<OutputProof>(current => current is OutputProof.Read live && live.Request == expected.Request
            ? live with { Focus = update(live.Focus) } : current).Map(proof => view with { OutputProof = Some(proof) }).IfNone(view));

    private static IO<Seq<OutputProof.Sheet>> ReadSheets(FilePath path, bool coordinates)
        => path.Extension switch {
            var format when format == Some(OutputTarget.Exr.Suffix) => ImageFile.ExrPlanes(path.To()).Bind(planes =>
                IO.lift(Fault.Unless(!planes.IsEmpty, ImagingReason.NoSamples, path)).Map(_ =>
                    planes.Map(plane => ExrSheet(path, plane, planes.Exists(other => other.Part != plane.Part), coordinates)).Strict())),
            var format when format == Some(s_tif) || format == Some(s_tiff) => ImageFile.Document.Sources(path).Map(layers => layers.IsEmpty
                ? Flat(path)
                : new OutputProof.Sheet(DarkroomWords.Write(LocalText.Culture, "Files.Layer.Composite"), ImageFile.Read(path.To())).Cons(layers.Bind(static source => {
                    string label = string.Join(" / ", source.Path);
                    return Seq(new OutputProof.Sheet(label, source.Pixels)) + source.Mask.Map(mask =>
                        new OutputProof.Sheet(DarkroomWords.Write(LocalText.Culture, "Files.Layer.Mask", ("layer", label)), mask,
                            Some<DisplayMapping>(new DisplayMapping.Scalar(ChannelSource.InputAlpha, Some(new LevelRange(0f, 1f)))))).ToSeq();
                })).Strict()),
            _ => IO.pure(Flat(path)),
        };

    private static OutputProof.Sheet ExrSheet(FilePath path, ExrPlane plane, bool multipart, bool coordinates) {
        CultureInfo culture = LocalText.Culture;
        Option<string> name = plane.Layer || plane.PartName;
        string label = string.Join(" / ", (Conversions.Present(multipart,
            DarkroomWords.Write(culture, "Files.Proof.Part", ("part", plane.Part + 1))).ToSeq()
            + plane.PartName.Filter(part => plane.Layer.Exists(layer => !string.Equals(part, layer, StringComparison.Ordinal))).ToSeq())
            .Add(name.IfNone(() => plane.Channels is [var only] ? only : DarkroomWords.Write(culture, "Files.Layer.Picture"))));
        Seq<string> components = plane.Channels.Map(ChannelName);
        string role = name.Map(ChannelName).IfNone(string.Empty);
        DisplayMapping mapping = (coordinates, role, components, plane.Content) switch {
            (true, _, _, _) => s_coordinates,
            (_, "INVERSEDEPTH", _, _) => new DisplayMapping.Distance(Reciprocal: true),
            (_, "DISTANCE" or "DEPTH" or "Z" or "ZDEPTH", _, _) or (_, _, ["Z" or "DEPTH"], _) => new DisplayMapping.Distance(),
            (_, "NORMAL" or "NORMALS" or "NORMALXYZ" or "NWORLD" or "NCAMERA", _, _) => new DisplayMapping.Normal(),
            (_, "POSITION" or "PWORLD" or "PCAMERA", _, _) or (_, _, ["X", "Y", "Z"], _) => new DisplayMapping.Coordinates(),
            (_, "INDEXOB" or "INDEXMA", _, _) => new DisplayMapping.Identifiers(),
            (_, "ALBEDO" or "DIFFCOL", _, _) => new DisplayMapping.Color(None) { Unstated = Some(s_linear) },
            (_, _, [var component], PixelContent.Values) => ComponentMapping(component),
            (_, _, _, PixelContent.Colors) => new DisplayMapping.Color(Some(ViewTransform.PbrNeutral)) { Unstated = Some(s_linear) },
            _ => new DisplayMapping.Coordinates(),
        };
        Option<string> single = components is [not "Y"] ? plane.Channels.Head : None;
        return new OutputProof.Sheet(label, ImageFile.ReadPlane(path.To(), plane, single), mapping) {
            Deep = plane.Deep,
            Extent = plane.DisplayExtent,
            Components = (plane.Channels.Count < 2 ? Seq<string>() : plane.Channels)
                .Map(channel => (channel, ImageFile.ReadPlane(path.To(), plane, Some(channel)))).Strict(),
        };
    }

    private static string ChannelName(string name) => name[(name.LastIndexOf('.') + 1)..].ToUpperInvariant();

    private static DisplayMapping ComponentMapping(string channel)
        => new DisplayMapping.Scalar(ChannelSource.InputRed, Conversions.Present(channel is "A" or "ALPHA", new LevelRange(0f, 1f)));

    private static string SheetNote(OutputProof.Sheet sheet, CultureInfo culture, Option<DisplayMapping> mapping = default)
        => string.Join(" · ", (sheet.Extent.Map(size => DarkroomWords.Write(culture, "Frame.Pixels", ("w", size.Width), ("h", size.Height))).ToSeq())
            .Add(sheet.Deep ? DarkroomWords.Write(culture, "Files.Proof.Deep") : MappingNote(mapping || sheet.Mapping, culture)));

    private static string MappingNote(Option<DisplayMapping> mapping, CultureInfo culture)
        => DarkroomWords.Write(culture, mapping.Map(static display => display switch {
            DisplayMapping.Distance { Reciprocal: true } => "Files.Proof.InverseDistance",
            DisplayMapping.Distance => "Files.Proof.Distance",
            DisplayMapping.Normal => "Files.Proof.Normal",
            DisplayMapping.Coordinates { Interval.IsSome: true } => "Files.Proof.Coordinates",
            DisplayMapping.Coordinates => "Files.Proof.Position",
            DisplayMapping.Identifiers => "Files.Proof.Identifiers",
            DisplayMapping.Scalar { Interval.IsSome: true } => "Files.Proof.Mask",
            DisplayMapping.Scalar => "Files.Proof.Scalar",
            DisplayMapping.Color { Formation.IsSome: true } => "Files.Proof.ToneMapped",
            DisplayMapping.Color => "Files.Proof.Display",
        }).IfNone("Files.Proof.Display"));

    private static Seq<OutputProof.Sheet> Flat(FilePath path) => Seq(new OutputProof.Sheet(DarkroomWords.Write(LocalText.Culture,
        "Files.Layer.AllInFile"), ImageDecoding.Read(path.To())));

    private static IO<Rasm.UI.Media.ImageSource> SheetImage(IO<PixelFrame> frame, SKSizeI size, Option<DisplayMapping> mapping = default, float exposure = 0f)
        => (from opened in frame
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            let display = mapping.IfNone(() => DisplayMapping.For(opened))
            let mode = display is DisplayMapping.Color color ? color with { Exposure = exposure } : display
            from pass in mode.Preview(opened, extent)
            from encoder in PassEncoder.Default
            from pixels in pass is PixelPass.Image { Source: Rasm.Imaging.Pixels.ImageSource.Frame direct } ? IO.pure(direct.Data) : encoder.ReadBack(pass)
            from lease in use(IO.lift(encoder.Textures.Leased(pixels)))
            from source in IO.lift(MetalImages.Backed(lease, s_srgb))
            select source).Bracket();

    private static string Bytes(long bytes) => DarkroomWords.FormatBytes(bytes, LocalText.Culture);

    private static string SizeText(long bytes, bool estimated)
        => estimated ? DarkroomWords.Write(LocalText.Culture, "Files.Estimated", ("size", Bytes(bytes))) : Bytes(bytes);

    private static Option<string> PrintDescription(PlannedFile.Print print)
        => print.Extent.Map(size => PrintDescription(size.Width, size.Height, print.PrintDensity, print.PrintUnit, LocalText.Culture));

    private static string PrintDescription(int width, int height, Option<double> density, UnitSystem unit, CultureInfo culture) {
        double scale = unit is UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits ? 0d : RhinoMath.UnitScale(UnitSystem.Inches, unit);
        return density.Filter(static dpi => dpi is > 0d and < double.PositiveInfinity).Filter(_ => scale is > 0d and < double.PositiveInfinity)
            .Map(dpi => DarkroomWords.Write(culture, "Frame.PrintTag", ("w", width), ("h", height),
                ("printW", (width * scale / dpi).ToString("0.0##", culture)), ("printH", (height * scale / dpi).ToString("0.0##", culture)),
                ("unit", Localization.UnitSystemName(unit, capitalize: false, singular: true, abbreviate: true)), ("dpi", dpi)))
            .IfNone(() => DarkroomWords.Write(culture, "Frame.Pixels", ("w", width), ("h", height)));
    }
}
