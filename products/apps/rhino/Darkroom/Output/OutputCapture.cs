using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;
using System.Threading.Channels;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class NameField {
    public static readonly NameField Project = new(nameof(Project), static (_, _, _) => None);
    public static readonly NameField View = new(nameof(View), static (view, _, _) => Some(view));
    public static readonly NameField Look = new(nameof(Look), static (_, look, _) => look);
    public static readonly NameField Date = new(nameof(Date), static (_, _, date) => Some(LocalDatePattern.Iso.Format(date)));

    [UseDelegateFromConstructor]
    public partial Option<string> Text(string view, Option<string> look, LocalDate date);
}

internal sealed record OutputCapture(Seq<OutputTarget> Targets, OutputFolder Folder, Stem Stem, bool Overwrite) {

    // --- [TARGETS]

    public static OutputCapture Default { get; } = new([new OutputTarget.Png()], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);
    public Seq<NameField> Naming { get; init; } = [NameField.View];
    public bool ExportLut { get; init; }
    public bool ExportStMap { get; init; }

    [JsonIgnore]
    public OutputTarget Primary {
        get => Targets.Head.IfNone(Default.Targets[0]);
        init => Targets = value.Cons(Targets.Skip(1));
    }

    [JsonIgnore]
    public FileOutput Output
        => new(Folder, Stem, Overwrite ? FileWriteMode.Overwrite : FileWriteMode.CreateNew) {
            Version = Overwrite ? new OutputVersioning.Unversioned() : new OutputVersioning.Next(),
        };

    [JsonIgnore]
    public Fin<Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>> Parts
        => Targets.Traverse(static target => target.Extension.Map(extension => (Target: target, Extension: extension))).As()
            .Map(rows => rows.Map((row, index) => (row.Target, row.Extension, Parts: rows.Take(index).Exists(earlier => earlier.Extension == row.Extension)
                ? Seq(NamePart.Ordinal(index + 1))
                : Seq<NamePart>())).Strict());

    public OutputCapture Added(OutputTarget target) => this with { Targets = Targets.Add(target) };

    // --- [FILES]

    public IO<(Option<FilePath> Document, Func<QueuedRender, Fin<FileOutput>> Name)> Scoped(
        RhinoDoc doc, LookLibrary looks, Option<Guid> activeLook, EffectChain docStack, Option<LocalDate> date = default)
        => from model in IO.lift(() => (doc.Path, doc.Name)).OnMainThread
           from document in IO.lift(Conversions.Present(model.Path).Traverse(static path => FilePath.From(path)).As())
           let today = date.IfNone(() => DarkroomPlugIn.Today)
           let project = Naming.Exists(static field => field == NameField.Project)
           let namedLook = Naming.Exists(static field => field == NameField.Look)
           select (Document: document, Name: (Func<QueuedRender, Fin<FileOutput>>)(entry => {
               Option<string> look = namedLook ? entry.LookName(looks, activeLook, docStack) : None;
               return Naming.Choose(field => field.Text(entry.Label, look, today)).Traverse(static text => NamePart.From(text)).As()
                   .Bind(scope => (Stem, project, scope) switch {
                       (Stem.DocumentName, false, [var first, ..]) => Output with { Stem = new Stem.Literal(first), Scope = scope.Tail },
                       (Stem.DocumentName, _, _) when document.IsNone =>
                           from name in Conversions.Present(model.Name).ToFin(Fault.Of(DarkroomReason.Missing, nameof(RhinoDoc.Name)))
                           from part in NamePart.From(name)
                           select Output with { Stem = new Stem.Literal(part), Scope = scope },
                       (Stem.DocumentName or Stem.Literal, _, _) => Output with { Scope = scope },
                   });
           }));

    public IO<Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)>> Delivered(
        RhinoDoc doc, LookLibrary looks, Option<Guid> activeLook, EffectChain stack, Seq<QueuedRender> prints,
        Option<Func<FilePath, long, IO<Unit>>> onWritten = default)
        => prints.MapM(print => (from targeted in IO.lift(Fault.Unless(!Targets.IsEmpty, DarkroomReason.NoActiveEntries, Folder))
                                 from plan in DeliveryPlan.For(doc, this with { ExportLut = false, ExportStMap = false }, looks, activeLook, stack, [print])
                                 from present in IO.lift(Fault.Unless(!plan.Files.IsEmpty, DarkroomReason.Missing, print.Id))
                                 from files in DeliveryReading.Publish(doc, plan, onWritten)
                                 select (Print: print, Written: Fin.Succ(files.Files.Map(static file => file.Destination))))
            | @catch(static error => !error.Is(Errors.Cancelled),
                error => IO.pure((Print: print, Written: Fin.Fail<Seq<FilePath>>(error)))));

    // --- [COMMANDS]

    public static CommandDefinition Command { get; } = new("DarkroomOutput", new CommandInput.Document(static run =>
        from queue in RenderQueue.Read(run.Document)
        from capture in new Stages<OutputEdit, OutputCapture>(new OutputEdit(queue.Output, 0), static edit => {
            IO<StageStep<OutputEdit, OutputCapture>> done = IO.pure<StageStep<OutputEdit, OutputCapture>>(new StageStep<OutputEdit, OutputCapture>.Done(edit.Capture));
            return Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Files.Targets"), new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => done) with {
                Accepts = new() { Nothing = new NothingEntry<StageStep<OutputEdit, OutputCapture>>(None, done) },
            };
        }) { PropertiesAt = Some(OutputEdit.Properties), Commands = OutputEdit.Commands(run.Document) }.Ask(run.Document)
        from written in RenderQueue.Of(run.Document).Write(new Commit<RenderQueue>(nameof(RenderQueue.Output), held => held with { Output = capture }))
        select written));
}

