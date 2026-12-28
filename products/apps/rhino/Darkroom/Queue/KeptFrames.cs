using System.Drawing;
using System.Globalization;
using System.Net.Mime;
using Darkroom.Cameras;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Rasm.Editing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class KeptSize {
    public static readonly KeptSize Picture = new(nameof(Picture), NamePart.Create(nameof(Picture)));
    public static readonly KeptSize Print = new(nameof(Print), NamePart.Create(nameof(Print)));

    public NamePart File { get; }
}

internal sealed record KeptGeneration(Guid Entry, SequenceNumber Moment, long Generation, DateTime Written);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KeptFrames {
    private static readonly FileExtension s_attempt = FileExtension.Create(".receipt");
    private static readonly FileExtension s_layers = FileExtension.Create(".exr");
    private static readonly FileExtension s_chosen = FileExtension.Create(".chosen");
    private static readonly NamePart s_kept = NamePart.Create("Kept");
    private static readonly StoreCodec<ViewFrames> s_choices = DictionaryCodec.Info<ViewFrames>();
    private static readonly Atom<HashMap<Guid, KeptGeneration>> s_latest = Atom(HashMap<Guid, KeptGeneration>());
    private static readonly FileCache<FrameMetadata> s_metadata = new(static path => IO.lift(FilePath.From(path)).Bind(static file => FrameMetadata.Read(file)));

    private static readonly Atom<Option<KeptGeneration>> s_published = Atom(Option<KeptGeneration>.None);

    internal static HostEvent<KeptGeneration> Changed { get; } = HostEvent.Of(s_published).Choose(identity);

    // --- [STORAGE]

    internal static Option<long> Revision(Guid entry) => s_latest.Value.Find(entry).Map(static frame => frame.Generation);

    public static IO<FolderPath> Folder
        => QueueSettings.Read.Bind(static settings => settings.Location).Bind(static folder => IO.lift(() => folder.Subfolder([s_kept])));

    public static IO<long> Bytes
        => Scanned(static folder => new DirectoryInfo(folder.To()) switch {
            { Exists: true } held => held.EnumerateFiles("*", SearchOption.AllDirectories).Sum(static file => file.Length),
            _ => 0L,
        });

    public static IO<Unit> Clear(HashSet<Guid> except)
        => Scanned(static folder => Directories(folder.To()).Choose(static path =>
                Guid.TryParseExact(Path.GetFileName(path), "N", out Guid entry) ? Some(entry) : None).Strict())
            .Bind(entries => Drop(entries.Filter(entry => !except.Contains(entry))));

    public static IO<Unit> Keep(Guid entry, int moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default)
        => IO.lift(SequenceNumber.From(moment)).Bind(number => Save(entry, number, frame, side, stamp)).Map(unit);

    internal static IO<KeptGeneration> Capture(RenderedView view, Guid entry, SequenceNumber moment, int side, EffectChain grade, Option<DocumentStamp> stamp = default, Option<Guid> attempt = default)
        => from captured in stamp.Map(IO.pure).IfNone(() => DocumentStamp.Of(view.Document))
           from run in GradeEffect.Definition.Run(Some(view.Document), grade)
           from kept in Save(entry, moment, view, run.Working, side, Some(captured), attempt)
           select kept;

    internal static IO<KeptGeneration> Save(Guid entry, SequenceNumber moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default)
        => IO.lift(() => frame.Rendered).Bind(view => Save(entry, moment, view, frame.Working, side, stamp || frame.Stamp));

    private static IO<KeptGeneration> Save(Guid entry, SequenceNumber moment, RenderedView view, Gamut working, int side, Option<DocumentStamp> stamp, Option<Guid> attempt = default) {
        IO<KeptGeneration> Staged(FolderPath folder)
            => IO.lift(() => FolderPath.From(Directory.CreateDirectory(Path.Join(folder.To(), $".{Guid.CreateVersion7():N}")).FullName))
                .Using(staging =>
                    from size in view.Frame.Size
                    from kept in FrameArchive.Keep(view, working, DarkroomPlugIn.Clock, (Layers: staging[KeptSize.Print.File, s_layers], LongSide: Option<int>.None)
                        .Cons(Conversions.Present(side < int.Max(size.Width, size.Height), (Layers: staging[KeptSize.Picture.File, s_layers], LongSide: Some(side))).ToSeq()), stamp)
                    from recorded in attempt.Traverse(id => IO.lift(NamePart.From(id.ToString("N")))
                        .Bind(name => FilePublication.Write(staging[name, s_attempt], static _ => unitIO))).As()
                    from scope in IO.lift(NamePart.From(entry.ToString("N")))
                    from published in FilePublication.Serialized(new FolderAddress(folder), scope,
                        Matched(folder, entry, moment, stamp, attempt).Bind(existing =>
                            existing.Match(Some: IO.pure, None: () => Publish(folder, staging, entry, moment))).Uninterrupted)
                    select published, static staging => IO.lift(() => DeleteFolder(staging.To())));

        return from valid in IO.lift(Fault.Unless(side > 0, RhinoReason.OutOfRange, side))
               from folder in Folder
               from saved in IO.liftAsync(env => Task.Run(() => Staged(folder).RunAsync(env).AsTask(), env.Token))
               select saved;
    }

