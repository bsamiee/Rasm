using System.Drawing;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Output.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record FileIdentity {
    internal sealed record Print(KeptGeneration Frame, Guid Recipe) : FileIdentity;
    internal sealed record Companion(OutputExport Export, Option<KeptGeneration> Frame, Option<CameraView> Camera) : FileIdentity;
}

internal closed record PlannedFile((NamePart Stem, OutputName Name) Name, FilePath Destination, long EstimatedBytes) {
    internal sealed record Print(KeptGeneration Source, OutputTarget Output, (NamePart Stem, OutputName Name) Name, FilePath Destination, long EstimatedBytes)
        : PlannedFile(Name, Destination, EstimatedBytes) {
        public required PrintResolution Resolution { get; init; }
        public Option<PixelExtent> Extent { get; init; }
        public Option<UnitsNet.Length> PaperWidth { get; init; }
        public Option<Seq<RenderChannel>> Channels { get; init; }

        public Guid View => Source.Entry;
        public SequenceNumber Moment => Source.Moment;
    }

    internal sealed record Auxiliary(OutputExport Export, (NamePart Stem, OutputName Name) Name, FilePath Destination, long EstimatedBytes)
        : PlannedFile(Name, Destination, EstimatedBytes) {
        public Option<KeptGeneration> Source { get; init; }
        public Option<CameraView> Camera { get; init; }
        public Option<Rectangle> Region { get; init; }

        public IO<Unit> Encoded(RhinoDoc doc, DeliveryPlan plan, Stream stream)
            => IO.lift(plan.Grade(this)).Bind(grade => (from kept in Source from view in plan.View(kept.Entry) select (Kept: kept, View: view)).Match(
                Some: held => plan.Reading(doc, held.Kept, print => Export.Encoded(print, grade, stream, held.View.Entry.Print || Some(plan.Request.Print), held.View.Caption)),
                None: () => Export.Encoded(doc, grade, stream, Camera, window: Region)));
    }

    public Option<FileReceipt> Receipt { get; init; }

    public Option<Guid> Entry => this is Print print ? Some(print.View) : None;
    public Option<Guid> Target => this is Print print ? Some(print.Output.Recipe) : None;
    public string DisplayName => Path.GetFileName(Destination.To());

    internal FileIdentity Identity => this switch {
        Print print => new FileIdentity.Print(print.Source, print.Output.Recipe),
        Auxiliary auxiliary => new FileIdentity.Companion(auxiliary.Export, auxiliary.Source, auxiliary.Camera.Filter(_ => auxiliary.Source.IsNone)),
    };

    internal Option<KeptGeneration> Frame => this switch {
        Print print => Some(print.Source),
        Auxiliary auxiliary => auxiliary.Source,
    };
}

internal readonly record struct DeliverySize(int Count, int WrittenCount, long WrittenBytes, long RemainingBytes) : Monoid<DeliverySize> {
    public static DeliverySize Empty => default;

    internal static DeliverySize Of<T>(Seq<T> files) where T : PlannedFile
        => Monoid.combine(files.Map(static file => file.Receipt.Match(
            Some: static receipt => new DeliverySize(1, 1, receipt.ByteCount, 0L),
            None: () => new DeliverySize(1, 0, 0L, file.EstimatedBytes))));

    public DeliverySize Combine(DeliverySize rhs)
        => new(Count + rhs.Count, WrittenCount + rhs.WrittenCount, WrittenBytes + rhs.WrittenBytes,
            long.CreateSaturating((Int128)RemainingBytes + rhs.RemainingBytes));
}

internal sealed record RenderedFrames(Option<EncodedBytes> Grade, HashMap<int, KeptGeneration> Frames, Option<OutputVersion> Version = default);

internal sealed record DeliveryView(QueuedRender Entry, Fin<FileOutput> Output, Fin<EffectChain> Look, Option<RenderedFrames> Rendered) {
    internal Seq<string> Caption { get; init; }

    internal Fin<EffectChain> Grade => Rendered.Bind(static run => run.Grade).Match(Some: ViewWork.Effects.Decode, None: () => Look);