internal closed record PlannedFile(FilePath Destination, long EstimatedBytes) {
    internal sealed record Print(Guid View, SequenceNumber Moment, DateTime SavedAt, int Index, int Count, FilePath Destination, long EstimatedBytes)
        : PlannedFile(Destination, EstimatedBytes) {
        public Option<NodaTime.Duration> Time { get; init; }
    }

    internal sealed record Auxiliary(OutputExport Export, FilePath Destination, long EstimatedBytes) : PlannedFile(Destination, EstimatedBytes);

    public Option<Guid> Entry => this is Print print ? Some(print.View) : None;
    public Option<int> Target => this is Print print ? Some(print.Index) : None;
    public string DisplayName => Path.GetFileName(Destination.To());
    public int FrameCount => this is Print print ? print.Count : 1;
    public Option<long> WrittenBytes { get; init; }
}

internal sealed record DeliveryPlan(Seq<PlannedFile> Files, long FreeBytes, FolderPath Folder) {
    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();

    private static readonly StoreCodec<EffectChain> s_chain = EffectCatalog.Standard.Info;

    public long TotalBytes => Files.Sum(static file => file.WrittenBytes.IfNone(file.EstimatedBytes));

    internal required Guid Key { get; init; }
    internal Guid ConfigKey { get; init; }
    internal required OutputCapture Capture { get; init; }
    internal required HashMap<Guid, EffectChain> Grades { get; init; }
    internal required EffectChain Stack { get; init; }
    internal required LocalDate Date { get; init; }
    internal Option<CameraView> Camera { get; init; }

    // --- [PLANNING]

    public static IO<DeliveryPlan> Of(DarkroomState room) {
        Seq<QueuedRender> prints = room.Deliverable.Strict();
        HashSet<(Guid Entry, int Moment)> moments = toHashSet(prints.Bind(entry => toSeq(Enumerable.Range(0,
            int.Min(entry.Frames, room.Run.TakeOf(entry.Id).Map(static take => take.Frames.Count).IfNone(entry.Frames)))).Map(moment => (entry.Id, moment))));
        return For(room.Document, room.Queue.Output, room.Looks, room.ActiveLook, room.Stack, prints, Some(moments));
    }