    internal static IO<Option<KeptGeneration>> Recover(Guid entry, SequenceNumber moment, DocumentStamp stamp, Guid attempt)
        => Folder.Bind(folder => Matched(folder, entry, moment, Some(stamp), Some(attempt)));

    private static IO<Option<KeptGeneration>> Matched(FolderPath folder, Guid entry, SequenceNumber moment,
        Option<DocumentStamp> stamp, Option<Guid> attempt) {
        return (from id in attempt
                from snapshot in stamp
                select IO.lift(NamePart.From(id.ToString("N"))).Bind(receipt => Candidates(receipt).Bind(candidates =>
                    candidates.FoldWhileM(Option<KeptGeneration>.None, (_, candidate) => Read(snapshot, candidate)))))
            .IfNone(static () => IO.pure(Option<KeptGeneration>.None));

        IO<Seq<(SequenceNumber Moment, long Generation, FolderPath Folder)>> Candidates(NamePart receipt)
            => IO.lift(() => toSeq(Rows(folder, entry, Some(moment.To()))
                .Where(row => File.Exists(row.Folder[receipt, s_attempt].To()))
                .OrderByDescending(static row => row.Generation)).Strict());

        IO<Next<Option<KeptGeneration>, Option<KeptGeneration>>> Read(DocumentStamp snapshot, (SequenceNumber Moment, long Generation, FolderPath Folder) candidate)
            => s_metadata.Read(candidate.Folder[KeptSize.Print.File, s_layers].To()).Bind(header => IO.lift(header.Stamp).Map(held =>
                held == Some(snapshot)
                    ? Next.Done<Option<KeptGeneration>, Option<KeptGeneration>>(Some(Reference(entry, candidate.Moment, candidate.Generation, candidate.Folder)))
                    : Next.Loop<Option<KeptGeneration>, Option<KeptGeneration>>(None)));
    }

    private static IO<KeptGeneration> Publish(FolderPath folder, FolderPath staging, Guid entry, SequenceNumber number)
        => from last in IO.lift(() => Rows(folder, entry, Some(number.To())).Select(static row => row.Generation).DefaultIfEmpty().Max())
           from available in IO.lift(Fault.Unless(last < long.MaxValue, StorageReason.Invalid, (entry, number, last)))
           let generation = long.Max(last + 1, DarkroomPlugIn.Clock.GetUtcNow().UtcTicks)
           let parent = MomentFolder(folder, entry, number.To())
           from target in IO.lift(FolderPath.From(Path.Join(parent, Suffix(generation))))
           from created in IO.lift(() => Directory.CreateDirectory(parent))
           from published in FilePublication.PublishDirectory(staging, target)
           from reference in IO.lift(() => Reference(entry, number, generation, target))
           from changed in s_latest.SwapIO(frames => frames.AddOrUpdate(entry, reference))
           from notified in s_published.SwapIO(_ => Some(reference))
           select reference;

    public static IO<Unit> Drop(Seq<Guid> entries) => entries.IsEmpty ? unitIO : Folder.Bind(folder => entries.Distinct().IterM(entry =>
        IO.lift(NamePart.From(entry.ToString("N"))).Bind(scope => FilePublication.Serialized(new FolderAddress(folder), scope,
            IO.lift(() => DeleteFolder(EntryFolder(folder, entry))) >> s_latest.SwapIO(frames => frames.Remove(entry)).Map(unit)))));

    // --- [CHOICES]

