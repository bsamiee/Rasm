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
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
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
            => IO.lift(LensFrame.Map(frame => plan.Grade(frame.Entry)).IfNone(() => Fin.Succ(plan.Stack)))
                .Bind(grade => Export.Encoded(doc, grade, stream, Camera, window: Region));
    }

    public Option<Guid> Entry => this is Print print ? Some(print.View) : None;
    public Option<int> Target => this is Print print ? Some(print.Index) : None;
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

    internal Fin<EffectChain> Grade(Guid entry) => Grades.Find(entry).IfNone(() => Fin.Succ(Stack));

    internal sealed record Host((string Path, string Name) Location, (double Density, UnitSystem Unit) Print) {
        internal Option<Fin<CameraView>> MapCamera { get; init; }

        internal static IO<Host> Read(RhinoDoc doc, bool readMapCamera = false)
            => from host in RenderSettingsSource.Read(doc, settings => IO.lift(() => new Host((doc.Path, doc.Name), (settings.ImageDpi, settings.ImageUnitSystem))))
               from camera in Conversions.Present(readMapCamera, doc).Traverse(held => CameraForMap(held).Try().runFin.As()).As()
               select host with { MapCamera = camera };
    }

    private static IO<CameraView> CameraForMap(RhinoDoc doc)
        => from extent in RenderFraming.Extent.Read(doc)
           from view in new CameraSource.Rendered().Read(doc)
           from sized in IO.lift(view.Sized(extent))
           select sized;

    private sealed record FrameInfo(Option<CameraView> Camera, Option<Rectangle> Region, Option<Seq<RenderChannel>> Channels) {
        internal Option<PixelExtent> Extent => (Region.Map(static region => region.Size) || Camera.Map(static view => view.Pixels))
            .Bind(static size => PixelExtent.Validated(size.Width, size.Height).ToOption());
    }

    private static IO<Option<FrameInfo>> Frame(KeptGeneration saved)
        => IO.lift(() => s_frames.TryGet(saved, out FrameInfo? metadata) ? Optional(metadata) : None)
            .Bind(held => held.Map(static info => IO.pure(Some(info))).IfNone(() => KeptFrames.Metadata(saved, KeptSize.Print, static file =>
                from camera in KeptFrames.Field<CameraView>(file, nameof(CameraView))
                from region in KeptFrames.Field<Rectangle>(file, nameof(RenderSession.DataWindow))
                from guides in KeptFrames.Field<Seq<GuideRole>>(file, nameof(GuideRole))
                select new FrameInfo(camera, region, guides.Map(static roles => roles.Map<RenderChannel>(static role => role.Channel).Strict())))
                .Map(found => found.Map(info => s_frames.GetOrAdd(saved, static (_, loaded) => loaded, info))));

    private static IO<Seq<KeptGeneration>> Kept(QueuedRender entry, Option<HashSet<SequenceNumber>> selected,
        Option<HashMap<int, KeptGeneration>> pinned)
        => pinned.Map(saved => IO.pure(toSeq(saved.Values.OrderBy(static frame => frame.Moment.To())).Strict())).IfNone(() => entry.Series.IsSome
            ? KeptFrames.Index(entry.Id).Map(index => index.Filter(row => selected.Map(positions => positions.Contains(row.Moment))
                .IfNone(row.Moment.To() < entry.Frames)).Strict())
            : selected.ForAll(positions => positions.Contains(SequenceNumber.MinValue))
                ? KeptFrames.At(entry.Id, 0).Map(static written => written.ToSeq())
                : IO.pure(Seq<KeptGeneration>()));

    // --- [PLANNING]

    public static IO<DeliveryPlan> Of(DarkroomState room) {
        Seq<QueuedRender> prints = room.Deliverable.Strict();
        return For(room.Document, room.Queue.Output, room.Looks, room.ActiveLook, room.Stack, prints,
            pinned: room.UsesRunPrints ? Some(room.Run.Committed) : None,
            capturedGrades: room.UsesRunPrints ? room.Run.Work.Map(static item => item.Data.Grades).IfNone([]) : [])
            .Map(plan => plan with { Run = room.Run.Work.Filter(_ => room.UsesRunPrints).Map(static work => work.Id) });
    }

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
           from kept in prints.MapM(entry =>
               from moments in Kept(entry, included.Find(entry.Id), pinned.Map(index => index.Find(entry.Id).IfNone([])))
               let maps = capture.ExportStMap && grades.Find(entry.Id).Exists(static result => result.IsSucc)
               from frames in (maps ? moments : moments.Take(1)).MapM(Frame)
               let fallback = frames.Head.Flatten()
               select (Entry: entry, Moments: moments, Frames: moments.Map((moment, index) =>
                   (Saved: moment, Info: maps ? frames[index] : fallback)).Strict()))
           let ready = kept.Filter(static row => !row.Moments.IsEmpty).Strict()
           from camera in capture.ExportStMap && prints.IsEmpty && pinned.IsNone
               ? setting.MapCamera.Match(Some: IO.lift, None: () => CameraForMap(doc)).Map(Some)
               : IO.pure(Option<CameraView>.None)
           from quotes in IO.lift(ready.Traverse(row =>
               from output in naming.Name(row.Entry)
               from stem in output.Stem.Of(document)
               let grade = grades.Find(row.Entry.Id).Bind(static result => result.ToOption())
               let density = row.Entry.PrintDensity || Conversions.Present(printSettings.Density is > 0d and < double.PositiveInfinity, printSettings.Density)
               let unit = Optional(row.Entry.Size as RenderSize.Fixed).Bind(static size => size.Print).Map(static print => print.Unit).IfNone(printSettings.Unit)
               select row.Frames.Bind(frame => {
                   SequenceNumber moment = frame.Saved.Moment;
                   Option<PixelExtent> extent = frame.Info.Bind(static info => info.Extent) || Optional(row.Entry.Size as RenderSize.Fixed)
                       .Bind(static size => PixelExtent.Validated(size.Pixels.Width, size.Pixels.Height).ToOption());
                   Option<Seq<RenderChannel>> channels = frame.Info.Bind(static info => info.Channels);
                   Option<CameraView> recorded = frame.Info.Bind(static info => info.Camera);
                   Option<SequenceNumber> number = row.Entry.Series.Map(_ => moment);
                   return parts.Map((part, index) => (Stem: stem, Name: new OutputName(output.Scope, output.Version, part.Parts, number, part.Extension),
                       File: (Func<FilePath, PlannedFile>)(path => new PlannedFile.Print(frame.Saved, index, path,
                           extent.Map(size => part.Target.EstimatedBytes(size, grade.IfNone(stack), channels)).IfNone(0L)) {
                           LegacyTime = row.Entry.Series.Map(series => NodaTime.Duration.FromSeconds(moment.To() / series.Rate)),
                           PrintDensity = density, PrintUnit = unit, Extent = extent, Channels = channels,
                       }))) + (capture.ExportStMap ? grade.Bind(look => recorded.Filter(view => OutputExport.HasLensMap(view, look)))
                           .Map(view => LensQuote(stem, output, number, view, frame.Info.Bind(static info => info.Region), Some(frame.Saved))).ToSeq() : []);
               })
               ).As().Map(static rows => rows.Flatten()))
           from extras in IO.lift(Auxiliary(capture, document, camera.Filter(view => OutputExport.HasLensMap(view, stack))))
           let requested = (quotes + extras).Strict()
           let names = requested.Map(static row => (row.Stem, row.Name)).Strict()
           let represented = ready.Filter(row => !capture.Targets.IsEmpty || capture.ExportStMap && row.Frames.Exists(frame =>
               grades.Find(row.Entry.Id).Bind(static result => result.ToOption()).Exists(grade =>
                   frame.Info.Bind(static info => info.Camera).Exists(view => OutputExport.HasLensMap(view, grade))))).Map(static row => row.Entry)
           from config in IO.lift(ConfigOf(capture, document, represented, grades, stack, names))
           from key in IO.lift(KeyOf(config, camera, ready.Map(static row => row.Moments), printSettings.Density, printSettings.Unit))
           from journal in DeliveryReceipt.Located(key)
           from received in FilePublication.Read(journal, DeliveryReceipt.Codec)
           from paths in received.Match(
               Some: receipt => IO.lift(Fault.Unless(
                   receipt.Paths.Count == requested.Count && receipt.Paths.ForAll(path => path.Folder == folder), DataReason.Corrupt, journal).Map(_ => receipt.Paths)),
               None: () => Named(folder, capture.Output, names))
           from saved in received.Filter(static receipt => !receipt.Written.IsEmpty).Map(receipt =>
               new FolderAddress(folder).Use(IO.lift(static () => DarkroomPlugIn.Now), store => receipt.Confirmed(store)))
               .IfNone(static () => IO.pure(Seq<FileReceipt>()))
           let savedFiles = toHashMap(saved.Map(static receipt => (receipt.Key, receipt.ByteCount)))
           let files = requested.Zip(paths).Map(row => row.First.File(row.Second) with {
               WrittenBytes = savedFiles.Find(Path.GetFileName(row.Second.To())),
           }).Strict()
           select new DeliveryPlan(files, free, folder) {
               Capture = capture, Key = key, ConfigKey = config, Stack = stack, Grades = grades, Date = date, Names = names,
               PrintHost = Some(setting),
               FrozenGrades = toHashSet(frozen.Keys),
               Unmapped = capture.ExportStMap ? (prints.IsEmpty && pinned.IsNone ? 1 : ready.Sum(static row => row.Moments.Count))
                   - files.Count(static file => file is PlannedFile.Auxiliary { Export: OutputExport.StMap }) : 0,
           };

internal IO<DeliveryPlan> Placed(Option<DeliveryReceipt> stored)
    => from paths in stored.Match(
           Some: receipt => IO.lift(Fault.Unless(receipt.Paths.Count == Files.Count && receipt.Paths.ForAll(path => path.Folder == Folder),
               DataReason.Corrupt, Key).Map(_ => receipt.Paths)),
           None: () => Named(Folder, Capture.Output, Names))
       select this with { Files = Files.Zip(paths).Map(static row => row.First with { Destination = row.Second }).Strict() };

internal static IO<Unit> Verify(RhinoDoc doc, DeliveryPlan plan, RenderQueue queue, LookLibrary looks, Option<Guid> activeLook, EffectChain stack) {
    Seq<Guid> views = plan.Files.Choose(static file => file switch {
        PlannedFile.Print print => Some(print.View),
        PlannedFile.Auxiliary auxiliary => auxiliary.LensFrame.Map(static frame => frame.Entry),
    }).Distinct().Strict();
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
           from named in IO.lift(entries.Traverse(entry =>
               from output in naming.Name(entry)
               from stem in output.Stem.Of(document)
               select (entry.Id, (Stem: stem, Output: output, Series: entry.Series.IsSome))).As().Map(static rows => toHashMap(rows)))
           let names = plan.Files.Zip(plan.Names).Map(row => row.First switch {
               PlannedFile.Print print => named.Find(print.View).Map(entry => (entry.Stem, new OutputName(entry.Output.Scope, entry.Output.Version,
                   parts[print.Index].Parts, Conversions.Present(entry.Series, print.Moment), parts[print.Index].Extension))).IfNone(row.Second),
               PlannedFile.Auxiliary { LensFrame: var lens } => (from frame in lens
                   from entry in named.Find(frame.Entry)
                   select (entry.Stem, LensName(entry.Output, Conversions.Present(entry.Series, frame.Moment)))).IfNone(row.Second),
           }).Strict()
           from config in IO.lift(ConfigOf(queue.Output, document, entries, grades, stack, names))
           from valid in IO.lift(Fault.Unless(config == plan.ConfigKey, RhinoReason.Mismatched, nameof(DeliveryPlan)))
           select unit;
}

private static Fin<Guid> ConfigOf(OutputCapture capture, Option<FilePath> document, Seq<QueuedRender> entries,
    HashMap<Guid, Fin<EffectChain>> grades, EffectChain stack, Seq<(NamePart Stem, OutputName Name)> names)
    => from config in QueueJob.Codec.Encode(new QueueJob(document, 0u, entries, capture, 0))
       from preset in Conversions.Present(capture.ExportLut || capture.ExportStMap && entries.IsEmpty, stack).Traverse(s_chain.Encode).As()
       from looks in (capture.ExportStMap || capture.Targets.Exists(static target => target.UsesGrade) ? entries : Seq<QueuedRender>())
           .Traverse(entry => grades.Find(entry.Id).Bind(static grade => grade.ToOption()).Traverse(s_chain.Encode).As()).As()
       select ContentKeys.Of(nameof(DeliveryPlan), hash => hash.Bytes(config.Bytes.Span)
           .Rows(preset.ToSeq(), static (content, row) => content.Bytes(row.Bytes.Span))
           .Rows(looks, static (content, row) => content.Rows(row.ToSeq(), static (stored, grade) => stored.Bytes(grade.Bytes.Span)))
           .Rows(names, static (content, row) => content.Text(row.Stem.To()).Text(row.Name.Extension.To())
               .Rows(row.Name.Scope, static (scope, part) => scope.Text(part.To()))
               .Rows(row.Name.Parts, static (parts, part) => parts.Text(part.To()))
               .Rows(row.Name.Number.ToSeq(), static (number, part) => number.Integer(part.To())))).Id;

private static Fin<Guid> KeyOf(Guid config, Option<CameraView> camera, Seq<Seq<KeptGeneration>> moments, double density, UnitSystem unit)
    => camera.Traverse(static value => s_camera.Encode(value)).As()
        .Map(view => ContentKeys.Of(nameof(DeliveryPlan), hash => hash.Id(config).Number(density).Integer((int)unit)
            .Rows(view.ToSeq(), static (content, row) => content.Bytes(row.Bytes.Span))
            .Rows(moments, static (content, row) => content.Rows(row,
                static (frames, frame) => frames.Id(frame.Entry).Integer(frame.Moment.To()).Integer(frame.Generation).Integer(frame.Written.Ticks)))).Id);

private static Fin<Seq<(NamePart Stem, OutputName Name, Func<FilePath, PlannedFile> File)>> Auxiliary(
    OutputCapture capture, Option<FilePath> document, Option<CameraView> camera) {
    FileOutput output = capture.Output;
    EffectLut table = new();
    OutputExport.Lut lut = new(table);
    return !capture.ExportLut && camera.IsNone ? Seq<(NamePart, OutputName, Func<FilePath, PlannedFile>)>()
        : from stem in output.Stem.Of(document)
          from extension in lut.Extension.ToFin(Fault.Of(DarkroomReason.Missing, lut))
          select Conversions.Present<(NamePart, OutputName, Func<FilePath, PlannedFile>)>(capture.ExportLut,
              (stem, new OutputName([], output.Version, [NamePart.Create("look")], None, extension),
                  path => new PlannedFile.Auxiliary(lut, path, (long)table.Size * table.Size * table.Size * 3 * 12))).ToSeq()
              + camera.Map(view => LensQuote(stem, output, None, view)).ToSeq();
}

private static OutputName LensName(FileOutput output, Option<SequenceNumber> number)
    => new(output.Scope, output.Version, [NamePart.Create("lens")], number, OutputTarget.Exr.Suffix);

private static (NamePart Stem, OutputName Name, Func<FilePath, PlannedFile> File) LensQuote(NamePart stem, FileOutput output,
    Option<SequenceNumber> number, CameraView camera, Option<Rectangle> region = default, Option<KeptGeneration> frame = default) {
    Size extent = region.Map(static held => held.Size).IfNone(camera.Pixels);
    return (stem, LensName(output, number), path => new PlannedFile.Auxiliary(new OutputExport.StMap(), path,
        long.CreateSaturating((Int128)extent.Width * extent.Height * 4 * sizeof(float))) { Camera = Some(camera), Region = region, LensFrame = frame });
}

private static IO<Seq<FilePath>> Named(FolderPath folder, FileOutput output, Seq<(NamePart Stem, OutputName Name)> requested)
    => OutputName.Plan(folder, requested, output.Convention, output.Mode).Map(static rows => rows.Map(static row => row.Path).Strict());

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

    internal IO<Seq<FileReceipt>> Confirmed(Rasm.Data.Store store, Seq<FileReceipt> recovered = default)
        => toSeq((Written + recovered).DistinctBy(static receipt => receipt.Key))
            .MapM(receipt => store.Run(receipt.Confirm()).Map(found => Conversions.Present(found, receipt)))
            .Map(static rows => rows.Somes().Strict());

    [JsonIgnore]
    internal HashMap<string, FileReceipt> Indexed => toHashMap(Written.Map(static receipt => (receipt.Key, receipt)));
}