    internal IO<Seq<KeptGeneration>> Kept
        => Rendered.Match(
            Some: static run => IO.pure(toSeq(run.Frames.Values.OrderBy(static frame => frame.Moment.To())).Strict()),
            None: () => Entry.Series.IsSome
                ? KeptFrames.Index(Entry.Id).Map(saved => saved.Filter(frame => frame.Moment.To() < Entry.Frames).Strict())
                : KeptFrames.At(Entry.Id, 0).Map(static saved => saved.ToSeq()));
}

internal sealed record DeliveryRequest(OutputCapture Capture, Option<FilePath> Document, string Title, PrintResolution Print, EffectChain Stack, Seq<DeliveryView> Views) {
    internal Option<Fin<CameraView>> Lens { get; init; }
    internal Option<Guid> Run { get; init; }
    internal HashMap<FileIdentity, (FolderPath Folder, Option<OutputTarget> Output, FileReceipt Receipt)> Published { get; init; }

    internal bool IsEmpty => Views.IsEmpty && !Capture.ExportLut && !Capture.ExportStMap;

    internal static IO<DeliveryRequest> Of(RhinoDoc doc, OutputCapture capture, LookLibrary looks, Option<Guid> activeLook, EffectChain stack, Seq<QueuedRender> entries,
        Option<HashMap<Guid, RenderedFrames>> rendered = default, Option<LocalDate> date = default, Option<FilePath> document = default,
        Option<EffectChain> table = default)
        => from naming in capture.Scoped(doc, looks, activeLook, stack, date, document)
           from print in OutputTarget.Resolution(doc)
           from lens in Conversions.Present(capture.ExportStMap && entries.IsEmpty && rendered.IsNone, doc)
               .Traverse(static held => OutputExport.MapCamera(held).Map(static view => Fin.Succ(view))
                   | @catch(RhinoResults.NotCancelled, static error => IO.pure(Fin.Fail<CameraView>(error)))).As()
           let graded = !capture.Beside.IsEmpty || capture.Targets.Exists(static target => target.UsesGrade)
           select new DeliveryRequest(capture, naming.Document, naming.Title, print, capture.ExportLut || lens.IsSome ? table.IfNone(stack) : EffectChain.Empty,
               entries.Map(entry => (Entry: entry, Run: rendered.Bind(run => run.Find(entry.Id)))).Filter(row => rendered.IsNone || row.Run.IsSome)
                   .Map(row => new DeliveryView(row.Entry, naming.Name(row.Entry),
                       graded && row.Run.Bind(static run => run.Grade).IsNone ? row.Entry.Stack(looks, stack) : EffectChain.Empty, row.Run) {
                       Caption = row.Entry.Caption(looks, activeLook, stack),
                   }).Strict()) { Lens = lens };

    internal static IO<DeliveryRequest> Table(RhinoDoc doc, ViewWork work)
        => work.Grade.Match(Some: static grade => IO.lift(ViewWork.Effects.Decode(grade)), None: () => DocumentGrade.Read(doc).Map(static grade => grade.Stack))
            .Bind(stack => Of(doc, work.Output with { Targets = [], ExportStMap = false, Proof = None }, LookLibrary.Empty, None, stack, [], date: work.Date, document: work.Document));

    internal static IO<DeliveryRequest> Of(Workspace workspace)
        => Of(workspace, workspace.Run.Work.Filter(_ => workspace.UsesRunPrints).Map(static run => run.Id), workspace.Deliverable);

    internal IO<DeliveryRequest> Again(Workspace workspace) {
        Seq<QueuedRender> entries = Run.Match(
            Some: id => workspace.Run.Work.Filter(run => run.Id == id).Map(static run => run.Entries).IfNone([]),
            None: () => workspace.Queue.Entries);
        HashMap<Guid, QueuedRender> current = toHashMap(entries.Map(static entry => (entry.Id, entry)));
        return Of(workspace, Run, Views.Choose(view => current.Find(view.Entry.Id)));
    }

    private static IO<DeliveryRequest> Of(Workspace workspace, Option<Guid> run, Seq<QueuedRender> entries)
        => Of(workspace.Document, workspace.Queue.Output, workspace.Looks, workspace.Grade.ActiveLook, workspace.Grade.Stack, entries.Strict(),
                run.Map(_ => toHashMap(entries.Choose(entry => workspace.Run.JobOf(entry.Id)
                    .Map(job => (entry.Id, new RenderedFrames(job.Work.Grade, workspace.Run.FramesOf(job), job.Job.OutputVersion)))))), table: Some(workspace.Stack))
            .Map(request => request with { Run = run, Published = run.IsSome ? workspace.Run.Published : [] });
}

