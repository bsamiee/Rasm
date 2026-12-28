using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Darkroom.Output.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FileProgress<T>(DeliveryReading delivery, Seq<T> files) where T : PlannedFile {
    internal Seq<T> Written { get; } = files.Filter(static file => file.Receipt.IsSome).Strict();
    internal Option<(FilePath Path, Error Error)> Failure { get; } = files.Choose(file =>
        delivery.Refused.Find(file.Destination).Map(error => (file.Destination, error))).Head;
    internal bool Writing { get; } = files.Exists(file => delivery.Writing == Some(file.Destination));
    internal bool Finished => !files.IsEmpty && Written.Count == files.Count;
    internal int Count => files.Count;
    internal string CountReading => Wording.Write(LocalText.Culture, "Files.Progress", ("done", Written.Count), ("total", Count));

    internal Option<string> Reading => (Writing, Finished, Written.Count) switch {
        (true, _, _) => Wording.Write(LocalText.Culture, "Files.Active"),
        (_, true, _) => Wording.Write(LocalText.Culture, "Files.Written"),
        (_, _, 0) => None,
        _ => CountReading,
    };

    internal Option<Progress> Indicator(Option<Error> failure)
        => failure.Map<Progress>(static error => new Progress.Failed(error))
            || Conversions.Present<Progress>(Writing, new Progress.Running(Some((Done: (long)Written.Count, Total: (long)files.Count))));

    internal Seq<Command<TItem>> Actions<TItem>(Workspace workspace, DeliveryPlan plan, Option<Error> failure, Option<T> selected = default) where TItem : notnull
        => failure.Bind(error => FileRows.Recovery<TItem>(workspace, error)).ToSeq()
            + (selected || Written.Head).Filter(static file => file.Receipt.IsSome
                && file.Identity is not FileIdentity.Companion { Export: OutputExport.Lut }).Map(file => (Command<TItem>)Row.Run<TItem>(
                Wording.Write(LocalText.Culture, "Files.Open"), _ => OutputProof.Open(workspace, plan, file))).ToSeq()
            + Conversions.Present<Command<TItem>>(!Written.IsEmpty, Row.Run<TItem>(Wording.Write(LocalText.Culture, "Files.ShowInFinder"),
                _ => FileViewer.Reveal(Written.Map(static file => file.Destination)))).ToSeq();

    internal DeliverySize Size => DeliverySize.Of(files);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FileRows {
    private static readonly Seq<(Seq<NameField> Fields, string Label)> s_naming = [
        ([NameField.View, NameField.Look], "Files.Naming.ViewLook"),
        ([NameField.Project, NameField.View, NameField.Look], "Files.Naming.ProjectViewLook"),
        ([NameField.View, NameField.Date], "Files.Naming.ViewDate"),
        ([NameField.View], "Files.Naming.ViewAlone"),
    ];

    public static Seq<Group<Workspace>> Groups => [new(OpenFile, Export, Marked)];

    private static View Heading(Workspace workspace, string waiting)
        => new Heading(Wording.Write(LocalText.Culture, "Files.Title")) {
            Summary = workspace.Delivery.Plan.Filter(static plan => !plan.Files.IsEmpty).Map(plan => Wording.Write(LocalText.Culture, "Files.Summary",
                ("count", plan.Files.Count), ("size", SizeText(plan.Size)))).IfNone(waiting),
            Actions = workspace.Delivery.Plan.Map<View>(plan => PanelLayout.Note(Wording.Write(LocalText.Culture, "Files.Free", ("size", Bytes(plan.FreeBytes))))).ToSeq(),
        };

    internal static View Body(Workspace workspace, (PhysicalAxis Axis, float Height) layout, Form<Workspace> form) {
        OutputCapture files = workspace.Delivery.Active.Bind(_ => workspace.Delivery.Plan).Map(static plan => plan.Capture).IfNone(workspace.Queue.Output);
        DeliveryReading delivery = workspace.Delivery;
        Option<DeliveryPlan> plan = delivery.Plan;
        bool busy = delivery.Active.IsSome;
        int selected = workspace.Deliverable.Count;
        bool empty = selected is 0 && !files.ExportLut && !files.ExportStMap;
        bool missing = plan.Exists(static current => current.Files.IsEmpty);
        View heading = Heading(workspace, Wording.Write(LocalText.Culture, empty ? "Files.Empty" : missing ? "Files.NoApplicable"
            : delivery.Failure.IsSome ? "Files.Unavailable" : "Files.Preparing"));

        View Clause<T>(string caption, T current, Seq<T> choices, Func<T, string> label, Func<OutputCapture, T, OutputCapture> write) where T : notnull
            => PanelLayout.Setting(Wording.Write(LocalText.Culture, caption), current, busy ? [] : choices, label, value =>
                Change(workspace, caption, capture => write(capture, value)));

        View output = PanelLayout.Section(Wording.Write(LocalText.Culture, "Files.Output"), [
            PanelLayout.Line(Wording.Write(LocalText.Culture, "Files.Look"), PanelLayout.Button(LookName(workspace), FinishingPanel.Page(workspace, PanelInterface.Picture))),
            .. files.Targets.Map((target, index) => Format(workspace, target, index, busy, form.State)),
            Clause("Files.Name", files.Naming, s_naming.Map(static preset => preset.Fields),
                static fields => s_naming.Find(preset => preset.Fields == fields).Map(preset => Wording.Write(LocalText.Culture, preset.Label))
                    .IfNone(() => Wording.FormatList(fields.Map(static field => field.Key), LocalText.Culture)),
                static (capture, fields) => capture with { Naming = fields }),
            Clause("Files.Existing", files.Overwrite, [false, true],
                static replace => Wording.Write(LocalText.Culture, replace ? "Files.Overwrite.Replace" : "Files.Overwrite.Keep"),
                static (capture, replace) => capture with { Overwrite = replace }),
            PanelLayout.Setting(Wording.Write(LocalText.Culture, "Files.Folder"), Some(files.Folder), busy ? [] : delivery.Recent.Map(static held => Some<OutputFolder>(new OutputFolder.Absolute(held)))
                    .Add(Some<OutputFolder>(new OutputFolder.BesideDocument([]))).Add(None),
                option => option.Match(Some: path => path switch {
                    OutputFolder.Absolute absolute => Shown(new DirectoryInfo(absolute.Folder.To())),
                    OutputFolder.BesideDocument { Segments.IsEmpty: true } => Wording.Write(LocalText.Culture, "Files.BesideModel"),
                    OutputFolder.BesideDocument beside => Wording.Write(LocalText.Culture, "Files.ModelSubfolder",
                        ("folder", Path.Join([.. beside.Segments.Map(static segment => segment.To())]))),
                }, None: static () => Wording.Write(LocalText.Culture, "Files.ChooseFolder")),
                next => next.Match(Some: path => Change(workspace, "Files.Folder", capture => capture with { Folder = path }), None: () => Browse(workspace))),
        ], Some(AddFormat.Button(form.State)));
        Seq<PlannedFile.Print> prints = plan.Map(static current => toSeq(current.Files.OfType<PlannedFile.Print>()).Strict()).IfNone([]);
        FileProgress<PlannedFile.Print> progress = new(delivery, prints);
        string count = progress.Finished ? Wording.Write(LocalText.Culture, "Files.Written")
            : busy || !progress.Written.IsEmpty ? progress.CountReading : LocalText.Culture.Figure(selected);
        View rows = PanelLayout.Section(Wording.Write(LocalText.Culture, "Files.Prints"), [
            .. plan.Filter(_ => !prints.IsEmpty).Map(current => PrintRows.Listed(workspace, current, prints, form)).ToSeq(),
            .. delivery.Failure.Filter(_ => delivery.Refused.IsEmpty).Map(error => PanelLayout.Line(error.Message,
                IsFolderFailure(error) ? PanelLayout.Button(Wording.Write(LocalText.Culture, "Files.ChangeFolder"), Browse(workspace)) : new View.Layers())).ToSeq(),
        ], Some<View>(new View.Text(count) { Role = TypeRole.Note }));
        string verb = (delivery.Failure.IsSome, selected) switch {
            (true, _) => Wording.Write(LocalText.Culture, "Files.Retry"),
            (_, 0) => Wording.Write(LocalText.Culture, "Files.Deliver"),
            _ => Wording.Write(LocalText.Culture, "Results.Deliver", ("count", selected)),
        };
        View button = delivery.Active.Map<View>(active => PanelLayout.Button(Wording.Write(LocalText.Culture, "Files.Writing",
            ("current", int.Min(active.Total, active.Done + 1)), ("total", active.Total)), Wording.Reason(LocalText.Culture, "Refusal.Files.Writing")))
            .IfNone(() => (empty, plan.IsNone, missing, delivery.Failure.IsSome) switch {
                (true, _, _, _) or (_, _, true, false) => PanelLayout.Button(Wording.Write(LocalText.Culture, "Files.Choose"), FinishingPanel.Page(workspace, PanelInterface.Views,
                    view => workspace.Prints.IsEmpty ? view : view with { Sheet = new SheetState.Results(view.Sheet.Seen) })),
                (_, true, _, true) or (_, _, true, true) => PanelLayout.Button(Wording.Write(LocalText.Culture, "Files.Retry"), DeliveryReading.Refresh(workspace.Document)),
                (_, true, _, _) => PanelLayout.Button(Wording.Write(LocalText.Culture, "Files.Preparing"), Wording.Reason(LocalText.Culture, "Files.Preparing")),
                _ => (plan.Exists(delivery.AllWritten) ? Reveal : Deliver with { Name = verb }).Button(form.State),
            });
        return PanelLayout.Stage(layout, heading, [output, .. empty ? Seq<View>() : Seq(rows), CompanionRows.Body(workspace, form)],
            [button, OpenFile.Button(form.State), Export.Button(form.State)]);
    }

    private static View Format(Workspace workspace, OutputTarget target, int index, bool busy, Snapshot<Workspace> state) {
        string Word(string key) => Wording.Write(state.Format.Culture, key);
        string Title(OutputTarget output) => output.Title(state.Format.Culture);
        string ordinal = Wording.Write(state.Format.Culture, "Files.Target", ("index", index + 1));
        View Clause<T>(string key, T current, Seq<T> choices, Func<T, string> title, Func<T, OutputTarget> changed) where T : notnull
            => PanelLayout.Setting(Word(key), current, busy ? [] : choices, title,
                next => UpdateTarget(workspace, key, target, _ => Some(changed(next))));

        View Toggle(string key, bool active, Func<bool, OutputTarget> edit)
            => Clause(key, active, [false, true], on => Word(on ? "Files.Option.On" : "Files.Option.Off"), edit);
        View Quality(int quality, Func<int, OutputTarget> edit)
            => PanelLayout.Number(new Key.Named("Files.Quality").Under(PanelInterface.KeyOf(target.Recipe)), Word("Files.Quality"), quality, JpegCodec.Qualities,
                Conversions.Present<Func<int, IO<Unit>>>(!busy, value => UpdateTarget(workspace, "Files.Quality", target, _ => Some(edit(value)))));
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
        bool multiple = workspace.Queue.Output.Targets.Count > 1;
        View remove = PanelLayout.Button(Word("Files.RemoveFormat"), Conversions.Present(!busy, UpdateTarget(workspace, "Files.RemoveFormat", target,
            static _ => Option<OutputTarget>.None)).ToFin(Wording.Reason(state.Format.Culture, "Refusal.Files.Writing")));
        return new View.Flex(PhysicalAxis.Vertical, [.. multiple ? Seq(PanelLayout.Line(ordinal, remove, TypeRole.Note)) : [],
            Clause("Files.Format", target.Format(), OutputTarget.Offered, Title, target.Retyped),
            .. Conversions.Present(target.OfferedDepths.Count > 1, Clause("Files.Depth", target.BitDepth, target.OfferedDepths,
                depth => Wording.Write(state.Format.Culture, depth.Levels.IsSome ? "Files.Depth.Integer" : "Files.Depth.Float", ("bits", depth.Bits)),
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

    internal static IO<Unit> UpdateTarget(Workspace workspace, string label, OutputTarget target, Func<OutputTarget, Fin<Option<OutputTarget>>> change)
        => Change(workspace, label, capture =>
            from current in capture.Targets.Find(live => live == target).ToFin(Fault.Of(FinishingReason.Missing, target))
            from changed in change(current)
            select capture with {
                Targets = capture.Targets.Bind(live => live.Recipe == current.Recipe
                ? changed.Map(next => next with { Recipe = current.Recipe }).ToSeq() : Seq(live)).Strict()
            });

    private static IO<Unit> Change(Workspace workspace, string label, Func<OutputCapture, Fin<OutputCapture>> write)
        => ViewList.Of(workspace.Document).Write(new Commit<ViewList>(Wording.Write(LocalText.Culture, label),
            queue => write(queue.Output).Map(output => queue with { Output = output })));

    private static Command<Workspace>.Choose<OutputTarget> AddFormat { get; } = Row.Choose<Workspace, OutputTarget>(
        Wording.Write(LocalText.Culture, "Files.AddFormat"), static _ => OutputTarget.Offered,
        static (workspace, format) => workspace with { Queue = workspace.Queue with { Output = workspace.Queue.Output.Added(format) } }) with {
        Shown = static workspace => workspace.Delivery.Active.IsNone,
        Face = static (_, target) => new Item<OutputTarget>(target.Title(LocalText.Culture)),
    };

    private static IO<Unit> Browse(Workspace workspace)
        => StockDialog.Folder(Wording.Write(LocalText.Culture, "Files.Folder"), workspace.Document,
                workspace.Delivery.Folder || Optional(workspace.Queue.Output.Folder as OutputFolder.Absolute).Map(static absolute => absolute.Folder))
            .Bind(path => Change(workspace, "Files.Folder", capture => OutputFolder.Validated(path.To()).Map(next => capture with { Folder = next })));

    private static string Shown(DirectoryInfo folder) => Path.Join(folder.Parent?.Name, folder.Name);

    private static bool IsFolderFailure(Error failure) => failure.HasException<IOException>() || failure.HasException<UnauthorizedAccessException>()
        || failure.Only(RhinoReason.Taken, RhinoReason.Unwritable) || StorageReason.AccessDenied.IsCauseOf(failure) || StorageReason.Taken.IsCauseOf(failure);

    internal static Option<Command<T>> Recovery<T>(Workspace workspace, Error failure) where T : notnull
        => (workspace.Delivery.Active.IsSome, IsFolderFailure(failure), failure.IsType<Fault<FinishingReason>>()) switch {
            (true, _, _) => None,
            (_, true, _) => Some<Command<T>>(Row.Run<T>(Wording.Write(LocalText.Culture, "Files.ChangeFolder"), _ => Browse(workspace)) with { Emphasis = Emphasis.Primary }),
            (_, _, true) => Some<Command<T>>(Row.Run<T>(Wording.Write(LocalText.Culture, "Files.ReviewViews"), _ => FinishingPanel.Page(workspace, PanelInterface.Views))),
            _ => None,
        };

    internal static string LookName(Workspace workspace)
        => workspace.Now.LookName(workspace.Looks, workspace.ActiveLook, workspace.Stack).IfNone(static () => Wording.Write(LocalText.Culture, "Files.Lut.Default"));

    public static Command<Workspace> Deliver { get; } = Row.Run<Workspace>(nameof(Deliver), static workspace =>
        workspace.Delivery.Plan.Filter(plan => workspace.Delivery.Active.IsNone && !plan.Files.IsEmpty && !workspace.Delivery.AllWritten(plan))
            .ToFin(workspace.Delivery.Failure.IfNone(Fault.Of(FinishingReason.Missing, nameof(DeliveryPlan))))
            .Map(plan => IO.lift(() => ignore(Session.StartAsync(DeliveryReading.Deliver(workspace.Document, plan), nameof(Deliver)))))) with {
        Emphasis = Emphasis.Primary,
        Shown = static workspace => workspace.Delivery.Active.IsNone && workspace.Delivery.Plan.Exists(plan => !plan.Files.IsEmpty && !workspace.Delivery.AllWritten(plan)),
    };

    public static Command<Workspace> Reveal { get; } = Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Files.ShowInFinder"), static workspace =>
        workspace.Delivery.Plan.Filter(workspace.Delivery.AllWritten).ToFin(Fault.Of(FinishingReason.Missing, nameof(DeliveryPlan)))
            .Map(plan => FileViewer.Reveal(plan.Files.Map(static file => file.Destination))));

    public static Command<Workspace> Marked { get; } = Deliver with { Name = Wording.Write(LocalText.Culture, "Results.DeliverTitle"), Emphasis = Emphasis.Standard };

    public static Command<Workspace> Export { get; } = Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Files.Export"), static workspace =>
        FinishingPanel.Interface.Ask(workspace.Document, new Question<OutputExport>(Wording.Write(LocalText.Culture, "Files.Export"),
            OutputExport.Lut.Default, Group.Derived<OutputExport>()) { Accept = Some(Wording.Write(LocalText.Culture, "Files.Export")) },
            export => export.Run(workspace.Document)));

    private static Command<Workspace> OpenFile { get; } = Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Files.OpenFile"), static workspace =>
        StockDialog.File(Wording.Write(LocalText.Culture, "Files.OpenFile"), new FileRules(FileChoice.Open), workspace.Document)
            .Bind(path => FinishingPanel.Page(workspace, PanelInterface.Files) >> OutputProof.Open(workspace, path)));

    internal static string Bytes(long bytes) => Wording.FormatBytes(bytes, LocalText.Culture);

    internal static string SizeText(DeliverySize size)
        => string.Join(" · ", [
            .. Conversions.Present(size.WrittenCount > 0,
                string.Join(" ", Wording.Write(LocalText.Culture, "Files.Written"), Bytes(size.WrittenBytes))).ToSeq(),
            .. Conversions.Present(size.WrittenCount < size.Count, Wording.Write(LocalText.Culture, "Files.Estimated", ("size", Bytes(size.RemainingBytes)))).ToSeq(),
        ]);
}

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
            Ordered = false, Removable = false,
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
