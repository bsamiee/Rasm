using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;
using System.Threading.Channels;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Mounting;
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
            .Map(static rows => {
                HashMap<FileExtension, int> first = toHashMap(rows.Map((row, index) => (row.Extension, index)).DistinctBy(static row => row.Extension));
                return rows.Map((row, index) => (row.Target, row.Extension, Parts: first[row.Extension] == index
                    ? Seq<NamePart>() : Seq(NamePart.Ordinal(index + 1)))).Strict();
            });

    public OutputCapture Added(OutputTarget target) => this with { Targets = Targets.Add(target) };

    // --- [FILES]

    public IO<(Option<FilePath> Document, Func<QueuedRender, Fin<FileOutput>> Name)> Scoped(
        RhinoDoc doc, LookLibrary looks, Option<Guid> activeLook, EffectChain docStack, Option<LocalDate> date = default, Option<FilePath> original = default,
        Option<(string Path, string Name)> location = default)
        => from model in location.Match(Some: IO.pure, None: () => IO.lift(() => (doc.Path, doc.Name)).OnMainThread)
           from document in IO.lift(original.Map(static path => Fin.Succ(Some(path)))
               .IfNone(() => Conversions.Present(model.Path).Traverse(static path => FilePath.From(path)).As()))
           let today = date.IfNone(() => DarkroomPlugIn.Today)
           let project = Naming.Exists(static field => field == NameField.Project)
           let namedLook = Naming.Exists(static field => field == NameField.Look)
           select (Document: document, Name: (Func<QueuedRender, Fin<FileOutput>>)(entry => {
               Option<string> look = namedLook ? entry.LookName(looks, activeLook, docStack) : None;
               return Naming.Choose(field => field.Text(entry.Label, look, today)).Traverse(static text => NamePart.From(text)).As()
                   .Bind(scope => (Stem, project, scope) switch {
                       (Stem.DocumentName, false, [var first, ..]) => Output with { Stem = new Stem.Literal(first), Scope = scope.Tail },
                       (Stem.DocumentName, _, _) =>
                           from part in document.IsSome ? Stem.Of(document) : Conversions.Present(model.Name)
                               .ToFin(Fault.Of(DarkroomReason.Missing, nameof(RhinoDoc.Name))).Bind(NamePart.From)
                           select Output with { Stem = new Stem.Literal(part), Scope = scope },
                       (Stem.Literal, _, _) => Output with { Scope = scope },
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
            | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled),
                error => IO.pure((Print: print, Written: Fin.Fail<Seq<FilePath>>(error)))));

    // --- [COMMANDS]

    public static CommandDefinition Command { get; } = new("DarkroomOutput", new CommandInput.Document(static run =>
        from queue in RenderQueue.Read(run.Document)
        from capture in (Stages.Edit(new OutputEdit(queue.Output, 0), DarkroomWords.Write(LocalText.Culture, "Files.Targets"), static edit => edit.Capture)
            with { PropertiesAt = Some(OutputEdit.Properties), Commands = OutputEdit.Commands(run.Document) }).Ask(run.Document)
        from written in RenderQueue.Of(run.Document).Write(new Commit<RenderQueue>(nameof(RenderQueue.Output), held => held with { Output = capture }))
        select written));
}

internal closed record PlannedFile(FilePath Destination, long EstimatedBytes) {
    internal sealed record Print(KeptGeneration Source, int Index, FilePath Destination, long EstimatedBytes)
        : PlannedFile(Destination, EstimatedBytes) {
        public Guid View => Source.Entry;
        public SequenceNumber Moment => Source.Moment;
        internal Option<NodaTime.Duration> LegacyTime { get; init; }
        public Option<double> PrintDensity { get; init; }
        public Option<PixelExtent> Extent { get; init; }
        public UnitSystem PrintUnit { get; init; }
        public Option<Seq<RenderChannel>> Channels { get; init; }
    }

    internal sealed record Auxiliary(OutputExport Export, FilePath Destination, long EstimatedBytes) : PlannedFile(Destination, EstimatedBytes) {
        public Option<KeptGeneration> LensFrame { get; init; }
        public Option<CameraView> Camera { get; init; }
        public Option<Rectangle> Region { get; init; }

        public IO<Unit> Encoded(RhinoDoc doc, DeliveryPlan plan, Stream stream)
            => IO.lift(LensFrame.Map(frame => plan.Grade(frame.Entry)).IfNone(() => plan.Stack))
                .Bind(grade => Export.Encoded(doc, grade, stream, Camera, window: Region));
    }

    public Option<Guid> Entry => this is Print print ? Some(print.View) : None;
    public Option<int> Target => this is Print print ? Some(print.Index) : None;
    internal Option<KeptGeneration> Frame => this switch {
        Print print => Some(print.Source),
        Auxiliary auxiliary => auxiliary.LensFrame,
    };
    public string DisplayName => Path.GetFileName(Destination.To());
    public Option<long> WrittenBytes { get; init; }
}

internal sealed record DeliveryPlan(Seq<PlannedFile> Files, long FreeBytes, FolderPath Folder) {
    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();

    private static readonly StoreCodec<EffectChain> s_chain = EffectCatalog.Standard.Info;
    private static readonly ICache<KeptGeneration, FrameInfo> s_frames = new ConcurrentLruBuilder<KeptGeneration, FrameInfo>().Build();

    public long TotalBytes => long.CreateSaturating(Files.Map(static file => (Int128)file.WrittenBytes.IfNone(file.EstimatedBytes)).Sum());

    internal required Guid Key { get; init; }
    internal Guid ConfigKey { get; init; }
    internal required OutputCapture Capture { get; init; }
    internal required HashMap<Guid, Fin<EffectChain>> Grades { get; init; }
    internal HashSet<Guid> FrozenGrades { get; init; }
    internal required EffectChain Stack { get; init; }
    internal required LocalDate Date { get; init; }
    internal required Seq<(NamePart Stem, OutputName Name)> Names { get; init; }
    internal int Unmapped { get; init; }
    internal Option<WorkId> Run { get; init; }
    internal Option<Host> PrintHost { get; init; }

    internal Fin<EffectChain> Grade(Guid entry) => Grades.Find(entry).IfNone(() => Stack);

    internal sealed record Host((string Path, string Name) Location, (double Density, UnitSystem Unit) Print) {
        internal Option<Fin<CameraView>> MapCamera { get; init; }

        internal static IO<Host> Read(RhinoDoc doc, bool readMapCamera = false)
            => from host in RenderSettingsSource.Read(doc, settings => IO.lift(() => new Host((doc.Path, doc.Name), (settings.ImageDpi, settings.ImageUnitSystem))))
               from camera in Conversions.Present(readMapCamera, doc).Traverse(held => OutputExport.MapCamera(held).Try().runFin.As()).As()
               select host with { MapCamera = camera };
    }

    private sealed record FrameInfo(Option<CameraView> Camera, Option<Rectangle> Region, Option<Seq<RenderChannel>> Channels) {
        internal Option<PixelExtent> Extent => (Region.Map(static region => region.Size) || Camera.Map(static view => view.Pixels))
            .Bind(static size => PixelExtent.Validated(size.Width, size.Height).ToOption());
    }

    private sealed record KeptPrint(QueuedRender Entry, Seq<(KeptGeneration Saved, Option<FrameInfo> Info)> Frames);

    private sealed record Quote((NamePart Stem, OutputName Name) Name, Func<FilePath, PlannedFile> File);

    private sealed record PrintNames(NamePart Stem, FileOutput Output, bool Series) {
        internal static Fin<PrintNames> Of(QueuedRender entry, (Option<FilePath> Document, Func<QueuedRender, Fin<FileOutput>> Name) naming)
            => from output in naming.Name(entry)
               from stem in output.Stem.Of(naming.Document)
               select new PrintNames(stem, output, entry.Series.IsSome);

        internal (NamePart Stem, OutputName Name) At(SequenceNumber moment, Seq<NamePart> parts, FileExtension extension)
            => (Stem, new(Output.Scope, Output.Version, parts, Conversions.Present(Series, moment), extension));

        internal (NamePart Stem, OutputName Name) Lens(SequenceNumber moment)
            => (Stem, LensName(Output, Conversions.Present(Series, moment)));
    }

    private static IO<Option<FrameInfo>> Frame(KeptGeneration saved)
        => IO.lift(() => s_frames.TryGet(saved, out FrameInfo? metadata) ? Optional(metadata) : None)
            .Bind(held => held.Map(static info => IO.pure(Some(info))).IfNone(() => KeptFrames.Metadata<FrameInfo>(saved, KeptSize.Print, static file =>
                from camera in KeptFrames.Field<CameraView>(file, nameof(CameraView))
                from region in KeptFrames.Field<Rectangle>(file, nameof(RenderSession.DataWindow))
                from guides in KeptFrames.Field<Seq<GuideRole>>(file, nameof(GuideRole))
                select new FrameInfo(camera, region, guides.Map(static roles => roles.Map<RenderChannel>(static role => role.Channel).Strict())))
                .Map(found => found.Map(info => s_frames.GetOrAdd(saved, static (_, loaded) => loaded, info)))))
            | @catch(static error => error.IsExpected && !error.IsCancellation && !error.Is(Errors.Cancelled),
                static error => IO.lift(() => Session.Failed(error)).Map(Option<FrameInfo>.None));

    private static IO<Seq<KeptGeneration>> Kept(QueuedRender entry, Option<HashSet<SequenceNumber>> selected,
        Option<HashMap<int, KeptGeneration>> pinned)
        => pinned.Map(saved => IO.pure(toSeq(saved.Values.OrderBy(static frame => frame.Moment.To()))))
            .IfNone(() => entry.Series.IsSome ? KeptFrames.Index(entry.Id) : KeptFrames.At(entry.Id, 0).Map(static written => written.ToSeq()))
            .Map(moments => moments.Filter(frame => selected.Map(positions => positions.Contains(frame.Moment))
                .IfNone(pinned.IsSome || frame.Moment.To() < entry.Frames)).Strict());

    // --- [PLANNING]

    public static IO<DeliveryPlan> Of(DarkroomState room) {
        Option<WorkItem<QueueJob, QueueProgress>> work = RunOf(room);
        return For(room.Document, room.Queue.Output, room.Looks, room.ActiveLook, room.Stack, room.Deliverable.Strict(),
            pinned: room.UsesRunPrints ? Some(room.Run.Committed) : None,
            capturedGrades: room.UsesRunPrints ? room.Run.Grades : [])
            .Map(plan => plan with { Run = work.Map(static item => item.Id) });
    }

    internal static Option<WorkItem<QueueJob, QueueProgress>> RunOf(DarkroomState room)
        => room.Run.Work.Filter(_ => room.UsesRunPrints);

    internal static IO<DeliveryPlan> For(RhinoDoc doc, OutputCapture capture, LookLibrary looks, Option<Guid> activeLook, EffectChain stack, Seq<QueuedRender> prints,
        HashMap<Guid, HashSet<SequenceNumber>> included = default, Option<LocalDate> dated = default, Option<FilePath> original = default,
        Option<HashMap<Guid, HashMap<int, KeptGeneration>>> pinned = default, HashMap<Guid, EncodedBytes> capturedGrades = default, Option<Host> host = default)
        => from date in IO.lift(() => dated.IfNone(() => DarkroomPlugIn.Today))
           from setting in host.Match(Some: IO.pure, None: () => Host.Read(doc))
           let frozen = toHashMap(prints.Choose(entry => capturedGrades.Find(entry.Id).Map(bytes => (entry.Id, s_chain.Decode(bytes)))))
           from naming in capture.Scoped(doc, looks, activeLook, stack, Some(date), original, Some(setting.Location))
           let document = naming.Document
           from folder in IO.lift(capture.Folder.Of(document))
           from free in Space(folder)
           from parts in IO.lift(capture.Parts)
           let printSettings = setting.Print
           let grades = toHashMap(prints.Map(entry => (entry.Id, frozen.Find(entry.Id).IfNone(() => looks.Resolve(entry.Look, stack)))))
           from kept in prints.MapM<KeptPrint>(entry =>
               from moments in Kept(entry, included.Find(entry.Id), pinned.Map(index => index.Find(entry.Id).IfNone([])))
               from frames in moments.MapM<(KeptGeneration Saved, Option<FrameInfo> Info)>(static saved => Frame(saved).Map(info => (Saved: saved, Info: info)))
               select new KeptPrint(entry, frames))
           let ready = kept.Filter(static row => !row.Frames.IsEmpty).Strict()
           from camera in capture.ExportStMap && prints.IsEmpty && pinned.IsNone
               ? setting.MapCamera.Match(Some: IO.lift, None: () => OutputExport.MapCamera(doc)).Map(Some)
               : IO.pure(Option<CameraView>.None)
           from quotes in IO.lift(ready.Traverse(row => PrintNames.Of(row.Entry, naming)
               .Map(named => (row.Entry, Files: QuotedFiles(row, named, parts, grades.Find(row.Entry.Id).Bind(static result => result.ToOption()),
                   stack, printSettings, capture.ExportStMap)))).As())
           from extras in IO.lift(Auxiliary(capture, document, camera.Filter(view => OutputExport.HasLensMap(view, stack))))
           let requested = (quotes.Bind(static row => row.Files) + extras).Strict()
           let names = requested.Map(static row => row.Name).Strict()
           let represented = quotes.Filter(static row => !row.Files.IsEmpty).Map(static row => row.Entry)
           from config in IO.lift(ConfigOf(capture, document, represented, grades, stack, names))
           from key in IO.lift(KeyOf(config, camera, ready.Map(static row => row.Frames.Map(static frame => frame.Saved)), printSettings.Density, printSettings.Unit))
           from journal in DeliveryReceipt.Located(key)
           from received in FilePublication.Read(journal, DeliveryReceipt.Codec)
           from paths in Paths(folder, capture.Output, names, received)
           from saved in received.Filter(static receipt => !receipt.Written.IsEmpty || receipt.Pending.Exists(static held => !held.Receipts.IsEmpty))
               .Map(receipt => new FolderAddress(folder).Use(IO.lift(static () => DarkroomPlugIn.Now),
                   store => receipt.Confirmed(store, receipt.Pending.Map(static held => held.Receipts).IfNone([]))))
               .IfNone(static () => IO.pure(Seq<FileReceipt>()))
           let files = requested.Zip(paths).Map(static row => row.First.File(row.Second)).Strict()
           select new DeliveryPlan(files, free, folder) {
               Capture = capture, Key = key, ConfigKey = config, Stack = stack, Grades = grades, Date = date, Names = names,
               PrintHost = Some(setting),
               FrozenGrades = toHashSet(frozen.Keys),
               Unmapped = capture.ExportStMap ? (prints.IsEmpty && pinned.IsNone ? 1 : ready.Sum(static row => row.Frames.Count))
                   - files.Count(static file => file is PlannedFile.Auxiliary { Export: OutputExport.StMap }) : 0,
           }.Measured(saved);

    private static Seq<Quote> QuotedFiles(KeptPrint row, PrintNames named, Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts,
        Option<EffectChain> grade, EffectChain stack, (double Density, UnitSystem Unit) printSettings, bool lensMap) {
        Option<double> density = row.Entry.PrintDensity || Conversions.Present(printSettings.Density is > 0d and < double.PositiveInfinity, printSettings.Density);
        Option<RenderSize.Fixed> fixedSize = Optional(row.Entry.Size as RenderSize.Fixed);
        UnitSystem unit = fixedSize.Bind(static size => size.Print).Map(static print => print.Unit).IfNone(printSettings.Unit);
        return row.Frames.Bind(frame => {
            SequenceNumber moment = frame.Saved.Moment;
            Option<PixelExtent> extent = frame.Info.Bind(static info => info.Extent) || fixedSize
                .Bind(static size => PixelExtent.Validated(size.Pixels.Width, size.Pixels.Height).ToOption());
            Option<Seq<RenderChannel>> channels = frame.Info.Bind(static info => info.Channels);
            return parts.Map((part, index) => new Quote(named.At(moment, part.Parts, part.Extension), path =>
                new PlannedFile.Print(frame.Saved, index, path, extent.Map(size => part.Target.EstimatedBytes(size, grade.IfNone(stack), channels)).IfNone(0L)) {
                    LegacyTime = row.Entry.Series.Map(series => NodaTime.Duration.FromSeconds(moment.To() / series.Rate)),
                    PrintDensity = density, PrintUnit = unit, Extent = extent, Channels = channels,
                })) + (lensMap ? grade.Bind(look => frame.Info.Bind(static info => info.Camera).Filter(view => OutputExport.HasLensMap(view, look)))
                    .Map(view => LensQuote(named.Lens(moment), view, frame.Info.Bind(static info => info.Region), Some(frame.Saved))).ToSeq() : []);
        }).Strict();
    }

    internal static Fin<string> RelativeKey(FolderPath folder, FilePath path) {
        string relative = Path.GetRelativePath(folder.To(), path.To()).Replace(Path.DirectorySeparatorChar, '/').Replace(Path.AltDirectorySeparatorChar, '/');
        return from segments in FolderPath.RelativeSegments(relative)
               from resolved in folder.File(segments)
               from contained in Fault.Unless(resolved == path, StorageReason.Invalid, (Folder: folder, Path: path))
               select string.Join('/', segments.Map(static part => part.To()));
    }

    internal DeliveryPlan Measured(Seq<FileReceipt> written) {
        HashMap<string, long> sizes = toHashMap(written.Map(static receipt => (receipt.Key, receipt.ByteCount)));
        return this with {
            Files = Files.Map(file => file with { WrittenBytes = RelativeKey(Folder, file.Destination).ToOption().Bind(sizes.Find) }).Strict(),
        };
    }

    internal IO<DeliveryPlan> Placed(Option<DeliveryReceipt> stored)
        => Paths(Folder, Capture.Output, Names, stored)
            .Map(paths => this with { Files = Files.Zip(paths).Map(static row => row.First with { Destination = row.Second }).Strict() });

    internal static IO<Unit> Verify(RhinoDoc doc, DeliveryPlan plan, RenderQueue queue, LookLibrary looks, Option<Guid> activeLook, EffectChain stack) {
        Seq<Guid> views = plan.Files.Choose(static file => file.Frame.Map(static frame => frame.Entry)).Distinct().Strict();
        HashMap<Guid, QueuedRender> planned = toHashMap(queue.Entries.Map(static entry => (entry.Id, entry)));
        Seq<QueuedRender> entries = views.Choose(planned.Find).Strict();
        return from host in Host.Read(doc)
               from naming in queue.Output.Scoped(doc, looks, activeLook, stack, Some(plan.Date), location: Some(host.Location))
               let document = naming.Document
               from folder in IO.lift(queue.Output.Folder.Of(document))
               from parts in IO.lift(queue.Output.Parts)
               from accepted in IO.lift(Fault.Unless(folder == plan.Folder && entries.Count == views.Count && queue.Output == plan.Capture
                   && plan.PrintHost.ForAll(setting => setting.Print == host.Print),
                   RhinoReason.Mismatched, nameof(DeliveryPlan)))
               let grades = toHashMap(entries.Map(entry => (entry.Id, plan.FrozenGrades.Contains(entry.Id)
                   ? plan.Grade(entry.Id) : looks.Resolve(entry.Look, stack))))
               from named in IO.lift(entries.Traverse(entry => PrintNames.Of(entry, naming).Map(names => (entry.Id, names))).As().Map(static rows => toHashMap(rows)))
               let names = plan.Files.Zip(plan.Names).Map(row => (from frame in row.First.Frame
                                                                  from entry in named.Find(frame.Entry)
                                                                  select row.First.Target.Map(index => entry.At(frame.Moment, parts[index].Parts, parts[index].Extension))
                                                                      .IfNone(() => entry.Lens(frame.Moment))).IfNone(row.Second)).Strict()
               from config in IO.lift(ConfigOf(queue.Output, document, entries, grades, stack, names))
               from valid in IO.lift(Fault.Unless(config == plan.ConfigKey, RhinoReason.Mismatched, nameof(DeliveryPlan)))
               select unit;
    }

    private static Fin<Guid> ConfigOf(OutputCapture capture, Option<FilePath> document, Seq<QueuedRender> entries,
        HashMap<Guid, Fin<EffectChain>> grades, EffectChain stack, Seq<(NamePart Stem, OutputName Name)> names)
        => from config in QueueJob.Codec.Encode(new QueueJob(document, 0u, entries, capture, 0))
           from preset in Conversions.Present(capture.ExportLut || (capture.ExportStMap && entries.IsEmpty), stack).Traverse(s_chain.Encode).As()
           from looks in EncodedGrades(capture, entries, grades)
           select ContentKeys.Of(nameof(DeliveryPlan), hash => ContentKeys.Bytes(hash, config.Bytes.Span)
               .Rows(preset.ToSeq(), static (content, row) => ContentKeys.Bytes(content, row.Bytes.Span))
               .Rows(looks, static (content, row) => content.Rows(row.ToSeq(), static (stored, grade) => ContentKeys.Bytes(stored, grade.Bytes.Span)))
               .Rows(names, static (content, row) => content.Text(row.Stem.To()).Text(row.Name.Extension.To())
                   .Rows(row.Name.Scope, static (scope, part) => scope.Text(part.To()))
                   .Rows(row.Name.Parts, static (parts, part) => parts.Text(part.To()))
                   .Rows(row.Name.Number.ToSeq(), static (number, part) => ContentKeys.Integer(number, part.To())))).Id;

    private static Fin<Seq<Option<EncodedBytes>>> EncodedGrades(OutputCapture capture, Seq<QueuedRender> entries, HashMap<Guid, Fin<EffectChain>> grades)
        => capture.ExportStMap || capture.Targets.Exists(static target => target.UsesGrade)
            ? entries.Traverse(entry => grades.Find(entry.Id).Bind(static grade => grade.ToOption()).Traverse(s_chain.Encode).As()).As()
            : Seq<Option<EncodedBytes>>();

    private static Fin<Guid> KeyOf(Guid config, Option<CameraView> camera, Seq<Seq<KeptGeneration>> moments, double density, UnitSystem unit)
        => camera.Traverse(static value => s_camera.Encode(value)).As()
            .Map(view => ContentKeys.Of(nameof(DeliveryPlan), hash => ContentKeys.Integer(ContentKeys.Id(hash, config).Number(density), (int)unit)
                .Rows(view.ToSeq(), static (content, row) => ContentKeys.Bytes(content, row.Bytes.Span))
                .Rows(moments, static (content, row) => content.Rows(row,
                    static (frames, frame) => ContentKeys.Integer(ContentKeys.Integer(ContentKeys.Integer(ContentKeys.Id(frames, frame.Entry),
                        frame.Moment.To()), frame.Generation), frame.Written.Ticks)))).Id);

    private static Fin<Seq<Quote>> Auxiliary(
        OutputCapture capture, Option<FilePath> document, Option<CameraView> camera) {
        FileOutput output = capture.Output;
        EffectLut table = new();
        OutputExport.Lut lut = new(table);
        return !capture.ExportLut && camera.IsNone ? Seq<Quote>() :
            output.Stem.Of(document).Bind(stem => lut.Extension.ToFin(Fault.Of(DarkroomReason.Missing, lut)).Map(extension =>
                Conversions.Present(capture.ExportLut, new Quote((stem, new OutputName([], output.Version, [NamePart.Create("look")], None, extension)),
                    path => new PlannedFile.Auxiliary(lut, path, (long)table.Size * table.Size * table.Size * 3 * 12))).ToSeq()
                + camera.Map(view => LensQuote((stem, LensName(output, None)), view)).ToSeq()));
    }

    private static OutputName LensName(FileOutput output, Option<SequenceNumber> number)
        => new(output.Scope, output.Version, [NamePart.Create("lens")], number, OutputTarget.Exr.Suffix);

    private static Quote LensQuote(
        (NamePart Stem, OutputName Name) name, CameraView camera, Option<Rectangle> region = default, Option<KeptGeneration> frame = default) {
        Size extent = region.Map(static held => held.Size).IfNone(camera.Pixels);
        return new Quote(name, path => new PlannedFile.Auxiliary(new OutputExport.StMap(), path,
            long.CreateSaturating((Int128)extent.Width * extent.Height * 4 * sizeof(float))) { Camera = Some(camera), Region = region, LensFrame = frame });
    }

    private static IO<Seq<FilePath>> Paths(FolderPath folder, FileOutput output, Seq<(NamePart Stem, OutputName Name)> names, Option<DeliveryReceipt> stored)
        => stored.Match(
            Some: receipt => IO.lift(Fault.Unless(receipt.Paths.Count == names.Count && receipt.Paths.ForAll(path => RelativeKey(folder, path).IsSucc),
                StorageReason.Corrupt, receipt.Paths).Map(_ => receipt.Paths)),
            None: () => OutputName.Plan(folder, names, output.Convention, output.Mode).Map(static rows => rows.Map(static row => row.Path).Strict()));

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

    private static IO<Option<DeliveryReceipt>> Opened(FileInfo file)
        => IO.lift(FilePath.From(file.FullName)).Bind(static path => FilePublication.Read(path, Codec))
           | @catch(static error => error.IsExpected && !error.IsCancellation && !error.Is(Errors.Cancelled),
               static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<DeliveryReceipt>.None));

    internal IO<Seq<FileReceipt>> Confirmed(Rasm.Storage.Store store, Seq<FileReceipt> recovered = default)
        => (recovered + Written).Distinct()
            .MapM(receipt => store.Run(receipt.Confirm()).Map(found => Conversions.Present(found, receipt)))
            .Map(static rows => toSeq(rows.Somes().DistinctBy(static receipt => receipt.Key, StringComparer.Ordinal)).Strict());

    [JsonIgnore]
    internal HashMap<string, FileReceipt> Indexed => toHashMap(Written.Map(static receipt => (receipt.Key, receipt)));
}