internal sealed record DeliveryPlan(DeliveryRequest Request, Guid Key, FolderPath Folder, Seq<PlannedFile> Files, long FreeBytes) {
    private sealed record Recipe(FolderPath Folder, OutputCapture Capture, EncodedBytes Stack, Option<CameraView> Lens,
        Seq<(KeptGeneration Frame, Option<EncodedBytes> Grade)> Frames, Seq<((NamePart Stem, OutputName Name) Name, Option<PrintResolution> Print)> Files, Seq<(Seq<string> Caption, PrintResolution Print)> Proofs);

    private static readonly StoreCodec<Recipe> s_recipe = RhinoJson.Info<Recipe>();

    private HashMap<Guid, (DeliveryView View, Fin<EffectChain> Grade, Seq<KeptGeneration> Frames)> Views { get; init; }
    internal int Unmapped { get; init; }

    internal OutputCapture Capture => Request.Capture;
    internal DeliverySize Size => DeliverySize.Of(Files);
    internal Seq<PlannedFile> Unwritten => Files.Filter(static file => file.Receipt.IsNone);

    internal Seq<Seq<PlannedFile.Print>> Series => toSeq(Files.OfType<PlannedFile.Print>()
        .GroupBy(static file => (file.View, file.Output.Recipe), static (_, files) => toSeq(files).Strict())).Strict();

    // --- [PLANNING]

    public static IO<DeliveryPlan> Of(Workspace workspace) => DeliveryRequest.Of(workspace).Bind(static request => Of(request));

    internal static IO<DeliveryPlan> Of(DeliveryRequest request)
        => from folder in IO.lift(request.Capture.Folder.Of(request.Document))
           from free in folder.FreeBytes
           from parts in IO.lift(request.Capture.Parts)
           from lens in IO.lift(request.Lens.Traverse(static found => found).As())
           from views in request.Views.MapM(Framed)
           from prints in IO.lift(views.Filter(static row => !row.Frames.IsEmpty).Traverse(row => Prints(request, folder, parts, row.View, row.Grade.ToOption(), row.Frames)).As())
           from companions in IO.lift(Companions(request, folder, lens.Filter(view => OutputExport.HasLensMap(view, request.Stack))))
           let files = (prints.Flatten() + companions).Strict()
           let frames = files.Choose(static file => file.Frame).Distinct().Strict()
           let shots = toHashMap(frames.GroupBy(static frame => frame.Entry, static (entry, shot) => (entry, toSeq(shot).Strict())))
           let indexed = toHashMap(views.Map(row => (row.View.Entry.Id, (row.View, row.Grade, Frames: shots.Find(row.View.Entry.Id).IfNone([])))))
           from key in IO.lift(KeyOf(request, folder, lens, files, frames, id => indexed.Find(id).Bind(static row => row.Grade.ToOption())))
           let plan = new DeliveryPlan(request, key, folder, files, free) {
               Views = indexed,
               Unmapped = request.Capture.ExportStMap ? (lens.IsSome ? 1 : views.Sum(static row => row.Frames.Count))
                   - files.Count(static file => file is PlannedFile.Auxiliary { Export: OutputExport.StMap }) : 0,
           }
           from file in DeliveryJournals.Of(key)
           from noted in FilePublication.Read(file, PublicationJournal.Codec)
           from journal in plan.Standing(noted)
           select plan.At(journal);