    internal static IO<DeliveryPlan> For(RhinoDoc doc, OutputCapture capture, LookLibrary looks, Option<Guid> activeLook, EffectChain stack, Seq<QueuedRender> prints,
        Option<HashSet<(Guid Entry, int Moment)>> included = default, Option<LocalDate> dated = default)
        => from date in IO.lift(() => dated.IfNone(() => DarkroomPlugIn.Today))
           from naming in capture.Scoped(doc, looks, activeLook, stack, Some(date))
           let document = naming.Document
           from folder in IO.lift(capture.Folder.Of(document))
           from free in Space(folder)
           from parts in IO.lift(capture.Parts)
           let grades = toHashMap(prints.Map(entry => (entry.Id, entry.Stack(looks, stack))))
           from kept in prints.MapM(entry =>
               from moments in entry.Series.IsSome
                   ? KeptFrames.Written(entry.Id, KeptSize.Print).Map(index => index.Filter(row =>
                       row.Moment.To() < entry.Frames && included.ForAll(selected => selected.Contains((entry.Id, row.Moment.To())))).Strict())
                   : included.ForAll(selected => selected.Contains((entry.Id, 0)))
                       ? KeptFrames.Written(entry.Id, 0, KeptSize.Print).Map(static written => written.Map(at => (Moment: SequenceNumber.MinValue, At: at)).ToSeq())
                       : IO.pure(Seq<(SequenceNumber Moment, DateTime At)>())
               from camera in moments.Head.Map(head => KeptFrames.Metadata<CameraView>(entry.Id, head.Moment.To(), KeptSize.Print, nameof(CameraView)))
                   .IfNone(static () => IO.pure(Option<CameraView>.None))
               select (Entry: entry, Moments: moments, Camera: camera))
           let ready = kept.Filter(static row => !row.Moments.IsEmpty).Strict()
           from camera in capture.ExportStMap
               ? ready.Choose(static row => row.Camera).Head.Map(static view => IO.pure(Some(view)))
                   .IfNone(() => new CameraSource.Rendered().Read(doc).Map(static view => Some(view)))
               : IO.pure(Option<CameraView>.None)
           from quotes in IO.lift(ready.Traverse(row =>
               from output in naming.Name(row.Entry)
               from stem in output.Stem.Of(document)
               from extent in row.Camera.Map(view => PixelExtent.Validated(view.Pixels.Width, view.Pixels.Height).Map(Some))
                   .IfNone(() => row.Entry.Size is RenderSize.Fixed fixedSize
                       ? PixelExtent.Validated(fixedSize.Pixels.Width, fixedSize.Pixels.Height).Map(Some)
                       : Option<PixelExtent>.None)
               let effects = grades.Find(row.Entry.Id).IfNone(stack).Effects.Count(static effect => effect.On)
               let targets = parts.Map((part, index) => (part.Parts, part.Extension, Index: index,
                   Bytes: extent.Map(size => part.Target.EstimatedBytes(size, effects)).IfNone(0L))).Strict()
               select row.Moments.Bind(moment => targets.Map(target => (
                   Stem: stem,
                   Name: new OutputName(output.Scope, output.Version, target.Parts, row.Entry.Series.Map(_ => moment.Moment), target.Extension),
                   File: (Func<FilePath, PlannedFile>)(path => new PlannedFile.Print(row.Entry.Id, moment.Moment,
                       moment.At, target.Index, row.Moments.Count, path, target.Bytes) {
                       Time = row.Entry.Series.Map(series => NodaTime.Duration.FromSeconds(moment.Moment.To() / series.Rate)),
                   }))))
               ).As().Map(static rows => rows.Flatten()))
           from extras in IO.lift(Auxiliary(capture, document, camera))
           let requested = quotes + extras
           let names = requested.Map(static row => (row.Stem, row.Name)).Strict()
           from config in IO.lift(ConfigOf(capture, document, ready.Filter(_ => !capture.Targets.IsEmpty).Map(static row => row.Entry), grades, stack, names))
           from key in IO.lift(KeyOf(config, camera, ready.Map(static row => row.Moments)))
           from journal in DeliveryReceipt.Located(key)
           from received in FilePublication.Read(journal, DeliveryReceipt.Codec)
           from paths in received.Match(
               Some: receipt => IO.lift(Fault.Unless(
                   receipt.Paths.Count == requested.Count && receipt.Paths.ForAll(path => path.Folder == folder), DataReason.Corrupt, journal).Map(_ => receipt.Paths)),
               None: () => Named(folder, capture.Output, names))
           let savedFiles = received.Map(static receipt => receipt.Indexed).IfNone([])
           from files in IO.lift(() => requested.Zip(paths).Map(row => row.First.File(row.Second) with {
               WrittenBytes = savedFiles.Find(Path.GetFileName(row.Second.To())).Filter(saved =>
                   new FileInfo(row.Second.To()) is { Exists: true } found && found.Length == saved.ByteCount).Map(static saved => saved.ByteCount),
           }).Strict())
           select new DeliveryPlan(files, free, folder) {
               Capture = capture, Key = key, ConfigKey = config, Stack = stack, Grades = grades, Camera = camera, Date = date,
           };

    internal static IO<Unit> Verify(RhinoDoc doc, DeliveryPlan plan, RenderQueue queue, LookLibrary looks, Option<Guid> activeLook, EffectChain stack) {
        Seq<PlannedFile.Print> prints = toSeq(plan.Files.OfType<PlannedFile.Print>()).Strict();
        Seq<Guid> order = prints.Map(static file => file.View).Distinct().Strict();
        Seq<QueuedRender> entries = order.Choose(id => queue.Entries.Find(entry => entry.Id == id)).Strict();
        HashMap<Guid, EffectChain> grades = toHashMap(entries.Map(entry => (entry.Id, entry.Stack(looks, stack))));
        return from naming in queue.Output.Scoped(doc, looks, activeLook, stack, Some(plan.Date))
               let document = naming.Document
               from folder in IO.lift(queue.Output.Folder.Of(document))
               from parts in IO.lift(queue.Output.Parts)
               from quoted in IO.lift(entries.Traverse(entry =>
                   from output in naming.Name(entry)
                   from stem in output.Stem.Of(document)
                   let moments = prints.Filter(file => file.View == entry.Id).Map(static file => file.Moment).Distinct()
                   select moments.Bind(moment => parts.Map(part => (
                       Stem: stem,
                       Name: new OutputName(output.Scope, output.Version, part.Parts, entry.Series.Map(_ => moment), part.Extension))))).As()
                   .Map(static rows => rows.Flatten()))
               from extras in IO.lift(Auxiliary(queue.Output, document, plan.Camera))
               from config in IO.lift(ConfigOf(queue.Output, document, entries, grades, stack, quoted + extras.Map(static row => (row.Stem, row.Name))))
               from valid in IO.lift(Fault.Unless(folder == plan.Folder && entries.Count == order.Count && config == plan.ConfigKey,
                   RhinoReason.Mismatched, nameof(DeliveryPlan)))
               select unit;
    }