internal sealed record DeliveryReading(Option<(int Done, int Total)> Active, HashMap<FilePath, long> Written, Option<FolderPath> Folder, Option<Error> Failure) {

    // --- [STATE]

    private sealed class DeliverySession {
        internal Channel<Unit> Gate { get; } = Channel.CreateBounded<Unit>(1);
        internal StateSource<DeliveryReading> Source { get; } = StateSource.Held(Idle);
        internal Atom<Planning> Preview { get; } = Atom(new Planning());
        internal Conduit<Unit, Unit> Updates { get; } = Conduit.make(Buffer<Unit>.Newest(1));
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
            Option<WorkItem<QueueJob, QueueProgress>> work = room.Run.Work.Filter(_ => retained);
            HashMap<Guid, EncodedBytes> grades = work.Map(static item => item.Data.Grades).IfNone([]);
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

    internal static Source<Unit> Changed(RhinoDoc doc) => s_sessions.GetOrCreateValue(doc).Updates.Source;

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> session) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        IO<Unit> demand = from shown in session.Read
                          let page = shown.Filter(static view => !view.Hidden && view.Panel != PanelState.Closed && view.Panel != PanelState.Collapsed
                              && (view.Tool == DarkroomInterface.Files || view.Tool == DarkroomInterface.Views)).Map(static view => view.Tool)
                          from prior in live.Preview.ValueIO
                          from changed in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page != page,
                              state with { Page = page, Requested = None, Quoted = None }))
                          let moved = changed.Page != prior.Page
                          from posted in when(moved, live.Updates.Post(unit)).As()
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
                   (false, _) => IO.pure(room with { Delivery = Idle }),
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
                   : from worker in Session.Detached(request.Build(doc))
                     from result in IO.liftAsync(scope => worker.WaitAsync(scope.Token))
                     select result.Match(Succ: plan => (reading.Plan.Exists(prior => prior.Key == plan.Key) ? reading : Idle) with {
                             Plan = Some(plan), Folder = Some(plan.Folder), Written = Measured(plan),
                         }, Fail: error => Idle with { Failure = Some(error) })
               from stored in live.Preview.SwapMaybeIO(current => Conversions.Present(current.Requested == Some(request), current with { Quoted = Some(reported) }))
               from posted in when(stored.Requested == Some(request) && stored.Quoted.Exists(quote => ReferenceEquals(quote, reported)), live.Updates.Post(unit)).As()
               select unit).As()
           select unit;

    private static IO<Unit> Folders(DeliverySession live)
        => from current in live.Preview.ValueIO
           from refreshed in when(current.Page == Some(DarkroomInterface.Files) && current.Folders.IsNone,
               from worker in Session.Detached(DeliveryReceipt.Folders)
               from result in IO.liftAsync(scope => worker.WaitAsync(scope.Token))
               let found = result.IfFail(static error => Session.Failed(error).Return(Seq<FolderPath>()))
               from available in live.Preview.SwapIO(state => state with { Folders = Some((state.Folders.IfNone([]) + found).Distinct().Strict()) })
               from posted in live.Updates.Post(unit)
               select unit).As()
           select unit;

    // --- [DELIVERY]

    public static IO<Unit> Deliver(RhinoDoc doc, DeliveryPlan plan)
        => from queue in RenderQueue.Read(doc)
           from source in plan.Run.Traverse(id => QueueRun.Reading.State(doc).Read.Bind(run => IO.lift(run.Work.Filter(work => work.Id == id)
               .ToFin(Fault.Of(DarkroomReason.Missing, id)).Map(static work => work.Data.Entries)))).As()
           from catalogs in LookLibrary.Of(doc).Read
           from looks in IO.lift(catalogs.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookLibrary))))
           from active in LookLibrary.ActiveLook(doc).Read
           from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from valid in DeliveryPlan.Verify(doc, plan, queue with { Entries = source.IfNone(queue.Entries) }, looks, active.Head.Flatten(), stack)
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

    private static IO<DeliveryPlan> Sending(RhinoDoc doc, Rasm.Data.Store store, FilePath journal, DeliveryPlan plan,
        Option<DeliveryReceipt> previous, Option<Func<FilePath, long, IO<Unit>>> onWritten) {
        string stage = plan.Key.ToString("N");
        Option<Precondition> condition = plan.Capture.Overwrite ? None : Some<Precondition>(new Precondition.Absent());
        DeliveryReceipt receipt = previous.IfNone(() => new DeliveryReceipt(plan.Files.Map(static file => file.Destination), [], None));
        return
               from pending in receipt.Pending.Traverse(held => store.Run(held.Recover(condition)).Map(found => found.IfNone(held))).As()
               from confirmed in receipt.Confirmed(store, pending.Map(static held => held.Receipts).IfNone([]))
               let existing = receipt with { Pending = None, Written = confirmed }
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
                   | @catch(Recoverable,
                       error => FilePublication.Read(journal, DeliveryReceipt.Codec)
                           .Bind(found => Changed(doc, Read(plan, found.IfNone(existing)), None, Some(error)))
                           .Bind(_ => IO.fail<DeliveryPlan>(error))))
                   .Ensuring(Of(doc).Write(new Commit<DeliveryReading>(nameof(Active), static current => current.Active.IsNone ? current
                       : current with { Active = None, Writing = None, Revision = current.Revision + 1 })))
               select result;

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Work(DeliveryReceipt held) {
            HashMap<string, FileReceipt> completed = held.Indexed;
            Seq<PlannedFile> missing = plan.Files.Filter(file => !completed.ContainsKey(file.DisplayName));
            var prints = toSeq(missing.OfType<PlannedFile.Print>().GroupBy(static print => print.Source));
            return from printed in prints.FoldM((Progress: held, Failures: Seq<Error>()), (state, group) =>
                       Printed(state, group.Key, toSeq(group)))
                   from auxiliary in toSeq(missing.OfType<PlannedFile.Auxiliary>()).FoldM(printed, (state, file) =>
                       Write(state, [(file.Destination, path => FilePublication.Write(path, stream => file.Encoded(doc, plan, stream)))])
                       | @catch(Recoverable, error => Failed(state, [file.Destination], error)))
                   select auxiliary;
        }

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Printed((DeliveryReceipt Progress, Seq<Error> Failures) state,
            KeptGeneration frame, Seq<PlannedFile.Print> prints)
            => (from found in KeptFrames.Find(doc, frame, KeptSize.Print)
                from graded in use(IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, frame))))
                from print in IO.lift(graded.Print)
                from saved in prints.FoldM(state, (progress, file) => {
                    OutputTarget target = plan.Capture.Targets[file.Index];
                    return (from grade in IO.lift(target.UsesGrade ? plan.Grade(frame.Entry) : Fin.Succ(EffectChain.Empty))
                     from staged in IO.lift(target.Staged(print with { Time = print.Time || file.LegacyTime },
                         grade, density: file.PrintDensity, printUnit: file.PrintUnit))
                     from written in Write(progress, [(file.Destination, staged.Write)])
                     select written) | @catch(Recoverable, error => Failed(progress, [file.Destination], error));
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
                   Refused = reading.Refused.AddOrUpdateRange(paths.Filter(path => !written.ContainsKey(Path.GetFileName(path.To()))).Map(path => (path, error))),
               }))
               select (current, state.Failures.Add(error));

        static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !error.IsCancellation && !DataReason.Fenced.IsCauseOf(error);

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Write((DeliveryReceipt Progress, Seq<Error> Failures) state,
            Seq<(FilePath Path, Func<FilePath, IO<Unit>> Write)> files)
            => from writing in Of(doc).Write(new Commit<DeliveryReading>(nameof(Writing), current => current with { Writing = files.Head.Map(static file => file.Path) }))
               let held = state.Progress
               from committed in StagedSet.PublishFiles(store, plan.Folder, Guid.CreateVersion7(), stage, files,
                   manifest => FilePublication.Write(journal, held with { Pending = Some(manifest) }, DeliveryReceipt.Codec), condition)
               let receipts = files.Zip(committed.Receipts).Map(static row => (row.First.Path, row.Second.ByteCount))
               let next = held with { Pending = None, Written = held.Written + committed.Receipts }
               from saved in FilePublication.Write(journal, next, DeliveryReceipt.Codec)
               from reported in Of(doc).Write(new Commit<DeliveryReading>(nameof(Written), current => current with {
                   Writing = None,
                   Active = Some((next.Written.Count, plan.Files.Count)),
                   Written = current.Written.AddOrUpdateRange(receipts),
               }))
               from callbacks in onWritten.Traverse(report => receipts.MapM(file => report(file.Path, file.ByteCount))).As()
               select (Progress: next, state.Failures);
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

    private static IO<Unit> Changed(RhinoDoc doc, DeliveryPlan plan, Option<(int Done, int Total)> active, Option<Error> failure = default) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        HashMap<FilePath, long> written = Measured(plan);
        return from recent in when(active.IsNone && !written.IsEmpty,
                   live.Preview.SwapIO(state => state with { Folders = state.Folders.Map(folders =>
                       plan.Folder.Cons(folders.Filter(folder => folder != plan.Folder)).Strict()) }).Map(unit)).As()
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