    internal static IO<KeptGeneration> Restore(KeptGeneration kept)
        => from folder in Folder
           from print in Scanned(held => Located(held, kept, KeptSize.Print)).Bind(found => IO.lift(found.ToFin(Fault.Of(FinishingReason.Missing, kept))))
           from scope in IO.lift(NamePart.From(kept.Entry.ToString("N")))
           from restored in IO.lift(() => FolderPath.From(Directory.CreateDirectory(Path.Join(folder.To(), $".{Guid.CreateVersion7():N}")).FullName))
               .Using(staging => IO.lift(() => toSeq(KeptSize.Items).Map(static size => size.File)
                       .Filter(name => File.Exists(print.Folder[name, s_layers].To()))
                       .Iter(name => File.Copy(print.Folder[name, s_layers].To(), staging[name, s_layers].To())))
                   >> FilePublication.Serialized(new FolderAddress(folder), scope, Publish(folder, staging, kept.Entry, kept.Moment).Uninterrupted),
                   static staging => IO.lift(() => DeleteFolder(staging.To())))
           select restored;

    internal static IO<Unit> Choose(Guid job, KeptGeneration frame)
        => from folder in Folder
           from scope in IO.lift(NamePart.From(frame.Entry.ToString("N")))
           from file in IO.lift(Choices(folder, job, frame.Entry))
           from written in FilePublication.Serialized(new FolderAddress(folder), scope,
               FilePublication.Read(file, s_choices).Bind(held => FilePublication.Write(file, held.IfNone(static () => new ViewFrames([])).With(frame), s_choices)).Uninterrupted)
           from notified in s_published.SwapIO(_ => Some(frame))
           select unit;

    internal static IO<HashMap<int, KeptGeneration>> Chosen(Guid job, Guid entry)
        => from folder in Folder
           from file in IO.lift(Choices(folder, job, entry))
           from held in FilePublication.Read(file, s_choices)
           select held.Map(static choices => choices.Frames).IfNone([]);

    private static Fin<FilePath> Choices(FolderPath folder, Guid job, Guid entry)
        => from scope in NamePart.From(entry.ToString("N"))
           from name in NamePart.From(job.ToString("N"))
           from place in folder.Subfolder([scope])
           select place[name, s_chosen];

    private static Unit DeleteFolder(string path) => Conversions.Present(Directory.Exists(path), path).Iter(static dir => Directory.Delete(dir, recursive: true));

    // --- [GENERATIONS]

    private static string EntryFolder(FolderPath folder, Guid entry) => Path.Join(folder.To(), entry.ToString("N"));

    private static string MomentsFolder(FolderPath folder, Guid entry) => Path.Join(EntryFolder(folder, entry), nameof(SequenceNumber));

    private static string MomentFolder(FolderPath folder, Guid entry, int moment)
        => Path.Join(MomentsFolder(folder, entry), moment.ToString(CultureInfo.InvariantCulture));

    private static string Suffix(long generation) => generation.ToString("D19", CultureInfo.InvariantCulture);

    private static KeptGeneration Reference(Guid entry, SequenceNumber moment, long generation, FolderPath path)
        => new(entry, moment, generation, File.GetLastWriteTimeUtc(path[KeptSize.Print.File, s_layers].To()));

    private static System.Collections.Generic.IEnumerable<(SequenceNumber Moment, long Generation, FolderPath Folder)> Rows(
        FolderPath folder, Guid entry, Option<int> moment = default) {
        Seq<string> locations = moment.Map(at => Seq(MomentFolder(folder, entry, at))).IfNone(() => Directories(MomentsFolder(folder, entry)));
        return locations.AsEnumerable().SelectMany(parent => (moment || IndexNumber(Path.GetFileName(parent))).ToSeq().Bind(number =>
            Directories(parent).Choose(path => Generation(path, number, Path.GetFileName(path)))));

        static Option<int> IndexNumber(string name) => int.TryParse(name, NumberStyles.None, CultureInfo.InvariantCulture, out int index) ? Some(index) : None;

        static Option<(SequenceNumber Moment, long Generation, FolderPath Folder)> Generation(string dir, int index, string suffix)
            => suffix.Length is 19 && long.TryParse(suffix, NumberStyles.None, CultureInfo.InvariantCulture, out long generation) && generation > 0
                ? from number in SequenceNumber.From(index).ToOption()
                  from located in FolderPath.From(dir).ToOption()
                  where File.Exists(located[KeptSize.Print.File, s_layers].To())
                  select (number, generation, located)
                : None;
    }