    private static Fin<Guid> ConfigOf(OutputCapture capture, Option<FilePath> document, Seq<QueuedRender> entries,
        HashMap<Guid, EffectChain> grades, EffectChain stack, Seq<(NamePart Stem, OutputName Name)> names)
        => from config in QueueJob.Codec.Encode(new QueueJob(document, 0u, entries, capture, 0))
           from preset in s_chain.Encode(stack)
           from looks in entries.Traverse(entry => s_chain.Encode(grades.Find(entry.Id).IfNone(stack))).As()
           select ContentKeys.Of(nameof(DeliveryPlan), hash => hash.Bytes(config.Bytes.Span).Bytes(preset.Bytes.Span)
               .Rows(looks, static (content, row) => content.Bytes(row.Bytes.Span))
               .Rows(names, static (content, row) => content.Text(row.Stem.To()).Text(row.Name.Extension.To())
                   .Rows(row.Name.Scope, static (scope, part) => scope.Text(part.To()))
                   .Rows(row.Name.Parts, static (parts, part) => parts.Text(part.To()))
                   .Rows(row.Name.Number.ToSeq(), static (number, part) => number.Integer(part.To())))).Id;

    private static Fin<Guid> KeyOf(Guid config, Option<CameraView> camera, Seq<Seq<(SequenceNumber Moment, DateTime At)>> moments)
        => camera.Traverse(static value => s_camera.Encode(value)).As()
            .Map(view => ContentKeys.Of(nameof(DeliveryPlan), hash => hash.Id(config)
                .Rows(view.ToSeq(), static (content, row) => content.Bytes(row.Bytes.Span))
                .Rows(moments, static (content, row) => content.Rows(row,
                    static (frames, frame) => frames.Integer(frame.Moment.To()).Integer(frame.At.Ticks)))).Id);

    private static Fin<Seq<(NamePart Stem, OutputName Name, Func<FilePath, PlannedFile> File)>> Auxiliary(
        OutputCapture capture, Option<FilePath> document, Option<CameraView> camera) {
        FileOutput output = capture.Output;
        EffectLut table = new();
        Seq<(OutputExport Export, NamePart Label, long Bytes)> requested = [
            .. Conversions.Present<(OutputExport, NamePart, long)>(capture.ExportLut,
                (new OutputExport.Lut(table), NamePart.Create("look"), (long)table.Size * table.Size * table.Size * 3 * 12)).ToSeq(),
            .. Conversions.Present<(OutputExport, NamePart, long)>(capture.ExportStMap, (
                new OutputExport.StMap(), NamePart.Create("lens"),
                camera.Map(static view => (long)view.Pixels.Width * view.Pixels.Height * 4 * sizeof(float)).IfNone(0L))).ToSeq(),
        ];
        return requested.Traverse(row =>
            from stem in output.Stem.Of(document)
            from extension in row.Export.Extension.ToFin(Fault.Of(DarkroomReason.Missing, row.Export))
            select (stem, new OutputName([], output.Version, [row.Label], None, extension),
                (Func<FilePath, PlannedFile>)(path => new PlannedFile.Auxiliary(row.Export, path, row.Bytes)))).As();
    }

    private static IO<Seq<FilePath>> Named(FolderPath folder, FileOutput output, Seq<(NamePart Stem, OutputName Name)> requested)
        => from groups in toSeq(requested.AsEnumerable().Index().GroupBy(static row => row.Item.Stem))
               .MapM(files => OutputName.Plan(folder, files.Key, toSeq(files.Select(static row => row.Item.Name)), output.Convention, output.Mode)
                   .Map(placed => toSeq(files.Select(static row => row.Index)).Zip(placed)))
           let paths = toSeq(groups.Flatten().OrderBy(static pair => pair.First)).Map(static pair => pair.Second.Path).Strict()
           from distinct in IO.lift(Fault.Unless(paths.Select(static path => path.To()).ToHashSet(StringComparer.OrdinalIgnoreCase).Count == paths.Count,
               DataReason.Invalid, paths))
           select paths;

    internal static IO<long> Space(FolderPath folder)
        => IO.lift(() => toSeq(LanguageExt.List.unfold(Some(new DirectoryInfo(folder.To())), static row => row.Map(directory => (directory, Optional(directory.Parent)))))
            .Find(static directory => directory.Exists)
            .Map(static parent => new DriveInfo(parent.FullName).AvailableFreeSpace).IfNone(0L));
}

internal sealed record DeliveryReceipt(Seq<FilePath> Paths, Seq<FileReceipt> Written, Option<StageManifest> Pending) {

    // --- [STORAGE]

    internal static StoreCodec<DeliveryReceipt> Codec { get; } = DictionaryCodec.Info<DeliveryReceipt>();

    internal static IO<FilePath> Located(Guid key) => IO.lift(() => Session.PlugIn.Bind(plugin => FilePath.From(Path.Join(plugin.SettingsDirectory, nameof(DeliveryPlan), $"{key:N}.json"))));