    private static IO<(DeliveryView View, Fin<EffectChain> Grade, Seq<(KeptGeneration Saved, Option<FrameArchive> Archive)> Frames)> Framed(DeliveryView view) {
        return from kept in view.Kept
               from frames in kept.MapM(Read)
               select (view, view.Grade, kept.Zip(frames).Strict());

        static IO<Option<FrameArchive>> Read(KeptGeneration saved)
            => KeptFrames.Metadata(saved, KeptSize.Print)
                | @catch(RhinoResults.Refused,
                    static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<FrameArchive>.None));
    }

    private static Fin<Seq<PlannedFile>> Prints(DeliveryRequest request, FolderPath folder, Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts,
        DeliveryView view, Option<EffectChain> grade, Seq<(KeptGeneration Saved, Option<FrameArchive> Archive)> frames) {
        PrintResolution resolution = view.Entry.Print.IfNone(request.Print);
        Option<Size> asked = view.Entry.Size.Pixels;
        return view.Output.Bind(output => output.Stem.Of(request.Document).Map(stem => frames.Bind(frame => Planned(frame.Saved, frame.Archive, output, stem)).Strict()));

        Seq<PlannedFile> Planned(KeptGeneration saved, Option<FrameArchive> archive, FileOutput output, NamePart stem) {
            Option<SequenceNumber> number = Conversions.Present(view.Entry.Series.IsSome, saved.Moment);
            Option<PixelExtent> extent = (archive.Map(static held => held.Window.Size) | asked).Bind(static size => PixelExtent.Validated(size.Width, size.Height).ToOption());
            Option<UnitsNet.Length> width = (archive.Map(static held => held.Camera.Pixels) | asked).Bind(resolution.Paper).Map(static paper => paper.Width);
            Option<Seq<RenderChannel>> channels = archive.Map(static held => FrameSource.ChannelsFor(held.Guides));
            return parts.Map<PlannedFile>(part => new PlannedFile.Print(saved, part.Target, (stem, new OutputName(output.Scope, output.Version, part.Parts, number, part.Extension)),
                    folder[stem, part.Extension], extent.Map(size => part.Target.EstimatedBytes(size, grade.IfNone(EffectChain.Empty), channels)).IfNone(0L)) {
                Resolution = resolution, Extent = extent, PaperWidth = width, Channels = channels,
            }) + (from held in archive.ToSeq()
                  from look in grade.ToSeq()
                  from export in request.Capture.Beside
                  where export.Fits(held.Camera, look, saved.Moment)
                  from file in Beside(export, folder, stem, output, held.Camera, number, Some(saved), Some(held.Window)).ToSeq()
                  select file);
        }
    }

    private static Fin<Seq<PlannedFile>> Companions(DeliveryRequest request, FolderPath folder, Option<CameraView> lens) {
        FileOutput output = request.Capture.Output;
        OutputExport.Lut table = OutputExport.Lut.Default;
        return !request.Capture.ExportLut && lens.IsNone ? Seq<PlannedFile>() :
            from stem in request.Capture.StemIn(request.Document, request.Title)
            from extension in table.Extension.ToFin(Fault.Of(FinishingReason.Missing, table))
            select Conversions.Present<PlannedFile>(request.Capture.ExportLut, new PlannedFile.Auxiliary(table, (stem, new OutputName([], output.Version, [table.Part], None, extension)),
                    folder[stem, extension], table.EstimatedTableBytes)).ToSeq()
                + lens.Bind(camera => Beside(new OutputExport.StMap(), folder, stem, output, camera)).ToSeq();
    }

    private static Option<PlannedFile> Beside(OutputExport export, FolderPath folder, NamePart stem, FileOutput output, CameraView camera,
        Option<SequenceNumber> number = default, Option<KeptGeneration> frame = default, Option<Rectangle> region = default) {
        Size extent = region.Map(static held => held.Size).IfNone(camera.Pixels);
        return export.Extension.Map<PlannedFile>(extension => new PlannedFile.Auxiliary(export, (stem, new OutputName(output.Scope, output.Version, [export.Part], number, extension)),
            folder[stem, extension], export.EstimatedBytes(extent)) { Camera = Some(camera), Source = frame, Region = region });
    }

    private static Fin<Guid> KeyOf(DeliveryRequest request, FolderPath folder, Option<CameraView> lens, Seq<PlannedFile> files, Seq<KeptGeneration> frames,
        Func<Guid, Option<EffectChain>> grade)
        => from stack in ViewWork.Effects.Encode(request.Stack)
           from encoded in frames.Map(static frame => frame.Entry).Distinct().Traverse(id => grade(id).Traverse(ViewWork.Effects.Encode).As().Map(bytes => (id, bytes))).As()
           let grades = toHashMap(encoded)
           from content in s_recipe.Encode(new Recipe(folder, request.Capture, stack, lens, frames.Map(frame => (frame, grades[frame.Entry])).Strict(),
               files.Map(static file => (file.Name, file is PlannedFile.Print print ? Some(print.Resolution) : None)).Strict(),
               request.Capture.Proof.IsSome ? request.Views.Map(view => (view.Caption, view.Entry.Print.IfNone(request.Print))).Strict() : []))
           select ContentKeys.Of("delivery", content.Bytes.Span).Id;

    // --- [NAMES]

    internal IO<PublicationJournal> Named {
        get {
            Seq<PlannedFile> missing = Unwritten.Strict();
            return OutputName.Plan(Folder, missing.Map(static file => file.Name), Capture.Output.Convention, Capture.Output.Mode).Map(named => {
                HashMap<FileIdentity, FilePath> placed = toHashMap(missing.Zip(named).Map(static row => (row.First.Identity, row.Second.Path)));
                return new PublicationJournal(Files.Map(file => placed.Find(file.Identity).IfNone(file.Destination)).Strict(),
                    Files.Choose(static file => file.Receipt).Strict());
            });
        }
    }

    internal DeliveryPlan At(PublicationJournal journal) {
        HashMap<string, FileReceipt> written = toHashMap(journal.Written.Map(static receipt => (receipt.Key, receipt)));
        return this with {
            Files = Files.Zip(journal.Paths).Map(row => row.First with {
                Destination = row.Second,
                Receipt = Folder.RelativeKey(row.Second).ToOption().Bind(written.Find),
            }).Strict(),
        };
    }

    private IO<PublicationJournal> Standing(Option<PublicationJournal> noted)
        => noted.Match(
            Some: held => DeliveryJournals.Standing(Folder, held.Receipts).Map(standing => new PublicationJournal(held.Paths, standing)),
            None: () => Reused.Bind(static plan => plan.Named));

    private IO<DeliveryPlan> Reused {
        get {
            Seq<(FileIdentity File, (NamePart Stem, OutputName Name) Name, FileReceipt Receipt)> written = Files.Choose(Written).Strict();
            return written.IsEmpty ? IO.pure(this) :
                from named in OutputName.Plan(Folder, written.Map(static row => row.Name), Capture.Output.Convention, FileWriteMode.Overwrite)
                let placed = written.Zip(named).Map(static row => (row.First.File, row.First.Receipt, row.Second.Path))
                    .Filter(row => Folder.RelativeKey(row.Path).Exists(key => string.Equals(key, row.Receipt.Key, StringComparison.Ordinal))).Strict()
                from standing in DeliveryJournals.Standing(Folder, placed.Map(static row => row.Receipt))
                let receipts = toHashSet(standing)
                let kept = toHashMap(placed.Filter(row => receipts.Contains(row.Receipt)).Map(static row => (row.File, (row.Path, row.Receipt))))
                select this with {
                    Files = Files.Map(file => kept.Find(file.Identity).Map(held => file with { Destination = held.Path, Receipt = Some(held.Receipt) }).IfNone(file)).Strict(),
                };
        }
    }

    private Option<(FileIdentity File, (NamePart Stem, OutputName Name) Name, FileReceipt Receipt)> Written(PlannedFile file)
        => from held in Request.Published.Find(file.Identity)
           where held.Folder == Folder && held.Output.ForAll(output => Capture.Targets.Exists(target => target == output))
           from version in file.Name.Name.Version is not OutputVersioning.Next ? Some(file.Name.Name.Version)
               : file.Frame.Bind(frame => View(frame.Entry)).Bind(static view => view.Rendered).Bind(static run => run.Version)
                   .Map<OutputVersioning>(static number => new OutputVersioning.Pinned(number))
           select (file.Identity, (file.Name.Stem, file.Name.Name with { Version = version }), held.Receipt);

    // --- [READS]

    internal Fin<EffectChain> Grade(PlannedFile file)
        => file is PlannedFile.Print { Output.UsesGrade: false } ? EffectChain.Empty
            : file.Frame.Bind(frame => Views.Find(frame.Entry)).Map(static view => view.Grade).IfNone(() => Request.Stack);

    internal IO<T> Reading<T>(RhinoDoc doc, KeptGeneration kept, Func<RenderedView, IO<T>> read)
        => KeptFrames.Reading(doc, kept, shown => read((from view in Views.Find(kept.Entry)
                                                        from series in view.View.Entry.Series
                                                        select shown with { Shot = KeptFrames.Shot(series, view.Frames).Map(Some) }).IfNone(shown)));

    internal Option<DeliveryView> View(Guid entry) => Views.Find(entry).Map(static row => row.View);
}