    private static Seq<string> Directories(string directory) => Directory.Exists(directory) ? toSeq(Directory.EnumerateDirectories(directory)) : [];

    private static Seq<KeptGeneration> Frames(FolderPath folder, Guid entry, int moment, Option<KeptGeneration> before = default)
        => toSeq(Rows(folder, entry, Some(moment)).Where(row => before.ForAll(kept => row.Generation < kept.Generation))
            .OrderByDescending(static row => row.Generation).Select(row => Reference(entry, row.Moment, row.Generation, row.Folder)));

    private static Option<FilePath> Located(FolderPath folder, KeptGeneration kept, KeptSize size)
        => from held in FolderPath.From(Path.Join(MomentFolder(folder, kept.Entry, kept.Moment.To()), Suffix(kept.Generation))).ToOption()
           let print = held[KeptSize.Print.File, s_layers]
           where File.Exists(print.To()) && File.GetLastWriteTimeUtc(print.To()) == kept.Written
           let requested = held[size.File, s_layers]
           select size == KeptSize.Picture && File.Exists(requested.To()) ? requested : print;

    private static IO<T> Scanned<T>(Func<FolderPath, T> scan)
        => Folder.Bind(folder => IO.liftAsync(env => Task.Run(() => scan(folder), env.Token)));

    // --- [READS]

    internal static IO<(Option<KeptGeneration> Current, Option<KeptGeneration> Previous)> Pair(Guid entry, int moment, Option<KeptGeneration> pin = default)
        => Scanned(folder => {
            Seq<KeptGeneration> newest = Frames(folder, entry, moment, pin).Take(2).Strict();
            return (pin || newest.Head, newest.At(pin.IsSome ? 0 : 1));
        });

    internal static IO<Option<KeptGeneration>> At(Guid entry, int moment, bool previous = false)
        => Scanned(folder => Frames(folder, entry, moment).At(previous ? 1 : 0));

    internal static IO<Seq<KeptGeneration>> Index(Guid entry)
        => Scanned(folder => toSeq(Rows(folder, entry).GroupBy(static row => row.Moment).OrderBy(static group => group.Key.To())
            .Select(group => group.MaxBy(static row => row.Generation))
            .Select(row => Reference(entry, row.Moment, row.Generation, row.Folder))).Strict());

    [Description("The animation a print belongs to, that print among the newest ones of the other frames")]
    internal static IO<Option<FrameSequence>> Shot(RhinoDoc doc, KeptGeneration kept)
        => ViewList.Rate(doc, kept.Entry).Bind(found => found.Traverse(rate => Scanned(folder => new FrameSequence(rate, toHashMap(Rows(folder, kept.Entry)
            .GroupBy(static row => row.Moment.To())
            .Select(moment => (moment.Key, moment.OrderByDescending(row => (moment.Key == kept.Moment.To() && row.Generation == kept.Generation, row.Generation)).First().Folder))
            .Select(static row => (row.Key, toSeq(KeptSize.Items).Map(size => row.Folder[size.File, s_layers]).Filter(static file => File.Exists(file.To())).Strict())))))).As());

    internal static IO<Option<GradedFrame>> Find(RhinoDoc doc, KeptGeneration kept, KeptSize size)
        => Scanned(folder => Located(folder, kept, size)).Bind(located => located.Traverse(path =>
            GradeEffect.Definition.Run(Some(doc), EffectChain.Empty).Bind(run => GradedFrame.Read(run with { Shot = Shot(doc, kept) }, path))).As());

    internal static IO<T> Reading<T>(RhinoDoc doc, KeptGeneration kept, KeptSize size, Func<RenderedView, IO<T>> read)
        => Scanned(folder => Located(folder, kept, size)).Bind(located => IO.lift(located.ToFin(Fault.Of(FinishingReason.Missing, kept))))
            .Bind(path => FrameArchive.Open(path, archive => read(archive.Rendered(doc) with { Shot = Shot(doc, kept) }), document: Some(doc)));

    public static IO<Option<GradedFrame>> Find(RhinoDoc doc, Guid entry, int moment, KeptSize size, bool previous = false)
        => At(entry, moment, previous).Bind(found => found.Traverse(kept => Find(doc, kept, size)).As().Map(static read => read.Flatten()));

    public static IO<Option<DocumentStamp>> Stamp(Guid entry, int moment, KeptSize size)
        => from kept in At(entry, moment)
           from located in kept.Traverse(frame => Metadata(frame, size)).As()
           from stamp in IO.lift(located.Flatten().Traverse(static header => header.Stamp).As())
           select stamp.Flatten();

