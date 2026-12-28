using System.Drawing;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Output.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record FileIdentity {
    internal sealed record Print(KeptGeneration Frame, Guid Recipe) : FileIdentity;
    internal sealed record Companion(OutputExport Export, Option<KeptGeneration> Frame, Option<CameraView> Camera) : FileIdentity;
}

internal closed record PlannedFile(FilePath Destination, long EstimatedBytes) {
    internal sealed record Print(KeptGeneration Source, OutputTarget Output, FilePath Destination, long EstimatedBytes)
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
    public Option<Guid> Target => this is Print print ? Some(print.Output.Recipe) : None;
    internal FileIdentity Identity => this switch {
        Print print => new FileIdentity.Print(print.Source, print.Output.Recipe),
        Auxiliary auxiliary => new FileIdentity.Companion(auxiliary.Export, auxiliary.LensFrame, auxiliary.Camera.Filter(_ => auxiliary.LensFrame.IsNone)),
    };
    internal Option<KeptGeneration> Frame => this switch {
        Print print => Some(print.Source),
        Auxiliary auxiliary => auxiliary.LensFrame,
    };
    public string DisplayName => Path.GetFileName(Destination.To());
    public Option<FileReceipt> Receipt { get; init; }
}

internal sealed record DeliverySize(int Count, int WrittenCount, long WrittenBytes, long RemainingBytes) : Monoid<DeliverySize> {
    public static DeliverySize Empty { get; } = new(0, 0, 0L, 0L);

    internal static DeliverySize Of<T>(Seq<T> files) where T : PlannedFile
        => Monoid.combine(files.Map(static file => file.Receipt.Match(
            Some: static receipt => new DeliverySize(1, 1, receipt.ByteCount, 0L),
            None: () => new DeliverySize(1, 0, 0L, file.EstimatedBytes))));

    public DeliverySize Combine(DeliverySize rhs)
        => new(int.CreateSaturating((long)Count + rhs.Count), int.CreateSaturating((long)WrittenCount + rhs.WrittenCount),
            long.CreateSaturating((Int128)WrittenBytes + rhs.WrittenBytes), long.CreateSaturating((Int128)RemainingBytes + rhs.RemainingBytes));
}

internal sealed record DeliveryPlan(Seq<PlannedFile> Files, long FreeBytes, FolderPath Folder) {
    internal sealed record Host((string Path, string Name) Location, (double Density, UnitSystem Unit) Print) {
        internal Option<Fin<CameraView>> MapCamera { get; init; }

        internal static IO<Host> Read(RhinoDoc doc, bool readMapCamera = false)
            => from host in RenderSettingsSource.Read(doc, settings => IO.lift(() => new Host((doc.Path, doc.Name), (settings.ImageDpi, settings.ImageUnitSystem))))
               from camera in Conversions.Present(readMapCamera, doc).Traverse(held => OutputExport.MapCamera(held).Try().runFin.As()).As()
               select host with { MapCamera = camera };
    }

    private sealed record Frame(KeptGeneration Saved, Option<CameraView> Camera, Option<Rectangle> Region, Option<Seq<RenderChannel>> Channels) {
        internal Option<Size> Size => Region.Map(static region => region.Size) | Camera.Map(static view => view.Pixels);

        internal static IO<Frame> Read(KeptGeneration saved)
            => (KeptFrames.Metadata(saved, KeptSize.Print) | @catch(static error => error.IsExpected && !error.IsCancellation && !error.Is(Errors.Cancelled),
                   static error => IO.lift(() => Session.Failed(error)).Map(Option<FrameMetadata>.None)))
               .Map(found => found.Match(Some: info => new Frame(saved, info.Camera, info.Region, info.Channels), None: () => new Frame(saved, None, None, None)));
    }

    private sealed record Quote((NamePart Stem, OutputName Name) Name, Func<FilePath, PlannedFile> File) {
        public Option<(KeptGeneration Source, OutputTarget Output)> Print { get; init; }
    }

    private sealed record Recipe(OutputCapture Capture, Option<FilePath> Document, Seq<QueuedRender> Views, Option<EncodedBytes> Companion,
        Seq<Option<EncodedBytes>> Grades, Seq<(NamePart Stem, OutputName Name)> Names);

    private sealed record Exposure(Guid Recipe, Option<CameraView> Lens, Seq<KeptGeneration> Frames, double Density, UnitSystem Unit);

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