    internal static IO<Seq<FolderPath>> Folders
        => from journal in Located(Guid.Empty)
           let folder = new DirectoryInfo(journal.Folder.To())
           from files in IO.lift(() => folder.Exists ? toSeq(folder.EnumerateFiles("*.json").OrderByDescending(static file => file.LastWriteTimeUtc)) : [])
           from receipts in files.MapM(Opened)
           select receipts.Somes().Filter(static receipt => !receipt.Written.IsEmpty)
               .Choose(static receipt => receipt.Paths.Head.Map(static path => path.Folder)).Distinct().Strict();

    private static IO<Option<DeliveryReceipt>> Opened(FileInfo file) => IO.lift(FilePath.From(file.FullName)).Bind(static path => FilePublication.Read(path, Codec));

    [JsonIgnore]
    internal HashMap<string, FileReceipt> Indexed => toHashMap(Written.Map(static receipt => (receipt.Key, receipt)));
}

internal sealed record DeliveryReading(Option<(int Done, int Total)> Active, HashMap<FilePath, long> Written, Option<FolderPath> Folder, Option<Error> Failure) {

    // --- [STATE]

    private sealed class DeliverySession {
        internal Channel<Unit> Gate { get; } = Channel.CreateBounded<Unit>(1);
        internal StateSource<DeliveryReading> Source { get; } = StateSource.Held(Idle);
        internal Atom<Option<(object Key, DeliveryReading Preview)>> Preview { get; } = Atom(Option<(object, DeliveryReading)>.None);
    }

    private static readonly ConditionalWeakTable<RhinoDoc, DeliverySession> s_sessions = [];

    public static DeliveryReading Idle { get; } = new(None, [], None, None);
    public Option<DeliveryPlan> Plan { get; init; }
    public Option<FilePath> Writing { get; init; }
    public HashMap<FilePath, Error> Refused { get; init; }
    public Seq<FolderPath> Recent { get; init; }

    public static StateSource<DeliveryReading> Of(RhinoDoc doc) => s_sessions.GetOrCreateValue(doc).Source;

    public static IO<Unit> Refresh(RhinoDoc doc)
        => from session in IO.lift(() => s_sessions.GetOrCreateValue(doc))
           from cleared in session.Preview.SwapIO(static _ => None)
           from changed in session.Source.Write(new Commit<DeliveryReading>(nameof(Plan), static current => current.Active.IsNone ? Idle : current))
           select unit;

    public bool AllWritten(DeliveryPlan plan) => !plan.Files.IsEmpty && plan.Files.ForAll(file => Written.ContainsKey(file.Destination));