internal sealed record DeliveryReading(Option<(int Done, int Total)> Active, HashMap<FilePath, long> Written, Option<FolderPath> Folder, Option<Error> Failure) {

    // --- [STATE]

    private sealed class DeliverySession {
        internal Channel<Unit> Gate { get; } = Channel.CreateBounded<Unit>(1);
        internal StateSource<DeliveryReading> Source { get; } = StateSource.Held(Idle);
        internal Atom<Planning> Preview { get; } = Atom(new Planning());
        internal Conduit<Unit, Unit> Requests { get; } = Conduit.make(Buffer<Unit>.Newest(1));
        internal Conduit<Unit, Unit> FolderRequests { get; } = Conduit.make(Buffer<Unit>.Newest(1));
    }

    private sealed record Planning {
        internal Option<Key> Page { get; init; }
        internal Option<Request> Requested { get; init; }
        internal Option<DeliveryReading> Quoted { get; init; }
        internal Option<Seq<FolderPath>> Folders { get; init; }
    }

    private sealed record Request(OutputCapture Capture, Seq<QueuedRender> Prints, EffectChain Stack, LookLibrary Looks, Option<Guid> ActiveLook,
        Option<HashMap<Guid, HashMap<int, KeptGeneration>>> Pinned, HashMap<Guid, EncodedBytes> Grades, DeliveryPlan.Host Host,
        Seq<(Guid Entry, Option<long> Revision)> Generations, Option<LocalDate> Dated, Option<WorkId> Run, long Publication) {

        internal static Request Of(DarkroomState room, Seq<QueuedRender> prints, DeliveryPlan.Host host) {
            OutputCapture capture = room.Queue.Output;
            bool retained = room.UsesRunPrints;
            Option<HashMap<Guid, HashMap<int, KeptGeneration>>> pinned = retained ? Some(room.Run.Committed) : None;
            Option<WorkItem<QueueJob, QueueProgress>> work = DeliveryPlan.RunOf(room);
            HashMap<Guid, EncodedBytes> grades = retained ? room.Run.Grades : [];
            bool named = capture.Naming.Exists(static field => field == NameField.Look);
            bool liveMap = capture.ExportStMap && prints.IsEmpty && pinned.IsNone;
            bool live = prints.Exists(print => !grades.ContainsKey(print.Id));
            bool currentGrade = live && (capture.ExportStMap || capture.Targets.Exists(static target => target.UsesGrade));
            return new(capture, prints, capture.ExportLut || liveMap || currentGrade || named ? room.Stack : EffectChain.Empty,
                currentGrade || named ? room.Looks : LookLibrary.Empty, named ? room.ActiveLook : None, pinned, grades, host,
                pinned.IsSome ? [] : prints.Map(static print => (print.Id, KeptFrames.Revision(print.Id))).Strict(),
                capture.Naming.Exists(static field => field == NameField.Date) ? Some(DarkroomPlugIn.Today) : None,
                work.Map(static item => item.Id), room.Delivery.Revision);
        }

        internal IO<DeliveryPlan> Build(RhinoDoc doc) => DeliveryPlan.For(doc, Capture, Looks, ActiveLook, Stack, Prints,
            pinned: Pinned, capturedGrades: Grades, dated: Dated, host: Some(Host)).Map(plan => plan with { Run = Run });
    }