    internal sealed record Selection(OutputCapture Capture, Seq<QueuedRender> Prints, LookLibrary Looks, Option<Guid> ActiveLook, EffectChain Stack,
        Option<HashMap<Guid, HashMap<int, KeptGeneration>>> Pinned, HashMap<Guid, EncodedBytes> Grades, Option<WorkId> Run) {
        internal HashMap<FileIdentity, (FolderPath Folder, OutputTarget Output, FileReceipt Receipt)> Published { get; init; }
        internal HashMap<Guid, OutputVersion> Versions { get; init; }

        internal bool UsesActiveCamera => Capture.ExportStMap && Prints.IsEmpty && Pinned.IsNone;

        internal static Selection Of(Workspace workspace) {
            bool retained = workspace.UsesRunPrints;
            return new(workspace.Queue.Output, workspace.Deliverable.Strict(), workspace.Looks, workspace.ActiveLook, workspace.Stack,
                Conversions.Present(retained, workspace.Run.Committed), retained ? workspace.Run.Grades : [], workspace.Run.Work.Filter(_ => retained).Map(static work => work.Id)) {
                Published = retained ? workspace.Run.Published : [],
                Versions = retained ? toHashMap(workspace.Deliverable.Choose(entry => workspace.Run.TakeOf(entry.Id)
                    .Bind(static take => take.Version).Map(version => (entry.Id, version)))) : [],
            };
        }

        internal IO<DeliveryPlan> Build(RhinoDoc doc, Option<Host> host = default, Option<LocalDate> date = default)
            => For(doc, Capture, Looks, ActiveLook, Stack, Prints, dated: date, pinned: Pinned, capturedGrades: Grades, host: host,
                published: Published, versions: Versions).Map(plan => plan with { Run = Run });
    }

    private static readonly StoreCodec<EffectChain> s_chain = EffectCatalog.Standard.Info;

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

    internal DeliverySize Size => DeliverySize.Of(Files);

    internal Fin<EffectChain> Grade(Guid entry) => Grades.Find(entry).IfNone(() => Stack);

    internal Fin<EffectChain> Grade(PlannedFile.Print print) => print.Output.UsesGrade ? Grade(print.View) : EffectChain.Empty;

    private static IO<Seq<KeptGeneration>> Kept(QueuedRender entry, Option<HashSet<SequenceNumber>> selected,
        Option<HashMap<int, KeptGeneration>> pinned)
        => pinned.Map(saved => IO.pure(toSeq(saved.Values.OrderBy(static frame => frame.Moment.To()))))
            .IfNone(() => entry.Series.IsSome ? KeptFrames.Index(entry.Id) : KeptFrames.At(entry.Id, 0).Map(static written => written.ToSeq()))
            .Map(moments => moments.Filter(frame => selected.Map(positions => positions.Contains(frame.Moment))
                .IfNone(pinned.IsSome || frame.Moment.To() < entry.Frames)).Strict());

    public static IO<DeliveryPlan> Of(Workspace workspace) => Selection.Of(workspace).Build(workspace.Document);