    internal static IO<Option<FrameMetadata>> Metadata(KeptGeneration kept, KeptSize size)
        => Scanned(folder => Located(folder, kept, size)).Bind(located => located.Traverse(static path => s_metadata.Read(path.To())).As());

    internal static IO<(HashMap<Guid, KeptGeneration> Kept, HashMap<Guid, KeptGeneration> RunPrints)> ReadIndex(
        Seq<Guid> entries, HashMap<Guid, HashMap<int, KeptGeneration>> committed = default)
        => entries.IsEmpty && committed.IsEmpty ? IO.pure((HashMap<Guid, KeptGeneration>(), HashMap<Guid, KeptGeneration>())) :
           from cached in s_latest.ValueIO
           from index in Scanned(folder => (
               Kept: toHashMap(entries.Choose(entry => Rows(folder, entry).Select(static row => Some(row)).DefaultIfEmpty()
                   .MaxBy(static row => row.Map(static frame => frame.Generation).IfNone(0L))
                   .Map(row => (entry, Reference(entry, row.Moment, row.Generation, row.Folder))))),
               RunPrints: toHashMap(committed.AsIterable().Choose(row => Optional(row.Value.Values
                       .Where(frame => Located(folder, frame, KeptSize.Print).IsSome).MinBy(static frame => frame.Moment.To()))
                   .Map(frame => (row.Key, frame))))))
           from stored in s_latest.SwapMaybeIO(current => {
               HashMap<Guid, KeptGeneration> next = entries.Filter(entry => current.Find(entry) == cached.Find(entry))
                   .Fold(current, (held, entry) => index.Kept.Find(entry).Match(Some: frame => held.AddOrUpdate(entry, frame), None: () => held.Remove(entry)));
               return Conversions.Present(next != current, next);
           })
           select index;

    // --- [PICTURES]

    public static IO<KeptGeneration> Patch(KeptGeneration source, GradedFrame prior, IRenderedFrame patch, Rectangle region, int side,
        Option<DocumentStamp> stamp = default, int feather = 32)
        => use(prior.Patched(patch, region, feather, stamp))
            .Bind(frame => Save(source.Entry, source.Moment, frame, side, stamp)).Bracket();

    public static IO<Option<PushAttachment>> PhonePicture(RhinoDoc doc, KeptGeneration print, EffectChain stack)
        => Find(doc, print, KeptSize.Picture).Bind(found => found.Traverse(frame =>
            (from kept in use(() => frame)
             from run in GradeEffect.Definition.Run(Some(doc), stack)
             from pixels in kept.Proxy(1280, proxy => (run with { Depth = Some(OutputDepth.UInt8), Camera = Some(kept.Camera) }).Rendered(proxy))
             from codec in IO.lift(JpegCodec.Validated(82, JpegColor.Ratio420))
             from metadata in OutputTarget.Metadata(doc, Some(frame.Camera))
             from bytes in use(static () => new MemoryStream())
             from written in new ImageFile.Jpeg(pixels, codec).Write(metadata, bytes)
             select new PushAttachment($"{print.Entry:N}{ImageFormat.Jpeg.Extension}", MediaTypeNames.Image.Jpeg, bytes.ToArray())).Bracket()).As());
}