    public static IO<DarkroomState> WithPlan(DarkroomState room) {
        DeliverySession live = s_sessions.GetOrCreateValue(room.Document);
        return (room.Delivery.Active.IsSome, room.Deliverable.IsEmpty && !room.Queue.Output.ExportLut && !room.Queue.Output.ExportStMap) switch {
            (true, _) => IO.pure(room),
            (false, true) => IO.pure(room with { Delivery = Idle }),
            (false, false) => from key in IO.lift(() => (object)(room.Queue.Output, room.Deliverable, room.Document.Path, room.Stack, room.ActiveLook, room.Looks.Looks,
                   room.Run.Work.Bind(static work => work.Checkpoint), room.Picture.Active.IsNone ? room.Picture.Revision : 0L, room.Delivery.Written,
                   room.Delivery.Failure, room.Queue.Output.Naming.Exists(static field => field == NameField.Date) ? DarkroomPlugIn.Today : default)).OnMainThread
                              from cached in live.Preview.ValueIO
                              from preview in cached.Filter(held => Equals(held.Key, key)).Map(static held => IO.pure(held.Preview))
                                  .IfNone(() => (DeliveryReceipt.Folders | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                                          static error => IO.lift(() => Session.Failed(error)).Map(static _ => Seq<FolderPath>())))
                                      .Bind(recent => DeliveryPlan.Of(room).Map(plan =>
                                              (room.Delivery.Plan.Exists(prior => prior.Key == plan.Key) ? room.Delivery : Idle)
                                              with { Plan = Some(plan), Folder = Some(plan.Folder), Written = Measured(plan), Recent = recent })
                                          | @catch(static error => !error.Is(Errors.Cancelled),
                                              error => IO.pure(Idle with { Failure = Some(error), Recent = recent })))
                                      .Bind(result => live.Preview.SwapIO(_ => Some((key, result))).Map(_ => result)))
                              select room with { Delivery = preview },
        };
    }

    // --- [DELIVERY]

    public static IO<Unit> Deliver(RhinoDoc doc, DeliveryPlan plan)
        => from queue in RenderQueue.Read(doc)
           from catalogs in LookLibrary.Of(doc).Read
           from looks in IO.lift(catalogs.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookLibrary))))
           from active in LookLibrary.ActiveLook(doc).Read
           from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from valid in DeliveryPlan.Verify(doc, plan, queue, looks, active.Head.Flatten(), stack)
           from final in Publish(doc, plan)
           from told in Reported(doc, final)
           select unit;

    internal static IO<Unit> Reported(RhinoDoc doc, DeliveryPlan final)
        => from shown in DarkroomPanel.Interface.Show(doc)
           from told in shown.Session.Tell(new Toast(DarkroomWords.Write(LocalText.Culture, "Files.WroteToast",
               ("count", final.Files.Count), ("folder", final.Folder.To()))) {
               Action = Some((DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"),
                   FileViewer.Reveal(final.Files.Map(static file => file.Destination)))),
           })
           select unit;

    internal static IO<DeliveryPlan> Publish(RhinoDoc doc, DeliveryPlan plan, Option<Func<FilePath, long, IO<Unit>>> onWritten = default)
        => from valid in IO.lift(Fault.Unless(!plan.Files.IsEmpty, DarkroomReason.NoActiveEntries, plan.Folder))
           from scope in IO.env
           let gate = s_sessions.GetOrCreateValue(doc).Gate
           let publish = from journal in DeliveryReceipt.Located(plan.Key)
                         from prepared in IO.lift(() => Directory.CreateDirectory(journal.Folder.To()))
                         from locked in use(() => new FileStream(journal.With(FileExtension.Create(".lock")).To(), FileMode.OpenOrCreate, FileAccess.Write, FileShare.None))
                         from files in new FolderAddress(plan.Folder).Use(IO.lift(static () => DarkroomPlugIn.Now),
                             store => Sending(doc, store, journal, plan, onWritten))
                         select files
           from delivered in IO.liftVAsync(() => gate.Writer.WriteAsync(unit, scope.Token).ToUnit())
               .Bind(_ => publish.Bracket().Scoped(Some(scope)).Ensuring(IO.lift(() => ignore(gate.Reader.TryRead(out _))))).Uninterrupted
           select delivered;

    private static IO<DeliveryPlan> Sending(RhinoDoc doc, Rasm.Data.Store store, FilePath journal, DeliveryPlan plan, Option<Func<FilePath, long, IO<Unit>>> onWritten) {
        string stage = plan.Key.ToString("N");
        Option<Precondition> condition = plan.Capture.Overwrite ? None : Some<Precondition>(new Precondition.Absent());
        return from previous in FilePublication.Read(journal, DeliveryReceipt.Codec)
               let receipt = previous.IfNone(() => new DeliveryReceipt(plan.Files.Map(static file => file.Destination), [], None))
               from valid in IO.lift(Fault.Unless(receipt.Paths == plan.Files.Map(static file => file.Destination), DataReason.PreconditionFailed, journal))
               from recovered in store.Run(StagedSet.Recover(stage, NodaTime.Duration.Zero, condition))
               let pending = receipt.Pending.Map(held => recovered.Find(manifest => manifest.StageId == held.StageId).IfNone(held))
               let candidates = receipt.Written + pending.Map(static manifest => manifest.State switch {
                   StageState.Prepared => Seq<FileReceipt>(),
                   StageState.Sealed { Receipts: var receipts } => receipts,
                   StageState.Committed { Receipts: var receipts } => receipts,
               }).IfNone([])
               from confirmed in candidates.MapM(file => store.Run(Blob.Head(file.Key)).Map(held =>
                   held.Exists(meta => meta.ByteCount == file.ByteCount && meta.Digest == Some(file.Digest)) ? Some(file) : None))
               let existing = receipt with { Pending = None, Written = confirmed.Somes().Strict() }
               from resumed in FilePublication.Write(journal, existing, DeliveryReceipt.Codec)
               let listed = Read(plan, existing)
               from result in ((from started in Changed(doc, listed, Some((existing.Written.Count, plan.Files.Count)))
                                from outcome in Work(existing)
                                from accepted in outcome.Failures switch {
                                    [] => IO.pure(unit),
                                    [var one] => IO.fail<Unit>(one),
                                    var many => IO.fail<Unit>(Error.Many(many)),
                                }
                                from free in DeliveryPlan.Space(plan.Folder)
                                let final = Read(plan with { FreeBytes = free }, outcome.Progress)
                                from finished in Changed(doc, final, None)
                                select final)
                   | @catch(static error => !error.Is(Errors.Cancelled),
                       error => FilePublication.Read(journal, DeliveryReceipt.Codec)
                           .Bind(found => Changed(doc, Read(plan, found.IfNone(existing)), None, Some(error)))
                           .Bind(_ => IO.fail<DeliveryPlan>(error))))
                   .Ensuring(Of(doc).Write(new Commit<DeliveryReading>(nameof(Active), static current => current with { Active = None, Writing = None })))
               select result;

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Work(DeliveryReceipt held) {
            HashMap<string, FileReceipt> completed = held.Indexed;
            return toSeq(plan.Files.AsEnumerable().Where(file => !completed.ContainsKey(file.DisplayName))
                .GroupBy(static file => file is PlannedFile.Print print ? Some((print.View, print.Moment, print.SavedAt, print.Time)) : None))
                .FoldM((Progress: held, Failures: Seq<Error>()), (state, files) =>
                    files.Key.Match(
                        Some: frame => Printed(state, frame, toSeq(files.OfType<PlannedFile.Print>())),
                        None: () => toSeq(files.OfType<PlannedFile.Auxiliary>()).FoldM(state, (prior, file) =>
                            Write(prior, file.Destination, Fin.Succ<Func<FilePath, IO<Unit>>>(path => FilePublication.Write(path,
                                stream => file.Export.Encoded(doc, plan.Stack, stream, plan.Camera))))))
                    | @catch(Recoverable, error => Failed(state, toSeq(files.Select(static file => file.Destination)), error)));
        }

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Printed((DeliveryReceipt Progress, Seq<Error> Failures) state,
            (Guid View, SequenceNumber Moment, DateTime SavedAt, Option<NodaTime.Duration> Time) frame, Seq<PlannedFile.Print> prints)
            => (from found in KeptFrames.Find(doc, frame.View, frame.Moment.To(), KeptSize.Print, written: Some(frame.SavedAt))
                from graded in use(IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, frame))))
                from print in IO.lift(graded.Print)
                let dated = print with { Time = frame.Time }
                let stack = plan.Grades.Find(frame.View).IfNone(plan.Stack)
                from saved in prints.FoldM(state, (prior, file) => Write(prior, file.Destination, plan.Capture.Targets[file.Index].Staged(dated, stack)
                    .Map(static staged => staged.Write)))
                select saved).Bracket();

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Failed((DeliveryReceipt Progress, Seq<Error> Failures) state, Seq<FilePath> paths, Error error)
            => Of(doc).Write(new Commit<DeliveryReading>(nameof(Refused), current => current with {
                Writing = None,
                Refused = current.Refused.AddOrUpdateRange(paths.Map(path => (path, error))),
            })).Map(_ => (state.Progress, state.Failures.Add(error)));

        static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !DataReason.Fenced.IsCauseOf(error);

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Write((DeliveryReceipt Progress, Seq<Error> Failures) state,
            FilePath target, Fin<Func<FilePath, IO<Unit>>> encoder)
            => (from write in IO.lift(encoder)
                from writing in Of(doc).Write(new Commit<DeliveryReading>(nameof(Writing), current => current with { Writing = Some(target) }))
                let held = state.Progress
                from prepared in store.Run(StagedSet.Prepare(Guid.CreateVersion7(), stage, Seq((Path.GetFileName(target.To()), Path.GetFileName(target.To())))))
                from announced in FilePublication.Write(journal, held with { Pending = Some(prepared) }, DeliveryReceipt.Codec)
                from scratch in IO.lift(FilePath.From(Path.Join(plan.Folder.To(), prepared.Entries[0].StagedKey)))
                from encoded in write(scratch)
                from manifest in store.Run(prepared.Seal(DigestKind.Xxh128))
                from recorded in FilePublication.Write(journal, held with { Pending = Some(manifest) }, DeliveryReceipt.Codec)
                from committed in store.Run(manifest.Commit(condition))
                from receipt in IO.lift(committed.State is StageState.Committed { Receipts: [var published] } ? Fin.Succ(published) :
                    Fault.Of(DataReason.Corrupt, committed))
                let next = held with { Pending = None, Written = held.Written.Add(receipt) }
                from saved in FilePublication.Write(journal, next, DeliveryReceipt.Codec)
                from reported in Of(doc).Write(new Commit<DeliveryReading>(nameof(Written), current => current with {
                    Writing = None,
                    Active = Some((next.Written.Count, plan.Files.Count)),
                    Written = current.Written.AddOrUpdate(target, receipt.ByteCount),
                }))
                from callback in onWritten.Traverse(report => report(target, receipt.ByteCount)).As()
                select (Progress: next, state.Failures))
               | @catch(Recoverable, error => Failed(state, [target], error));
    }

    private static DeliveryPlan Read(DeliveryPlan plan, DeliveryReceipt receipt) {
        HashMap<string, FileReceipt> indexed = receipt.Indexed;
        return plan with {
            Files = plan.Files.Map(file => file with {
                WrittenBytes = indexed.Find(file.DisplayName).Map(static saved => saved.ByteCount),
            }).Strict(),
        };
    }

    private static HashMap<FilePath, long> Measured(DeliveryPlan plan) => toHashMap(plan.Files.Choose(static file => file.WrittenBytes.Map(bytes => (file.Destination, bytes))));

    private static IO<Unit> Changed(RhinoDoc doc, DeliveryPlan plan, Option<(int Done, int Total)> active, Option<Error> failure = default)
        => Of(doc).Write(new Commit<DeliveryReading>(nameof(DeliveryPlan), current =>
            new DeliveryReading(active, Measured(plan), Some(plan.Folder), failure) {
                Plan = Some(plan),
                Refused = failure.IsSome && current.Plan.Exists(prior => prior.Key == plan.Key) ? current.Refused : [],
            }));
}