    internal static IO<DeliveryPlan> For(RhinoDoc doc, OutputCapture capture, LookLibrary looks, Option<Guid> activeLook, EffectChain stack, Seq<QueuedRender> prints,
        HashMap<Guid, HashSet<SequenceNumber>> included = default, Option<LocalDate> dated = default, Option<FilePath> original = default,
        Option<HashMap<Guid, HashMap<int, KeptGeneration>>> pinned = default, HashMap<Guid, EncodedBytes> capturedGrades = default, Option<Host> host = default,
        HashMap<FileIdentity, (FolderPath Folder, OutputTarget Output, FileReceipt Receipt)> published = default,
        HashMap<Guid, OutputVersion> versions = default)
        => from date in IO.lift(() => dated.IfNone(() => DarkroomPlugIn.Today))
           let liveMap = capture.ExportStMap && prints.IsEmpty && pinned.IsNone
           from setting in host.Match(Some: IO.pure, None: () => Host.Read(doc, liveMap))
           let frozen = toHashMap(prints.Choose(entry => capturedGrades.Find(entry.Id).Map(bytes => (entry.Id, s_chain.Decode(bytes)))))
           from naming in IO.lift(capture.NamingFor(setting.Location, looks, activeLook, stack, date, original))
           let document = naming.Document
           from folder in IO.lift(capture.Folder.Of(document))
           from free in Space(folder)
           from parts in IO.lift(capture.Parts)
           let printSettings = setting.Print
           let grades = toHashMap(prints.Map(entry => (entry.Id, frozen.Find(entry.Id).IfNone(() => looks.Resolve(entry.Look, stack)))))
           from kept in prints.MapM(entry =>
               from moments in Kept(entry, included.Find(entry.Id), pinned.Map(index => index.Find(entry.Id).IfNone([])))
               from frames in moments.MapM(Frame.Read)
               select (Entry: entry, Frames: frames))
           let ready = kept.Filter(static row => !row.Frames.IsEmpty).Strict()
           from camera in liveMap
               ? setting.MapCamera.Match(Some: IO.lift, None: () => OutputExport.MapCamera(doc)).Map(Some)
               : IO.pure(Option<CameraView>.None)
           from quotes in IO.lift(ready.Traverse(row => PrintNames.Of(row.Entry, naming)
               .Map(named => (row.Entry, Files: QuotedFiles(row, named, parts, grades.Find(row.Entry.Id).Bind(static result => result.ToOption()),
                   stack, printSettings, capture.ExportStMap)))).As())
           from extras in IO.lift(Auxiliary(capture, document, setting.Location.Name, camera.Filter(view => OutputExport.HasLensMap(view, stack))))
           let requested = (quotes.Bind(static row => row.Files) + extras).Strict()
           let names = requested.Map(static row => row.Name).Strict()
           let represented = quotes.Filter(static row => !row.Files.IsEmpty).Map(static row => row.Entry)
           from config in IO.lift(ConfigOf(capture, document, represented, grades, stack, names))
           from key in IO.lift(Identity(new Exposure(config, camera, ready.Bind(static row => row.Frames.Map(static frame => frame.Saved)), printSettings.Density, printSettings.Unit)))
           from journal in DeliveryReceipt.Located(key)
           from received in FilePublication.Read(journal, DeliveryReceipt.Codec)
           from reusable in received.IsSome || published.IsEmpty
               ? IO.pure(HashMap<int, (FilePath Path, FileReceipt Receipt)>())
               : Published(folder, capture.Output, requested, published, versions)
           from paths in Paths(folder, capture.Output, names, received, reusable.Map(static (_, row) => row.Path))
           from saved in received.Filter(static receipt => !receipt.Written.IsEmpty || receipt.Pending.Exists(static held => !held.Receipts.IsEmpty))
               .Map(receipt => new FolderAddress(folder, Owner: FolderOwner.Caller).Use(IO.lift(static () => DarkroomPlugIn.Now), store => receipt.Confirmed(store)))
               .IfNone(static () => IO.pure(Seq<FileReceipt>()))
           let files = requested.Zip(paths).Map(static row => row.First.File(row.Second)).Strict()
           select new DeliveryPlan(files, free, folder) {
               Capture = capture, Key = key, ConfigKey = config, Stack = stack, Grades = grades, Date = date, Names = names,
               PrintHost = Some(setting),
               FrozenGrades = toHashSet(frozen.Keys),
               Unmapped = capture.ExportStMap ? (liveMap ? 1 : ready.Sum(static row => row.Frames.Count))
                   - files.Count(static file => file is PlannedFile.Auxiliary { Export: OutputExport.StMap }) : 0,
           }.Measured(saved + toSeq(reusable.Values).Map(static row => row.Receipt));

    private static Seq<Quote> QuotedFiles((QueuedRender Entry, Seq<Frame> Frames) row, PrintNames named, Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts,
        Option<EffectChain> grade, EffectChain stack, (double Density, UnitSystem Unit) printSettings, bool lensMap) {
        Option<double> density = row.Entry.PrintDensity || Conversions.Present(printSettings.Density is > 0d and < double.PositiveInfinity, printSettings.Density);
        Option<RenderSize.Fixed> fixedSize = Optional(row.Entry.Size as RenderSize.Fixed);
        UnitSystem unit = fixedSize.Bind(static size => size.Print).Map(static print => print.Unit).IfNone(printSettings.Unit);
        return row.Frames.Bind(frame => {
            SequenceNumber moment = frame.Saved.Moment;
            Option<PixelExtent> extent = (frame.Size | fixedSize.Map(static size => size.Pixels))
                .Bind(static size => PixelExtent.Validated(size.Width, size.Height).ToOption());
            return parts.Map(part => new Quote(named.At(moment, part.Parts, part.Extension), path =>
                new PlannedFile.Print(frame.Saved, part.Target, path, extent.Map(size => part.Target.EstimatedBytes(size, grade.IfNone(stack), frame.Channels)).IfNone(0L)) {
                    LegacyTime = row.Entry.Series.Map(series => NodaTime.Duration.FromSeconds(moment.To() / series.Rate)),
                    PrintDensity = density, PrintUnit = unit, Extent = extent, Channels = frame.Channels,
                }) { Print = Some((frame.Saved, part.Target)) }) + Conversions.Present(lensMap, frame.Camera).Flatten().Filter(view => grade.Exists(look => OutputExport.HasLensMap(view, look)))
                    .Map(view => LensQuote(named.Lens(moment), view, frame.Region, Some(frame.Saved))).ToSeq();
        }).Strict();
    }