internal static class RenderPreview {
    internal static IO<Unit> Render(RhinoDoc doc, QueuedRender draft)
        => from camera in CameraNavigation.Stop(doc)
           from settings in QueueSettings.Read
           from queue in ViewList.Read(doc)
           let entry = queue.Equivalent(draft).Map(existing => draft with { Id = existing.Id }).IfNone(draft)
           from view in Workspace.ViewOf(doc).Read
           from current in LookLibrary.ReadWithGrade(doc)
           from grade in current.Looks.Resolve(doc, entry.Look, current.Grade.Stack)
           let moment = int.Clamp(view.Head.Bind(held => held.CameraFrame.Filter(frame => frame.Entry == entry.Id).Map(static frame => frame.Frame)
               || held.Entry.Filter(id => id == entry.Id).Map(_ => held.Moment)).IfNone(0), 0, int.Max(0, entry.Frames - 1))
           from job in entry.JobFor(doc)
           from selected in entry.PreviewMoment(doc, moment, job.Camera)
           from accepted in Accept(doc, job.At(selected.Moment, selected.Previous), settings)
           from added in unless(queue.Entries.Exists(held => held.Id == entry.Id), ViewList.Of(doc).Write(new Commit<ViewList>(
               Wording.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), current => current.Added(entry)))).As()
           from started in Preview(
               from stamp in DocumentStamp.Of(doc)
               from saved in job.At(selected.Moment, selected.Previous).Render(doc, view =>
                   KeptFrames.Capture(view, entry.Id, selected.Moment.Number.IfNone(SequenceNumber.MinValue), settings.PreviewSide, grade, Some(stamp)))
               from shown in ShowPrint(doc, saved, Some(grade))
               select unit)
           select unit;

    internal static IO<Unit> Repair(RhinoDoc doc, QueuedRender entry, KeptGeneration source, RenderRegion.Share area, Option<Guid> run)
        => from camera in CameraNavigation.Stop(doc)
           from settings in QueueSettings.Read
           from matching in IO.lift(Fault.Unless(source.Entry == entry.Id, RhinoReason.Mismatched, (entry.Id, source)))
           from started in Preview(
               from found in KeptFrames.Find(doc, source, KeptSize.Print)
               from prior in use(IO.lift(found.ToFin(Fault.Of(FinishingReason.Missing, source))))
               from region in RenderSettingsSource.Read(doc, settings => use(() => settings.SafeFrame)
                   .Bind(safe => IO.lift(area.Of(prior.Camera.Pixels, safe))).Bracket())
               from cropped in IO.lift(prior.Camera.Cropped(region))
               let tile = entry with {
                   View = new RenderView.Active(),
                   SourceId = None,
                   Framing = None,
                   Size = new RenderSize.Fixed(region.Size),
                   Region = new RenderRegion.Full(),
                   Overscan = 0d,
                   Series = entry.Series.Filter(static series => !series.Moves),
               }
               from job in tile.JobFor(doc).Map(planned => planned with { Camera = Some(cropped), Closes = true })
               from selected in tile.PreviewMoment(doc, source.Moment.To(), None)
               let moment = new JobFrame(Some(source.Moment), prior.Time) { Settings = selected.Moment.Settings }
               from accepted in Accept(doc, job.At(moment), settings)
               from stamp in DocumentStamp.Of(doc)
               from merged in job.At(moment).Render(doc, view =>
                   GradeEffect.Definition.Run(Some(doc), EffectChain.Empty)
                       .Bind(run => use(GradedFrame.Open(run with { Working = prior.Working }, view)))
                       .Bind(rendered => KeptFrames.Patch(source, prior, rendered, region, settings.PreviewSide, Some(stamp))))
               from chosen in run.Traverse(id => KeptFrames.Choose(id, merged)).As()
               from shown in ShowPrint(doc, merged, replaced: Some(source))
               let share = (double)region.Width * region.Height / ((double)prior.Extent.Width * prior.Extent.Height)
               from said in Notice.Tell(Wording.Write(LocalText.Culture, "Pill.Repaired",
                   ("share", LocalText.Culture.Figure(share, "P0"))))
               select unit)
           select unit;

    internal static IO<Unit> Use(RhinoDoc doc, KeptGeneration source, Option<Guid> run)
        => from restored in KeptFrames.Restore(source)
           from chosen in run.Traverse(id => KeptFrames.Choose(id, restored)).As()
           from shown in ShowPrint(doc, restored, replaced: Some(source))
           from told in ViewRendering.Signal
           select unit;

    private static IO<Unit> Accept(RhinoDoc doc, RenderJob job, QueueSettings settings)
        => RenderFindings.Of(new RenderPlan(doc, [job], []) { Reserve = settings.FreeSpace })
            .Bind(static findings => IO.lift(findings.Accepted));

    private static IO<Unit> ShowPrint(RhinoDoc doc, KeptGeneration kept, Option<EffectChain> grade = default, Option<KeptGeneration> replaced = default)
        => Workspace.Write(doc, view => view with {
            Entry = Some(kept.Entry),
            Moment = kept.Moment.To(),
            PinnedPrints = HashMap((kept.Moment.To(), kept)),
            PinnedGrade = grade || view.PinnedGrade.Filter(_ => replaced.Exists(source => view.PinnedPrints.Find(source.Moment.To()) == Some(source))),
        });

    private static IO<Unit> Preview(IO<Unit> render)
        => IO.lift(() => ignore(Session.StartAsync(render.Bracket().Ensuring(ViewRendering.Signal))));
}