internal sealed record OutputEdit(OutputCapture Capture, int Current) {
    private Option<OutputTarget> Target => Capture.Targets.At(Current);

    internal Fin<OutputEdit> Edited(OutputTarget target)
        => Target.ToFin(Fault.Of(DarkroomReason.Missing, Current)).Map(_ => this with {
            Capture = Capture with {
                Targets = Capture.Targets.Take(Current).Add(target) + Capture.Targets.Skip(Current + 1),
            },
        });

    // --- [ROWS]

    public static Func<OutputEdit, Seq<Property<OutputEdit>>> Properties { get; } = static edit => [
        Property.Of(static (OutputEdit held) => held.Capture.Folder),
        Property.Of(static (OutputEdit held) => held.Capture.Stem),
        Property.Of(static (OutputEdit held) => held.Capture.Overwrite),
        Property.Of(static (OutputEdit held) => held.Capture.ExportLut),
        Property.Of(static (OutputEdit held) => held.Capture.ExportStMap),
        .. edit.Target.ToSeq().Bind(static target => target switch {
            OutputTarget.Png => Lifted<OutputTarget.Png>(),
            OutputTarget.Tiff => Lifted<OutputTarget.Tiff>(),
            OutputTarget.Exr => Lifted<OutputTarget.Exr>(),
            OutputTarget.Dng => Lifted<OutputTarget.Dng>(),
            OutputTarget.Layered => Lifted<OutputTarget.Layered>(),
            OutputTarget.Jpeg => Lifted<OutputTarget.Jpeg>(),
            OutputTarget.GainMap => Lifted<OutputTarget.GainMap>(),
            OutputTarget.Heic => Lifted<OutputTarget.Heic>(),
            OutputTarget.Bmp => Lifted<OutputTarget.Bmp>(),
            OutputTarget.Targa => Lifted<OutputTarget.Targa>(),
        }),
    ];