    internal DeliveryPlan Measured(Seq<FileReceipt> written) {
        HashMap<string, FileReceipt> receipts = toHashMap(written.Map(static receipt => (receipt.Key, receipt)));
        return this with {
            Files = Files.Map(file => file with { Receipt = Folder.RelativeKey(file.Destination).ToOption().Bind(receipts.Find) }).Strict(),
        };
    }

    internal IO<DeliveryPlan> Placed(Option<DeliveryReceipt> stored)
        => Paths(Folder, Capture.Output, Names, stored, toHashMap(Files.Map((file, index) =>
                file.Receipt.Map(_ => (index, file.Destination))).Somes()))
            .Map(paths => this with { Files = Files.Zip(paths).Map(static row => row.First with { Destination = row.Second }).Strict() });

    internal static IO<Unit> Verify(RhinoDoc doc, DeliveryPlan plan, RenderQueue queue, LookLibrary looks, Option<Guid> activeLook, EffectChain stack) {
        Seq<Guid> views = plan.Files.Choose(static file => file.Frame.Map(static frame => frame.Entry)).Distinct().Strict();
        HashMap<Guid, QueuedRender> planned = toHashMap(queue.Entries.Map(static entry => (entry.Id, entry)));
        Seq<QueuedRender> entries = views.Choose(planned.Find).Strict();
        Option<Fin<CameraView>> camera = plan.PrintHost.Bind(static setting => setting.MapCamera);
        return from host in Host.Read(doc, camera.IsSome)
               from naming in IO.lift(queue.Output.NamingFor(host.Location, looks, activeLook, stack, plan.Date))
               let document = naming.Document
               from folder in IO.lift(queue.Output.Folder.Of(document))
               from parts in IO.lift(queue.Output.Parts)
               let recipes = toHashMap(parts.Map(static part => (part.Target.Recipe, part)))
               from accepted in IO.lift(Fault.Unless(folder == plan.Folder && entries.Count == views.Count && queue.Output == plan.Capture
                   && plan.PrintHost.ForAll(setting => setting.Print == host.Print) && camera == host.MapCamera,
                   RhinoReason.Mismatched, nameof(DeliveryPlan)))
               let grades = toHashMap(entries.Map(entry => (entry.Id, plan.FrozenGrades.Contains(entry.Id)
                   ? plan.Grade(entry.Id) : looks.Resolve(entry.Look, stack))))
               from named in IO.lift(entries.Traverse(entry => PrintNames.Of(entry, naming).Map(names => (entry.Id, names))).As().Map(static rows => toHashMap(rows)))
               let names = plan.Files.Zip(plan.Names).Map(row => (from frame in row.First.Frame
                                                                  from entry in named.Find(frame.Entry)
                                                                  select row.First.Target.Bind(recipes.Find).Map(part => entry.At(frame.Moment, part.Parts, part.Extension))
                                                                      .IfNone(() => entry.Lens(frame.Moment))).IfNone(row.Second)).Strict()
               from config in IO.lift(ConfigOf(queue.Output, document, entries, grades, stack, names))
               from valid in IO.lift(Fault.Unless(config == plan.ConfigKey, RhinoReason.Mismatched, nameof(DeliveryPlan)))
               select unit;
    }

    private static Fin<Guid> ConfigOf(OutputCapture capture, Option<FilePath> document, Seq<QueuedRender> entries,
        HashMap<Guid, Fin<EffectChain>> grades, EffectChain stack, Seq<(NamePart Stem, OutputName Name)> names)
        => from companion in Conversions.Present(capture.ExportLut || (capture.ExportStMap && entries.IsEmpty), stack).Traverse(s_chain.Encode).As()
           from looks in capture.ExportStMap || capture.Targets.Exists(static target => target.UsesGrade)
               ? entries.Traverse(entry => grades.Find(entry.Id).Bind(static grade => grade.ToOption()).Traverse(s_chain.Encode).As()).As()
               : Seq<Option<EncodedBytes>>()
           from key in Identity(new Recipe(capture, document, entries, companion, looks, names))
           select key;