    private static readonly ConditionalWeakTable<RhinoDoc, DeliverySession> s_sessions = [];
    private static readonly NamePart s_delivery = NamePart.Create(nameof(DeliveryPlan));

    public static DeliveryReading Idle { get; } = new(None, [], None, None);
    public Option<DeliveryPlan> Plan { get; init; }
    public Option<FilePath> Writing { get; init; }
    public HashMap<FilePath, Error> Refused { get; init; }
    public Seq<FolderPath> Recent { get; init; }
    private long Revision { get; init; }

    public static StateSource<DeliveryReading> Of(RhinoDoc doc) => s_sessions.GetOrCreateValue(doc).Source;

    internal static Source<Unit> Changed(RhinoDoc doc)
        => HostEvent.Of(s_sessions.GetOrCreateValue(doc).Preview)
            .Distinct(static _ => unit, static state => (state.Page, state.Quoted, state.Folders)).Signal().Feed;

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> session) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        IO<Unit> demand = from shown in session.Read
                          let page = shown.Filter(static view => !view.Hidden && view.Panel != PanelState.Closed && view.Panel != PanelState.Collapsed
                              && (view.Tool == DarkroomInterface.Files || view.Tool == DarkroomInterface.Views)).Map(static view => view.Tool)
                          from prior in live.Preview.ValueIO
                          from changed in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page != page,
                              state with { Page = page, Requested = None, Quoted = None }))
                          let moved = changed.Page != prior.Page
                          from cancelled in when(moved, live.Requests.Post(unit)).As()
                          from history in when(moved && page == Some(DarkroomInterface.Files), live.FolderRequests.Post(unit)).As()
                          select unit;
        Ref<Option<Owned<ForkIO<Unit>>>> work = Ref(Option<Owned<ForkIO<Unit>>>.None);
        return from worker in Scopes.Forked(live.Requests.Source.ReduceIO(unit, (_, _) =>
                   live.Preview.ValueIO.Bind(state => state.Requested.IsSome && state.Quoted.IsNone
                       ? Scopes.Replace(work, Scopes.Forked(Quoted(doc, live))).Map(unit) : Scopes.Clear(work)).Map(static _ => Reduced.Continue(unit))))
               from folders in Scopes.Forked(live.FolderRequests.Source.ReduceIO(unit, (_, _) => Folders(live).Map(static _ => Reduced.Continue(unit))))
               from observing in Scopes.Forked(session.Changed.ReduceIO(unit, (_, _) => demand.Map(static _ => Reduced.Continue(unit))))
               from opened in demand
               select unit;
    }

    public static IO<Unit> Refresh(RhinoDoc doc)
        => from session in IO.lift(() => s_sessions.GetOrCreateValue(doc))
           from cleared in session.Preview.SwapIO(static state => state with { Requested = None, Quoted = None, Folders = None })
           from changed in session.Source.Write(new Commit<DeliveryReading>(nameof(Plan), static current => current.Active.IsNone
               ? Idle with { Revision = current.Revision + 1 } : current))
           from cancelled in session.Requests.Post(unit)
           from folders in session.FolderRequests.Post(unit)
           select unit;

    public bool AllWritten(DeliveryPlan plan) => Plan.ForAll(current => current.Key == plan.Key) && !plan.Files.IsEmpty
        && plan.Files.ForAll(file => Written.ContainsKey(file.Destination));

    internal long Bytes(DeliveryPlan plan) => Active.IsNone ? plan.TotalBytes
        : long.CreateSaturating(plan.Files.Map(file => (Int128)Written.Find(file.Destination).IfNone(file.EstimatedBytes)).Sum());

    internal static IO<DarkroomState> Displayed(DarkroomState room) {
        DeliverySession live = s_sessions.GetOrCreateValue(room.Document);
        return from context in live.Preview.ValueIO
               let demanded = context.Page.Exists(page => page == DarkroomInterface.Files || room.MorningWall)
               from current in (demanded, room.Delivery.Active.IsSome) switch {
                   (false, _) =>
                       from cleared in live.Preview.SwapMaybeIO(state => Conversions.Present(
                           state.Page == context.Page && state.Requested == context.Requested && state.Requested.IsSome,
                           state with { Requested = None, Quoted = None }))
                       from stopped in when(context.Requested.IsSome && cleared.Requested.IsNone, live.Requests.Post(unit)).As()
                       select room with { Delivery = Idle },
                   (true, true) => IO.pure(room with {
                       Delivery = context.Page == Some(DarkroomInterface.Files)
                           || room.Delivery.Plan.Exists(plan => plan.Run.IsSome && plan.Run == room.Run.Work.Map(static work => work.Id)) ? room.Delivery : Idle,
                   }),
                   (true, false) => from prints in IO.lift(() => room.Deliverable.Strict())
                                    from host in DeliveryPlan.Host.Read(room.Document, room.Queue.Output.ExportStMap && prints.IsEmpty && !room.UsesRunPrints)
                                    let request = Request.Of(room, prints, host)
                                    from changed in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page == context.Page && state.Requested != Some(request),
                                        state with { Requested = Some(request), Quoted = None }))
                                    from sent in when(changed.Requested == Some(request) && context.Requested != changed.Requested, live.Requests.Post(unit)).As()
                                    from latest in live.Preview.ValueIO
                                    let quote = latest.Quoted.Filter(_ => latest.Requested == Some(request))
                                    select room with { Delivery = quote.IfNone(Idle) with { Recent = latest.Folders.IfNone([]) } },
               }
               select current;
    }

    private static IO<Unit> Quoted(RhinoDoc doc, DeliverySession live)
        => from state in live.Preview.ValueIO
           from requested in state.Requested.Filter(_ => state.Quoted.IsNone).Traverse(request =>
               from reading in live.Source.Read.Map(static readings => readings.Head.IfNone(Idle))
               from reported in request.Prints.IsEmpty && !request.Capture.ExportLut && !request.Capture.ExportStMap
                   ? IO.pure(Idle)
                   : request.Build(doc).Try().runFin.As().Bind(result => result.Match(
                         Succ: plan => IO.pure((reading.Plan.Exists(prior => prior.Key == plan.Key) ? reading : Idle) with {
                             Plan = Some(plan),
                             Folder = Some(plan.Folder),
                             Written = Measured(plan),
                         }),
                         Fail: static error => error.IsCancellation || error.Is(Errors.Cancelled)
                             ? IO.fail<DeliveryReading>(error) : IO.pure(Idle with { Failure = Some(error) })))
               from stored in live.Preview.SwapMaybeIO(current => Conversions.Present(current.Requested.Exists(held => ReferenceEquals(held, request)),
                   current with { Quoted = Some(reported) }))
               select unit).As()
           select unit;

    private static IO<Unit> Folders(DeliverySession live)
        => from current in live.Preview.ValueIO
           from refreshed in when(current.Page == Some(DarkroomInterface.Files) && current.Folders.IsNone,
               from found in DeliveryReceipt.Folders
                   | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled),
                       static error => IO.lift(() => Session.Failed(error)).Map(Seq<FolderPath>()))
               from available in live.Preview.SwapIO(state => state with { Folders = Some((state.Folders.IfNone([]) + found).Distinct().Strict()) })
               select unit).As()
           select unit;

    // --- [DELIVERY]

    public static IO<Unit> Deliver(RhinoDoc doc, DeliveryPlan plan)
        => from queue in RenderQueue.Read(doc)
           from source in plan.Run.Traverse(id => QueueRun.Reading.State(doc).Read.Bind(run => IO.lift(run.Work.Filter(work => work.Id == id)
               .ToFin(Fault.Of(DarkroomReason.Missing, id)).Map(static work => work.Data.Entries)))).As()
           from current in LookLibrary.ReadWithGrade(doc)
           from valid in DeliveryPlan.Verify(doc, plan, queue with { Entries = source.IfNone(queue.Entries) }, current.Looks, current.Grade.ActiveLook, current.Grade.Stack)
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
           from delivered in (from gate in IO.lift(() => s_sessions.GetOrCreateValue(doc).Gate)
                              from permit in Scopes.Acquired(IO.liftVAsync(() => gate.Writer.WriteAsync(unit, scope.Token).ToUnit()),
                                  _ => IO.lift(() => ignore(gate.Reader.TryRead(out _))))
                              from journal in DeliveryReceipt.Located(plan.Key)
                              from files in FilePublication.Serialized(plan.Folder, s_delivery,
                                  from previous in FilePublication.Read(journal, DeliveryReceipt.Codec)
                                  from placed in plan.Placed(previous)
                                  from published in new FolderAddress(plan.Folder).Use(IO.lift(static () => DarkroomPlugIn.Now),
                                      store => Sending(doc, store, journal, placed, previous, onWritten))
                                  select published)
                              select files).Bracket()
           select delivered;

    private static IO<DeliveryPlan> Sending(RhinoDoc doc, Rasm.Storage.Store store, FilePath journal, DeliveryPlan plan,
        Option<DeliveryReceipt> previous, Option<Func<FilePath, long, IO<Unit>>> onWritten) {
        string stage = plan.Key.ToString("N");
        Option<Precondition> condition = plan.Capture.Overwrite ? None : Some<Precondition>(new Precondition.Absent());
        DeliveryReceipt receipt = previous.IfNone(() => new DeliveryReceipt(plan.Files.Map(static file => file.Destination), [], None));
        return
               from recovered in store.Run(StagedSet.Recover(stage, NodaTime.Duration.Zero, condition))
               from pending in receipt.Pending.Filter(held => !string.Equals(held.StagePrefix, stage, StringComparison.Ordinal))
                   .Traverse(held => store.Run(held.Recover(condition))).As()
               from confirmed in receipt.Confirmed(store,
                   recovered.Bind(static held => held.Receipts)
                   + pending.Flatten().Map(static held => held.Receipts).IfNone([])
                   + receipt.Pending.Map(static held => held.Receipts).IfNone([]))
               let existing = receipt with { Pending = None, Written = confirmed }
               from resumed in FilePublication.Write(journal, existing, DeliveryReceipt.Codec)
               from result in ((from started in Changed(doc, plan.Measured(existing.Written), Some((confirmed.Count, plan.Files.Count)))
                                from outcome in Work(existing)
                                from accepted in outcome.Failures switch {
                                    [] => IO.pure(unit),
                                    [var one] => IO.fail<Unit>(one),
                                    var many => IO.fail<Unit>(Error.Many(many)),
                                }
                                from free in DeliveryPlan.Space(plan.Folder)
                                let final = (plan with { FreeBytes = free }).Measured(outcome.Progress.Written)
                                from finished in Changed(doc, final, None)
                                select final)
                   | @catch(Recoverable,
                       error => FilePublication.Read(journal, DeliveryReceipt.Codec)
                           .Bind(found => Changed(doc, plan.Measured(found.IfNone(existing).Written), None, Some(error)))
                           .Bind(_ => IO.fail<DeliveryPlan>(error))))
                   .Ensuring(Of(doc).Write(new Commit<DeliveryReading>(nameof(Active), static current => current.Active.IsNone ? current
                       : current with { Active = None, Writing = None, Revision = current.Revision + 1 })))
               select result;

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Work(DeliveryReceipt held) {
            HashMap<string, FileReceipt> completed = held.Indexed;
            Seq<PlannedFile> missing = plan.Files.Filter(file => !DeliveryPlan.RelativeKey(plan.Folder, file.Destination).ToOption().Exists(completed.ContainsKey));
            var prints = toSeq(missing.OfType<PlannedFile.Print>().GroupBy(static print => print.Source));
            return prints.FoldM((Progress: held, Failures: Seq<Error>()), (state, frame) =>
                    Printed(state, frame.Key, toSeq(frame)))
                .Bind(printed => toSeq(missing.OfType<PlannedFile.Auxiliary>()).FoldM(printed, (state, file) =>
                    Write(state, file.Destination, IO.pure<StagedSource>(new StagedSource.Writer(stream => file.Encoded(doc, plan, stream))))));
        }

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Printed((DeliveryReceipt Progress, Seq<Error> Failures) state,
            KeptGeneration frame, Seq<PlannedFile.Print> prints)
            => (from found in Scopes.Acquired(KeptFrames.Find(doc, frame, KeptSize.Print))
                from graded in IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, frame)))
                from print in IO.lift(graded.Print)
                from saved in prints.FoldM(state, (progress, file) => {
                    OutputTarget target = plan.Capture.Targets[file.Index];
                    return Write(progress, file.Destination, IO.lift(
                        (target.UsesGrade ? plan.Grade(frame.Entry) : EffectChain.Empty).Bind(grade =>
                            target.Staged(print with { Time = print.Time || file.LegacyTime }, grade, density: file.PrintDensity, printUnit: file.PrintUnit))
                            .Map<StagedSource>(static staged => new StagedSource.PathWriter(staged.Write, Some(staged.Extension)))));
                })
                select saved).Bracket()
               | @catch(Recoverable, error => Failed(state, prints.Map(static file => file.Destination), error));

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Failed((DeliveryReceipt Progress, Seq<Error> Failures) state, Seq<FilePath> paths, Error error)
            => from journaled in FilePublication.Read(journal, DeliveryReceipt.Codec)
               let current = journaled.IfNone(state.Progress)
               from safe in IO.lift(current.Pending.Exists(static pending => pending.State is not StageState.Prepared) ? Fin.Fail<Unit>(error) : unit)
               let written = current.Indexed
               from failed in Of(doc).Write(new Commit<DeliveryReading>(nameof(Refused), reading => reading with {
                   Writing = None,
                   Refused = reading.Refused.AddOrUpdateRange(paths
                       .Filter(path => !DeliveryPlan.RelativeKey(plan.Folder, path).ToOption().Exists(written.ContainsKey))
                       .Map(path => (path, error))),
               }))
               select (current, state.Failures.Add(error));

        static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error);

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Write((DeliveryReceipt Progress, Seq<Error> Failures) state,
            FilePath path, IO<StagedSource> prepare)
            => (from key in IO.lift(DeliveryPlan.RelativeKey(plan.Folder, path))
                from source in prepare
                from writing in Of(doc).Write(new Commit<DeliveryReading>(nameof(Writing), current => current with { Writing = Some(path) }))
                let held = state.Progress
                from committed in StagedSet.Publish(store, Guid.CreateVersion7(), stage, [new StagedItem(key, key, source)], DigestKind.Xxh128,
                    Some<Func<StageManifest, IO<Unit>>>(manifest => FilePublication.Write(journal, held with { Pending = Some(manifest) }, DeliveryReceipt.Codec)),
                    condition)
                from bytes in IO.lift(committed.Receipts.Head.Map(static receipt => receipt.ByteCount).ToFin(Fault.Of(StorageReason.Corrupt, path)))
                let updated = toHashSet(committed.Receipts.Map(static receipt => receipt.Key))
                let next = held with { Pending = None, Written = held.Written.Filter(receipt => !updated.Contains(receipt.Key)) + committed.Receipts }
                from saved in FilePublication.Write(journal, next, DeliveryReceipt.Codec)
                from reported in Of(doc).Write(new Commit<DeliveryReading>(nameof(Written), current => current with {
                    Writing = None,
                    Active = Some((next.Written.Count, plan.Files.Count)),
                    Written = current.Written.AddOrUpdate(path, bytes),
                }))
                from callbacks in onWritten.Traverse(report => report(path, bytes)).As()
                select (Progress: next, state.Failures))
               | @catch(Recoverable, error => Failed(state, [path], error));
    }

    private static HashMap<FilePath, long> Measured(DeliveryPlan plan) => toHashMap(plan.Files.Choose(static file => file.WrittenBytes.Map(bytes => (file.Destination, bytes))));

    private static IO<Unit> Changed(RhinoDoc doc, DeliveryPlan plan, Option<(int Done, int Total)> active, Option<Error> failure = default) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        HashMap<FilePath, long> written = Measured(plan);
        return from recent in when(active.IsNone && !written.IsEmpty,
                   live.Preview.SwapIO(state => state with {
                       Folders = state.Folders.Map(folders =>
                       plan.Folder.Cons(folders.Filter(folder => folder != plan.Folder)).Strict())
                   }).Map(unit)).As()
               from changed in live.Source.Write(new Commit<DeliveryReading>(nameof(DeliveryPlan), current =>
                   new DeliveryReading(active, written, Some(plan.Folder), failure) {
                       Plan = Some(plan), Revision = active.IsNone ? current.Revision + 1 : current.Revision,
                       Refused = failure.IsSome && current.Plan.Exists(prior => prior.Key == plan.Key) ? current.Refused : [],
                   }))
               select unit;
    }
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
        .. edit.Target.Map(static target => StateShape.Of(target.GetType()).Read(CaseProperties.Instance)).IfNone([]),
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

    private sealed class CaseProperties : IShapeReader<Seq<Property<OutputEdit>>> {
        internal static CaseProperties Instance { get; } = new();

        public Seq<Property<OutputEdit>> Read<T>() where T : notnull
            => Property.Derived<T>().Choose(static property => property.Open(new CaseProperty<T>(property)));
    }

    private sealed record CaseProperty<TCase>(Property<TCase> Property) : IShapeReader<Option<Property<OutputEdit>>> where TCase : notnull {
        public Option<Property<OutputEdit>> Read<T>() where T : notnull
            => Conversions.Cast<Property<TCase, T>>(Property).ToOption().Map(Property<OutputEdit> (typed) => typed.Under<OutputEdit>(
                static edit => edit.Target.Bind(static target => target is TCase held ? Some(held) : None),
                static (edit, held) => Conversions.Cast<OutputTarget>(held).Bind(edit.Edited)));
    }
}