    public static Seq<Command<OutputEdit>> Commands(RhinoDoc doc)
        => [
        new Offer<OutputEdit, OutputTarget>(static _ => OutputTarget.Offered, static (edit, target) => new OutputEdit(edit.Capture.Added(target), edit.Capture.Targets.Count)) {
            Name = "Add",
        },
        new Offer<OutputEdit, int>(static edit => toSeq(Range(1, edit.Capture.Targets.Count)), static (edit, index) => edit with { Current = index - 1 }) { Name = "Target" },
        new Offer<OutputEdit, NameField>(static _ => toSeq(NameField.Items), static (edit, field) => edit with {
            Capture = edit.Capture with {
                Naming = edit.Capture.Naming.Exists(held => held == field) switch {
                    true => edit.Capture.Naming.Filter(held => held != field),
                    false => edit.Capture.Naming.Add(field),
                },
            },
        }) { Name = "Name" },
        new Offer<OutputEdit, OutputTarget>(static _ => OutputTarget.Offered,
            static (edit, kind) => edit.Target.ToFin(Fault.Of(DarkroomReason.Missing, edit.Current)).Bind(target => edit.Edited(target.Retyped(kind)))) { Name = "Format" },
        new Update<OutputEdit>(static edit => edit.Target.ToFin(Fault.Of(DarkroomReason.Missing, edit.Current)).Map(_ => new OutputEdit(
            edit.Capture with { Targets = edit.Capture.Targets.Take(edit.Current) + edit.Capture.Targets.Skip(edit.Current + 1) }, int.Max(edit.Current - 1, 0)))) {
            Name = "Remove",
        },
        Row.Choose<OutputEdit, LayeredMode>(nameof(LayeredMode), static edit => edit.Target.Exists(static target => target is OutputTarget.Layered)
                ? toSeq(LayeredMode.Items) : [],
            static (edit, mode) => edit.Target.Match(
                Some: target => target is OutputTarget.Layered layered ? edit.Edited(layered with { Mode = mode }) : edit,
                None: () => edit)),
        Row.Run<OutputEdit>("Deliver", edit =>
            from rooms in DarkroomState.Of(doc).Read
            from room in IO.lift(rooms.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(DarkroomState))))
            from plan in DeliveryPlan.Of(room with { Queue = room.Queue with { Output = edit.Capture } })
            from delivered in DeliveryReading.Publish(doc, plan)
            from told in DeliveryReading.Reported(doc, delivered)
            select unit),
        Row.Run<OutputEdit>("ExportLut", _ => new OutputExport.Lut(new EffectLut()).Run(doc)),
        Row.Run<OutputEdit>("ExportStMap", _ => new OutputExport.StMap().Run(doc)),
    ];

    private static Seq<Property<OutputEdit>> Lifted<TCase>() where TCase : OutputTarget => Property.Derived<TCase>().Choose(static property => property.Open(new CaseProperty<TCase>(property)));
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed record CaseProperty<TCase>(Property<TCase> Property) : IShapeReader<Option<Property<OutputEdit>>> where TCase : OutputTarget {
    public Option<Property<OutputEdit>> Read<T>() where T : notnull
        => Conversions.Cast<Property<TCase, T>>(Property).ToOption().Map(Property<OutputEdit> (typed) => typed.Under<OutputEdit>(
            static edit => edit.Capture.Targets.At(edit.Current).Bind(static target => Optional(target as TCase)),
            static (edit, held) => edit.Edited(held)));
}