    private static Fin<Guid> Identity<T>(T recipe) where T : notnull
        => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(recipe)
            .Map(static content => ContentKeys.Of(typeof(T).Name, content.Bytes.Span).Id);

    private static Fin<Seq<Quote>> Auxiliary(OutputCapture capture, Option<FilePath> document, string title, Option<CameraView> camera) {
        FileOutput output = capture.Output;
        OutputExport.Lut lut = OutputExport.Lut.Default;
        int samples = lut.Table.Size;
        return !capture.ExportLut && camera.IsNone ? Seq<Quote>() :
            capture.StemIn(document, title).Bind(stem => lut.Extension.ToFin(Fault.Of(FinishingReason.Missing, lut)).Map(extension =>
                Conversions.Present(capture.ExportLut, new Quote((stem, new OutputName([], output.Version, [NamePart.Create("look")], None, extension)),
                    path => new PlannedFile.Auxiliary(lut, path, (long)samples * samples * samples * 3 * 12))).ToSeq()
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

    private static IO<HashMap<int, (FilePath Path, FileReceipt Receipt)>> Published(FolderPath folder, FileOutput output, Seq<Quote> quotes,
        HashMap<FileIdentity, (FolderPath Folder, OutputTarget Output, FileReceipt Receipt)> published, HashMap<Guid, OutputVersion> versions) {
        Seq<(int Index, (NamePart Stem, OutputName Name) Name, FileReceipt Receipt, FilePath Path)> candidates = quotes.Map((quote, index) =>
            from print in quote.Print
            from written in published.Find(new FileIdentity.Print(print.Source, print.Output.Recipe))
                .Filter(held => held.Folder == folder && held.Output == print.Output)
            from path in FilePath.From(Path.Join(folder.To(), written.Receipt.Key)).ToOption()
            where folder.RelativeKey(path).ToOption().Exists(key => string.Equals(key, written.Receipt.Key, StringComparison.Ordinal))
            from version in quote.Name.Name.Version is OutputVersioning.Next
                ? versions.Find(print.Source.Entry).Map<OutputVersioning>(static number => new OutputVersioning.Pinned(number))
                : Some(quote.Name.Name.Version)
            select (index, (quote.Name.Stem, quote.Name.Name with { Version = version }), written.Receipt, path)).Somes().Strict();
        return candidates.IsEmpty ? IO.pure(HashMap<int, (FilePath, FileReceipt)>()) :
            from named in OutputName.Plan(folder, candidates.Map(static row => row.Name), output.Convention, FileWriteMode.Overwrite)
            let matched = candidates.Zip(named).Filter(static pair => pair.First.Path == pair.Second.Path).Map(static row => row.First)
            from confirmed in new FolderAddress(folder, Owner: FolderOwner.Caller).Use(IO.lift(static () => DarkroomPlugIn.Now), store =>
                matched.MapM(row => store.Run(row.Receipt.Confirm()).Map(found => Conversions.Present(found, (row.Index, (row.Path, row.Receipt))))))
            select toHashMap(confirmed.Somes());
    }

    private static IO<Seq<FilePath>> Paths(FolderPath folder, FileOutput output, Seq<(NamePart Stem, OutputName Name)> names,
        Option<DeliveryReceipt> stored, HashMap<int, FilePath> reusable)
        => stored.Match(
            Some: receipt => IO.lift(Fault.Unless(receipt.Paths.Count == names.Count && receipt.Paths.ForAll(path => folder.RelativeKey(path).IsSucc),
                StorageReason.Corrupt, receipt.Paths).Map(_ => receipt.Paths)),
            None: () => {
                Seq<(int Index, (NamePart Stem, OutputName Name) Name)> missing = names.Map((name, index) => (Index: index, Name: name))
                    .Filter(row => !reusable.ContainsKey(row.Index)).Strict();
                return OutputName.Plan(folder, missing.Map(static row => row.Name), output.Convention, output.Mode)
                    .Map(rows => toSeq(reusable.AsIterable().Concat(missing.Zip(rows, static (row, placed) => (Key: row.Index, Value: placed.Path)))
                        .OrderBy(static row => row.Key).Select(static row => row.Value)).Strict());
            });

    internal static IO<long> Space(FolderPath folder)
        => IO.lift(() => toSeq(LanguageExt.List.unfold(Some(new DirectoryInfo(folder.To())), static row => row.Map(directory => (directory, Optional(directory.Parent)))))
            .Find(static directory => directory.Exists)
            .Map(static parent => new DriveInfo(parent.FullName).AvailableFreeSpace).IfNone(0L));
}
