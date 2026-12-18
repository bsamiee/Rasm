using System.Runtime.CompilerServices;
using System.Text;
using Darkroom.Output;
using Darkroom.Queue;
using Metal;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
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
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rhino;
using SkiaSharp;
using SuperLinq;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class FileRows {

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

    public static Seq<Group<DarkroomState>> Groups => [new(Export, Marked)];

    internal static View Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form)
        => room.Deliverable.IsEmpty && !room.Queue.Output.ExportLut && !room.Queue.Output.ExportStMap
            ? ViewRows.Stage(layout, Heading(room, DarkroomWords.Write(LocalText.Culture, "Files.Empty")), [], [
                ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Choose"),
                    ViewRows.Page(room, DarkroomInterface.Views) >> DarkroomState.Write(room.Document, view =>
                        room.Prints.IsEmpty ? view : view with { Wall = new WallState.Morning(view.Wall.Seen) })),
            ])
            : Delivering(room, layout, form);

    private static View Heading(DarkroomState room, string waiting)
        => ViewRows.Heading(DarkroomWords.Write(LocalText.Culture, "Files.Title"),
            room.Delivery.Plan.Filter(static plan => !plan.Files.IsEmpty).Map(plan => DarkroomWords.Write(LocalText.Culture, "Files.Summary",
                ("count", plan.Files.Count), ("size", Bytes(plan.TotalBytes)))).IfNone(waiting),
            room.Delivery.Plan.Map<View>(plan => new View.Text(DarkroomWords.Write(LocalText.Culture, "Files.Free", ("size", Bytes(plan.FreeBytes)))) {
                Role = TypeRole.Note,
            }).ToSeq());

    private static View Delivering(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        OutputCapture files = room.Queue.Output;
        DeliveryReading delivery = room.Delivery;
        Option<DeliveryPlan> plan = delivery.Plan;
        Option<DeliveryPlan> finished = plan.Filter(delivery.AllWritten);
        bool busy = delivery.Active.IsSome;
        int selected = room.Deliverable.Count;
        bool missing = plan.Exists(static current => current.Files.IsEmpty);
        string folder = DarkroomWords.Write(LocalText.Culture, "Files.Folder");
        string destination = plan.Map(static current => current.Folder.To()).IfNone(files.Folder.ToValue);
        View heading = Heading(room, DarkroomWords.Write(LocalText.Culture, missing ? "Morning.Missing" : delivery.Failure.IsSome ? "Files.Unavailable" : "Files.Preparing"));

        View Clause<T>(string caption, T current, Seq<T> choices, Func<T, string> label, Func<OutputCapture, T, OutputCapture> write) where T : notnull
            => ViewRows.Setting(DarkroomWords.Write(LocalText.Culture, caption), current, busy ? [] : choices, label, value =>
                RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, caption),
                    queue => queue with { Output = write(queue.Output, value) })));

        Seq<View> layers = files.Primary switch {
            OutputTarget.Exr exr => [Clause("Files.Layers", exr.HasLayers, [false, true],
                static enabled => DarkroomWords.Write(LocalText.Culture, enabled ? "Files.Layers.DepthMattes" : "Files.Layers.PictureAlone"),
                (capture, enabled) => capture with {
                    Primary = enabled ? exr with { ExtraLayers = true } : exr with { ExtraLayers = false, Position = false, Reader = None },
                })],
            OutputTarget.Layered layered => [Clause("Files.Layers", layered.Mode, toSeq(LayeredMode.Items),
                static mode => DarkroomWords.Write(LocalText.Culture, mode.Map(
                    byEffect: "Files.Layers.ByEffect", byStage: "Files.Layers.ByStage", mattesOnly: "Files.Layers.MattesOnly")),
                (capture, mode) => capture with { Primary = layered with { Mode = mode } })],
            OutputTarget.Png or OutputTarget.Tiff or OutputTarget.Dng or OutputTarget.Jpeg or OutputTarget.GainMap or OutputTarget.Heic
                or OutputTarget.Bmp or OutputTarget.Targa => [],
        };
        View output = ViewRows.Section(DarkroomWords.Write(LocalText.Culture, "Files.Output"), [
            ViewRows.Line(DarkroomWords.Write(LocalText.Culture, "Files.Look"), ViewRows.Button(LookName(room), Some(ViewRows.Page(room, DarkroomInterface.Picture)))),
            Clause("Files.Format", files.Primary.Format(), OutputTarget.Offered, static target => target.Title(LocalText.Culture),
                static (capture, kind) => capture with { Primary = capture.Primary.Retyped(kind) }),
            Clause("Files.Depth", files.Primary.BitDepth, files.Primary.OfferedDepths,
                static depth => DarkroomWords.Write(LocalText.Culture, depth.Levels.IsSome ? "Files.Depth.Integer" : "Files.Depth.Float", ("bits", depth.Bits)),
                static (capture, depth) => capture with { Primary = capture.Primary.WithDepth(depth) }),
            .. layers,
            Clause("Files.Name", files.Naming, s_naming.Map(static preset => preset.Fields),
                static fields => s_naming.Find(preset => preset.Fields == fields).Map(preset => DarkroomWords.Write(LocalText.Culture, preset.Label))
                    .IfNone(() => DarkroomWords.FormatList(fields.Map(static field => field.Key), LocalText.Culture)),
                static (capture, fields) => capture with { Naming = fields }),
            Clause("Files.Existing", files.Overwrite, [false, true],
                static replace => DarkroomWords.Write(LocalText.Culture, replace ? "Files.Overwrite.Replace" : "Files.Overwrite.Keep"),
                static (capture, replace) => capture with { Overwrite = replace }),
            ViewRows.Setting(folder, Some(destination), busy ? [] : Some(destination).Cons(delivery.Recent.Map(static held => Some(held.To()))).Add(None),
                static path => path.Map(static held => Shown(new DirectoryInfo(held))).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Files.ChooseFolder")),
                next => next.Match(Some: path => Moved(room, path), None: () => Browse(room))),
        ]);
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
        Option<CameraView> camera = plan.Bind(static held => held.Camera) || room.Picture.LiveCamera;
        Seq<string> excluded = room.Picture.LutOmitted.Map(static effect => effect.Kind.Name).Distinct().Strict();
        Fin<EffectChain> included = EffectChain.Validated(toSeq(room.Stack.Effects.AsEnumerable().Except(room.Picture.LutOmitted)));
        Option<FilePath> Planned(bool lut)
            => plan.Bind(held => held.Files.Choose(file => file switch {
                PlannedFile.Auxiliary { Export: OutputExport.Lut } auxiliary when lut => Some(auxiliary.Destination),
                PlannedFile.Auxiliary { Export: OutputExport.StMap } auxiliary when !lut => Some(auxiliary.Destination),
                PlannedFile.Auxiliary or PlannedFile.Print => None,
            }).Head);
        View include = ViewRows.Section(includeTitle, [
            new CollectionView<Bound<bool>>(new Bound<Seq<Bound<bool>>>(new Key.Named(nameof(OutputExport)), includeTitle, Some(options),
                edit => edit.Phase == EditPhase.Commit
                    ? IO.lift(edit.Change(options)).Bind(next => next.Filter(option => !options.Exists(held => held.Key == option.Key && held.Value == option.Value))
                        .MapM(static option => option.Write(EditPhase.Commit, option.Value.Exists(static on => on))).Map(static _ => unit))
                    : unitIO) { Settable = !busy }, option => {
                bool lut = option.Key == table.Key;
                Option<FilePath> path = Planned(lut);
                Option<Error> failure = path.Bind(delivery.Refused.Find);
                bool writing = path.IsSome && delivery.Writing == path;
                Option<string> status = writing ? Some(DarkroomWords.Write(LocalText.Culture, "Files.Active"))
                    : Conversions.Present(path.Exists(delivery.Written.ContainsKey), DarkroomWords.Write(LocalText.Culture, "Files.Written"));
                string detail = !lut ? DarkroomWords.Write(LocalText.Culture, "Files.Coordinates")
                    : excluded.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Files.LutAll") : DarkroomWords.LutOmitted(excluded, LocalText.Culture);
                return new Item<Bound<bool>>(option.Name) {
                    Picture = Some<ItemPicture>(new ItemPicture.Live((option.Key, room.Picture.SourceId, room.Picture.Revision, room.Stack, camera), size => lut
                        ? RenderPicture.Frame(PictureCache.Of(room.Document), room, included, None, size)
                        : SheetImage(from view in IO.lift(camera.ToFin(Fault.Of(DarkroomReason.Missing, nameof(CameraView))))
                                     from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                                     from pixels in OutputExport.Coordinates(view, room.Stack, extent)
                                     select pixels, size))),
                    Omitted = !option.Value.Exists(static on => on),
                    On = Some(s_included with { Name = option.Name }),
                    Reading = Some(lut ? LutFormat.Cube.Extension : s_exr.To()),
                    Note = Some(failure.Map(static error => error.Message).IfNone(() => string.Join(" · ", status.ToSeq().Add(detail)))),
                    Progress = failure.Map<Progress>(static error => new Progress.Failed(error)),
                    Actions = failure.Map(_ => Refolder<Bound<bool>>(room)).ToSeq(),
                };
            }, static option => option.Key) {
                Arrangement = ViewRows.Thumbnails(54f, 36f),
                Chosen = Some(new Bound<Selection>(new Key.Named(nameof(DeliveryReading.Writing)), includeTitle,
                    Some<Selection>(new Selection.One(options.Find(option => Planned(option.Key == table.Key).Exists(path => delivery.Writing == Some(path)))
                        .Map(static option => option.Key))), static _ => unitIO)),
                Ordered = false, Removable = false, Pictures = form.Pictures,
                Activated = Conversions.Present<Func<Bound<bool>, IO<Unit>>>(!busy, static option => option.Write(EditPhase.Commit, !option.Value.Exists(static on => on))),
            },
        ]);
        int written = plan.Map(current => current.Files.Count(file => delivery.Written.ContainsKey(file.Destination))).IfNone(0);
        Option<View> progress = plan.Map<View>(current => new View.Text(finished.IsSome ? DarkroomWords.Write(LocalText.Culture, "Files.Written")
            : busy || written > 0 ? DarkroomWords.Write(LocalText.Culture, "Files.Progress", ("done", written), ("total", current.Files.Count))
            : selected.ToString(LocalText.Culture)) { Role = TypeRole.Note });
        View rows = ViewRows.Section(DarkroomWords.Write(LocalText.Culture, "Files.Prints"), [
            .. plan.Filter(static current => !current.Files.IsEmpty).Map(current => Listed(room, current, form)).ToSeq(),
            .. delivery.Failure.Filter(_ => delivery.Refused.IsEmpty).Map(error => ViewRows.Line(error.Message,
                ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.ChangeFolder"), Some(Browse(room))))).ToSeq(),
        ], progress);
        string verb = (delivery.Failure.IsSome, selected) switch {
            (true, _) => DarkroomWords.Write(LocalText.Culture, "Files.Retry"),
            (_, 0) => DarkroomWords.Write(LocalText.Culture, "Files.Deliver"),
            _ => DarkroomWords.Write(LocalText.Culture, "Morning.Deliver", ("count", selected)),
        };
        View button = delivery.Active.Map<View>(active => ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Writing",
            ("current", int.Min(active.Total, active.Done + 1)), ("total", active.Total)), None))
            .IfNone(() => plan.IsNone || missing
                ? ViewRows.Button(DarkroomWords.Write(LocalText.Culture, "Files.Retry"), DeliveryReading.Refresh(room.Document))
                : Form.Button(finished.IsSome ? Reveal : Deliver with { Name = verb }, form.State));
        return ViewRows.Stage(layout, heading, [output, rows, include], [button]);
    }

    private static IO<Unit> Browse(DarkroomState room)
        => new ValueDialog<FilePath>(LocalText.Of(DarkroomWords.Write(LocalText.Culture, "Files.Folder")), ValueKind.File(new FileRules(FileChoice.Folder)))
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

    private static DarkroomState Changed(DarkroomState room, OutputCapture files) => room with { Queue = room.Queue with { Output = files } };

    private static string LookName(DarkroomState room) => room.Now.LookName(room.Looks, room.ActiveLook, room.Stack).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Files.Lut.Default"));

    // --- [DELIVERY]

    public static Command<DarkroomState> Deliver { get; } = Row.Run<DarkroomState>(nameof(Deliver), static room =>
        room.Delivery.Plan.Filter(plan => room.Delivery.Active.IsNone && !plan.Files.IsEmpty && !room.Delivery.AllWritten(plan))
            .ToFin(room.Delivery.Failure.IfNone(Fault.Of(DarkroomReason.Missing, nameof(DeliveryPlan))))
            .Map(plan => DeliveryReading.Deliver(room.Document, plan))) with {
        Emphasis = Emphasis.Primary,
        Shown = static room => room.Delivery.Active.IsNone && room.Delivery.Plan.Exists(plan => !plan.Files.IsEmpty && !room.Delivery.AllWritten(plan)),
    };

    public static Command<DarkroomState> Reveal { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"), static room =>
        room.Delivery.Plan.Filter(room.Delivery.AllWritten).ToFin(Fault.Of(DarkroomReason.Missing, nameof(DeliveryPlan)))
            .Map(plan => FileViewer.Reveal(plan.Files.Map(static file => file.Destination))));

    public static Command<DarkroomState> Marked { get; } = Deliver with { Name = DarkroomWords.Write(LocalText.Culture, "Morning.DeliverTitle"), Emphasis = Emphasis.Standard };

    public static Command<DarkroomState> Export { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.Export"), static room =>
        from answer in DarkroomPanel.Asked(room.Document, new Question<OutputExport>(DarkroomWords.Write(LocalText.Culture, "Files.Export"),
            new OutputExport.Lut(new EffectLut()), Group.Derived<OutputExport>()) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Files.Export")) })
        from ran in answer.Traverse(export => export.Run(room.Document)).As()
        select unit);

    private static CollectionView<PlannedFile> Listed(DarkroomState room, DeliveryPlan plan, Form<DarkroomState> form) {
        DeliveryReading delivery = room.Delivery;
        HashMap<Guid, QueuedRender> entries = toHashMap(room.Queue.Entries.Map(static entry => (entry.Id, entry)));
        Seq<Seq<PlannedFile>> groups = toSeq(plan.Files.Filter(static file => file.Entry.IsSome).GroupBy(static file => (file.Entry, file.Target)))
            .Map(static group => toSeq(group).Strict()).Strict();
        Seq<PlannedFile> rows = groups.Choose(static group => group.Head).Strict();
        HashMap<FilePath, Seq<PlannedFile>> series = toHashMap(groups.Choose(static group => group.Head.Map(first => (first.Destination, group))));
        Key key = new Key.Named(nameof(DeliveryPlan.Files));
        string label = DarkroomWords.Write(LocalText.Culture, "Files.Prints");
        return new CollectionView<PlannedFile>(new Bound<Seq<PlannedFile>>(key, label, Some(rows), static _ => unitIO), first => {
            Seq<PlannedFile> files = series.Find(first.Destination).IfNone([first]);
            Seq<PlannedFile> written = files.Filter(file => delivery.Written.ContainsKey(file.Destination)).Strict();
            Option<Error> failure = files.Choose(file => delivery.Refused.Find(file.Destination)).Head;
            bool writing = files.Exists(file => delivery.Writing == Some(file.Destination));
            int layers = (from id in first.Entry
                          from target in first.Target.Bind(index => plan.Capture.Targets.At(index))
                          from stack in plan.Grades.Find(id)
                          select target.Layers(stack).Count(layer => !target.Omissions.Contains(layer))).IfNone(0);
            string size = files.Count is 1 ? Bytes(delivery.Written.Find(first.Destination).IfNone(first.EstimatedBytes))
                : DarkroomWords.Write(LocalText.Culture, "Files.SeriesSize", ("count", files.Count), ("each", Bytes(first.EstimatedBytes)));
            Option<string> status = writing ? Some(DarkroomWords.Write(LocalText.Culture, "Files.Active"))
                : Conversions.Present(written.Count == files.Count, DarkroomWords.Write(LocalText.Culture, "Files.Written"));
            string detail = failure.Map(static error => error.Message).IfNone(() => string.Join(" · ",
                status.ToSeq().Add(size) + Conversions.Present(layers > 1, DarkroomWords.Write(LocalText.Culture, "Files.LayerCount", ("count", layers))).ToSeq()));
            return new Item<PlannedFile>(first.DisplayName) {
                Picture = first.Entry.Bind(entries.Find).Map<ItemPicture>(entry => ViewRows.Picture(room, entry)),
                Note = Some(detail),
                Progress = failure.Map<Progress>(static error => new Progress.Failed(error))
                    || Conversions.Present<Progress>(writing, new Progress.Running(Some((Done: (long)written.Count, Total: (long)files.Count)))),
                Actions = failure.Map(_ => Refolder<PlannedFile>(room)).ToSeq() + written.Filter(file => Inspectable(room, file))
                    .Map(file => (Command<PlannedFile>)Row.Run<PlannedFile>(files.Count > 1 ? file.DisplayName : DarkroomWords.Write(LocalText.Culture, "Files.Open"),
                        _ => Inspect(room, file.Destination))),
            };
        }, static file => FileKey(file.Destination)) {
            Arrangement = ViewRows.Thumbnails(54f, 36f),
            Hover = form.State.Hovered,
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Chosen = Some(new Bound<Selection>(key, label, Some<Selection>(new Selection.One(room.View.Inspecting.Map(FileKey))),
                edit => edit.Phase == EditPhase.Commit
                    ? IO.lift(edit.Change(new Selection.One(room.View.Inspecting.Map(FileKey)))).Bind(next => next.Lead
                        .Bind(chosen => rows.Find(file => FileKey(file.Destination) == chosen)).Bind(first => series.Find(first.Destination))
                        .Bind(files => files.Find(file => Inspectable(room, file))).Map(file => Inspect(room, file.Destination)).IfNone(unitIO))
                    : unitIO) { Settable = true }),
        };
    }

    private static Key FileKey(FilePath path) => new Key.Named(path.To());

    private static bool Inspectable(DarkroomState room, PlannedFile file) => room.Delivery.Written.ContainsKey(file.Destination) && file is not PlannedFile.Auxiliary { Export: OutputExport.Lut };

    // --- [SHEETS]

    private static Group<DarkroomState> Sheets { get; } = new(
        Row.Show<DarkroomState>("Files.WhatOneFileHolds", SheetTitle),
        new Items<DarkroomState, LayerKey>(new Property<DarkroomState, Seq<LayerKey>>(new Key.Named(nameof(OutputTarget.Layers)), nameof(OutputTarget.Layers),
            static room => PlannedLayers(room))) {
            Arrangement = DarkroomInterface.Sheets,
            Shown = static room => room.View.Inspecting.IsNone,
            Face = PlannedSheet,
            Selected = Some<Field<DarkroomState>>(new Field<DarkroomState, Option<Key>>(
                new Property<DarkroomState, Option<Key>>(new Key.Named(nameof(OutputTarget.Omissions)), nameof(OutputTarget.Omissions), static _ => Some(Option<Key>.None)) {
                    Write = Some<Func<DarkroomState, Option<Key>, Fin<DarkroomState>>>(static (room, key) =>
                        PlannedLayers(room).Find(layer => key == Some(LayerIdentity(layer))).Match(
                            Some: layer => Toggled(room, layer),
                            None: () => room)),
                })),
            Identity = Some(LayerIdentity),
            Removable = false,
            Ordered = false,
        },
        new Items<DarkroomState, string>(new Property<DarkroomState, Seq<string>>(new Key.Named(nameof(Inspect)), nameof(Inspect),
            static room => Opened(room).Map(static opened => opened.Sheets.Map(static sheet => sheet.Label)))) {
            Arrangement = DarkroomInterface.Sheets,
            Shown = static room => room.View.Inspecting.IsSome,
            Face = OpenedSheet,
            Activated = Some<Func<DarkroomState, string, IO<Unit>>>(static (room, _) => room.View.Inspecting.Map(path => Inspect(room, path)).IfNone(unitIO)),
            Removable = false,
            Ordered = false,
        });

    public static Group<DarkroomState> Exploded { get; } = new() {
        Content = static (state, _, _, _) => {
            Option<PlannedFile.Print> hovered = from key in state.Hovered
                                                from room in state.Targets.Head
                                                from plan in room.Delivery.Plan
                                                from file in plan.Files.Find(item => key == FileKey(item.Destination))
                                                from print in file switch {
                                                    PlannedFile.Print held => Some(held),
                                                    PlannedFile.Auxiliary => Option<PlannedFile.Print>.None,
                                                }
                                                select print;
            return hovered.Match(
                Some: print => Sheets.Under<DarkroomState>(room => room.Queue.Output.Targets.At(print.Index).Map(target => room with {
                    Queue = room.Queue with { Output = room.Queue.Output with { Primary = target } },
                    View = room.View with { Entry = Some(print.View), Moment = print.Moment.To() },
                }), (room, next) => {
                    Seq<OutputTarget> targets = room.Queue.Output.Targets.Map((target, index) => index == print.Index ? next.Queue.Output.Primary : target);
                    return Changed(room, room.Queue.Output with { Targets = targets });
                }).Rows,
                None: static () => Sheets.Rows);
        },
    };

    private static View SheetTitle(DarkroomState room)
        => room.View.Inspecting.Match<View>(
            Some: path => new View.Flex(PhysicalAxis.Vertical,
                Seq<View>(new View.Text(Path.GetFileName(path.To())) { Role = TypeRole.Title },
                    new View.Text(DarkroomWords.Write(LocalText.Culture, "Files.FromFolder", ("folder", path.Folder.To()))) { Role = TypeRole.Note })
                + Opened(room).Bind(static file => file.Camera)
                    .Map(static _ => (View)new View.Text(DarkroomWords.Write(LocalText.Culture, "Files.OverCamera")) { Role = TypeRole.Note }).ToSeq()) { Gap = Gap.Inner },
            None: () => new View.Flex(PhysicalAxis.Vertical, new View.Text(room.Now.Label) { Role = TypeRole.Title },
                new View.Text(DarkroomWords.Write(LocalText.Culture, room.Queue.Output.Primary.SupportsLayers ? "Files.WhatOneFileHolds" : "Files.OnePictureAlone")) {
                    Role = TypeRole.Note,
                }) { Gap = Gap.Inner });

    private static Seq<LayerKey> PlannedLayers(DarkroomState room) => room.Queue.Output.Primary.Layers(room.EffectiveStack, room.Picture.Frame.Map(static frame => frame.Channels));

    private static Key LayerIdentity(LayerKey key) => new Key.Named(key.ToString());

    private static Fin<DarkroomState> Toggled(DarkroomState room, LayerKey layer) {
        OutputTarget target = room.Queue.Output.Primary.ToggledLayer(layer);
        return Fault.Unless(PlannedLayers(room).Exists(key => !target.Omissions.Contains(key)), DarkroomReason.Missing, nameof(OutputTarget.Layers))
            .Map(_ => Changed(room, room.Queue.Output with { Primary = target }));
    }

    private static Item<LayerKey> PlannedSheet(DarkroomState room, LayerKey key) {
        OutputTarget target = room.Queue.Output.Primary;
        EffectChain stack = room.EffectiveStack;
        bool omitted = target.Omissions.Contains(key);
        string label = target.SupportsLayers ? key.Title(stack, LocalText.Culture) : DarkroomWords.Write(LocalText.Culture, "Files.Layer.AllInFile");
        return new Item<LayerKey>(label) {
            Omitted = omitted,
            Note = key switch {
                LayerKey.Matte => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.MatteEach")),
                LayerKey.Raw => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.AsRendered")),
                LayerKey.Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera } } =>
                    Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.InMeters")),
                LayerKey.Beauty when target.SupportsLayers => Some(DarkroomWords.Write(LocalText.Culture, "Files.Layer.AsLeaves")),
                LayerKey.Beauty or LayerKey.Effect or LayerKey.Stage or LayerKey.Channel => None,
            },
            Picture = room.View.Entry.Filter(id => id != room.Picture.SourceId).Map<ItemPicture>(id =>
                new ItemPicture.Live((id, room.View.Moment, stack, target, key, room.Run.TakeOf(id)), size =>
                    PictureCache.Of(room.Document).KeptProxy(room.Document, id, room.View.Moment, saved =>
                        IO.lift(saved.ToFin(Fault.Of(DarkroomReason.Missing, id))).Bind(frame => Previewed(
                            room with { Picture = room.Picture with { Frame = Some(frame), SourceId = id } }, frame, stack, key, size)))))
                || room.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live(
                    (frame, stack, target, key), size => Previewed(room, frame, stack, key, size))),
            Actions = target.SupportsLayers ? [Row.Run<LayerKey>(
                DarkroomWords.Write(LocalText.Culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", label)),
                layer => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
                    DarkroomWords.Write(LocalText.Culture, omitted ? "Undo.Files.IncludeLayer" : "Undo.Files.OmitLayer", ("layer", label)),
                    queue => Toggled(room with { Queue = queue }, layer).Map(static changed => changed.Queue))))] : [],
        };
    }

    private static IO<Rasm.UI.Media.ImageSource> Previewed(DarkroomState room, GradedFrame frame, EffectChain stack, LayerKey key, SKSizeI size)
        => key switch {
            LayerKey.Effect { Id: var id } => from effect in IO.lift(stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id)))
                                              from shown in DarkroomPanel.Interface.Show(room.Document)
                                              from mount in shown.Session.Mounted
                                              from film in RenderPicture.Film(PictureCache.Of(room.Document), room with { Stack = stack }, effect,
                                                  new DifferenceGain.Fixed(4f), !mount.Theme.Dark, size)
                                              select film.Image,
            LayerKey.Channel { Source: var channel } => Channel(frame, channel, size),
            LayerKey.Matte { Kind.Channel: var channel } => Channel(frame, new RenderChannel.Standard(channel), size),
            LayerKey.Raw => RenderPicture.Frame(PictureCache.Of(room.Document), room, EffectChain.Empty, None, size),
            LayerKey.Stage { Value: var stage } => RenderPicture.Frame(PictureCache.Of(room.Document), room, stack.Through(stage), None, size),
            LayerKey.Beauty => RenderPicture.Frame(PictureCache.Of(room.Document), room, stack, None, size),
        };

    private static IO<Rasm.UI.Media.ImageSource> Channel(GradedFrame frame, RenderChannel channel, SKSizeI size)
        => (from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            from pixels in use(frame.Shown(channel, extent))
            from image in IO.lift(MetalImages.Backed(pixels, s_srgb))
            select image).Bracket();

    // --- [INSPECTION]

    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly FileExtension s_exr = FileExtension.Create(".exr");
    private static readonly FileExtension s_tif = FileExtension.Create(".tif");
    private static readonly FileExtension s_tiff = FileExtension.Create(".tiff");
    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();
    private sealed record Inspection(FilePath Path, Option<CameraView> Camera, Seq<(string Label, IO<PixelFrame> Image)> Sheets);

    internal static IO<Unit> Inspect(DarkroomState room, FilePath path)
        => room.View.Inspecting == Some(path)
               ? Close(room.Document, change => DarkroomState.Write(room.Document, change))
               : IO.lift(() => ignore(Session.StartAsync(Opened(room.Document, path).Bracket(), nameof(Inspect))));

    private static IO<Unit> Opened(RhinoDoc doc, FilePath path)
        => from metadata in ImageDecoding.Metadata(path.To())
           from camera in IO.lift(metadata.Fields.Find(nameof(CameraView)).Traverse(text =>
               s_camera.Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As())
           from sheets in ReadSheets(path)
           from moved in camera.Traverse(view => ViewRows.Stand(doc, view)).As()
           from stored in Slot(doc).SwapIO(_ => Some(new Inspection(path, camera, sheets)))
           from opened in DarkroomState.Write(doc, view => view with { Inspecting = Some(path) })
           select unit;

    internal static IO<Unit> Close(RhinoDoc doc, Func<Func<DarkroomView, DarkroomView>, IO<Unit>> write)
        => write(static view => view with { Inspecting = None }) >> Slot(doc).SwapIO(static _ => None).Map(unit);

    private static IO<Seq<(string Label, IO<PixelFrame> Image)>> ReadSheets(FilePath path)
        => path.Extension switch {
            var format when format == Some(s_exr) => ImageFile.Layers(path.To()).Map(names => names.IsEmpty
                ? Flat(path) : names.Map(name => (name, ImageFile.Read(path.To(), Some(name)))).Strict()),
            var format when format == Some(s_tif) || format == Some(s_tiff) => ReadDocument(path)
                | @catch(static error => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<ImagingReason> fault && fault.Reason == Some(ImagingReason.Missing))).As().IsEmpty,
                    _ => IO.pure(Flat(path))),
            _ => IO.pure(Flat(path)),
        };

    private static Seq<(string Label, IO<PixelFrame> Image)> Flat(FilePath path) => Seq((DarkroomWords.Write(LocalText.Culture, "Files.Layer.AllInFile"), ImageDecoding.Read(path.To())));

    private static IO<Seq<(string Label, IO<PixelFrame> Image)>> ReadDocument(FilePath path)
        => from file in ImageFile.Document.Read(path.To())
           from sheets in file.Layers.MapM(layer => Reduced(Leading(layer).IfNone(file.Merged), new SKSizeI(940, 640)).Map(pixels => (Label: layer.Name, Image: IO.pure(pixels))))
           select sheets.Strict();

    private static Option<PixelFrame> Leading(DocumentLayer layer)
        => layer switch {
            DocumentLayer.Raster raster => Some(raster.Frame),
            DocumentLayer.Folder folder => folder.Children.Choose(Leading).Head,
        };

    private static IO<PixelFrame> Reduced(PixelFrame frame, SKSizeI size)
        => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let fitted = frame.Extent.Fitted(extent)
           let source = PixelPass.Of(frame)
           let encoded = frame.Content.Encoding.Map(encoding => (PixelPass)new PixelPass.Point(source, encoding.To(ColorEncoding.Srgb))).IfNone(source)
           from pixels in PassEncoder.Rendered(new PixelPass.Filtered(encoded, new ImageFilter.Scale(fitted, Sampling.Lanczos)), fitted)
           select pixels;

    private static IO<Rasm.UI.Media.ImageSource> SheetImage(IO<PixelFrame> frame, SKSizeI size)
        => (from opened in frame
            from pixels in Reduced(opened, size)
            from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
            from encoder in PassEncoder.For(device)
            from lease in use(IO.lift(encoder.Textures.Leased(pixels)))
            from source in IO.lift(MetalImages.Backed(lease, s_srgb))
            select source).Bracket();

    private static Item<string> OpenedSheet(DarkroomState room, string label)
        => Opened(room).Bind(opened => opened.Sheets.Find(sheet => StringComparer.Ordinal.Equals(sheet.Label, label))
            .Map(sheet => new Item<string>(sheet.Label) {
                Picture = Some<ItemPicture>(new ItemPicture.Live((opened.Path, sheet.Label, sheet.Image), size => SheetImage(sheet.Image, size))),
            })).IfNone(() => new Item<string>(label));

    private static Option<Inspection> Opened(DarkroomState room) => Slot(room.Document).Value.Filter(opened => room.View.Inspecting == Some(opened.Path));

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<Inspection>>> s_inspections = [];

    private static Atom<Option<Inspection>> Slot(RhinoDoc doc) => s_inspections.GetValue(doc, static _ => Atom(Option<Inspection>.None));

    private static string Bytes(long bytes) => DarkroomWords.FormatBytes(bytes, LocalText.Culture);
}
