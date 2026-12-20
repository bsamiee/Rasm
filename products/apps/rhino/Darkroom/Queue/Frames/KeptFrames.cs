using System.Drawing;
using System.Globalization;
using System.Text;
using BitFaster.Caching.Lru;
using BitFaster.Caching;
using Darkroom.Looks;
using Darkroom.Output;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Frames;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class KeptSize {
    public static readonly KeptSize Picture = new(nameof(Picture), NamePart.Create(nameof(Picture)));
    public static readonly KeptSize Print = new(nameof(Print), NamePart.Create(nameof(Print)));

    public NamePart File { get; }
}

internal sealed record KeptGeneration(Guid Entry, SequenceNumber Moment, long Generation, DateTime Written);

internal sealed record KeptMetadata(Option<CameraView> Camera, Option<Rectangle> Region, Option<Seq<RenderChannel>> Channels, Fin<Option<DocumentStamp>> Stamp);

// --- [STORAGE] -------------------------------------------------------------------------

internal static class KeptFrames {
    private static readonly FileExtension s_layers = FileExtension.Create(".exr");
    private static readonly Atom<HashMap<Guid, KeptGeneration>> s_latest = Atom(HashMap<Guid, KeptGeneration>());
    private static readonly ICache<(KeptGeneration Kept, FilePath Path), KeptMetadata> s_metadata =
        new ConcurrentLruBuilder<(KeptGeneration, FilePath), KeptMetadata>().Build();

    private static event EventHandler<KeptGeneration>? Published;

    internal static HostEvent<KeptGeneration> Changed { get; } =
        HostEvent.Of<KeptGeneration>(static handler => Published += handler, static handler => Published -= handler);

    internal static Option<long> Revision(Guid entry) => s_latest.Value.Find(entry).Map(static frame => frame.Generation);

    public static IO<FolderPath> Folder
        => IO.lift(static () => Session.PlugIn.Bind(static plugin => FolderPath.From(Path.Join(plugin.SettingsDirectory, "Kept"))));

    public static IO<Unit> Keep(Guid entry, int moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default)
        => IO.lift(SequenceNumber.From(moment)).Bind(number => Save(entry, number, frame, side, stamp)).Map(unit);

    internal static IO<KeptGeneration> Capture(TakeFrame take, Guid entry, int side, EffectChain grade, Option<DocumentStamp> stamp = default)
        => (from captured in stamp.Map(IO.pure).IfNone(() => DocumentEvents.Stamp(take.Document))
            from run in DarkroomEffect.Definition.Run(Some(take.Document), grade)
            from frame in use(GradedFrame.Open(run, take, Some(captured)))
            from kept in Save(entry, take.Moment.Number.IfNone(SequenceNumber.MinValue), frame, side)
            select kept).Bracket();

    internal static IO<KeptGeneration> Save(Guid entry, SequenceNumber moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default) {
        IO<KeptGeneration> Staged(FolderPath folder)
            => IO.lift(() => FolderPath.From(Directory.CreateDirectory(Path.Join(folder.To(), $".{Guid.CreateVersion7():N}")).FullName))
                .Using(staging => {
                    int longSide = int.Max(frame.Extent.Width, frame.Extent.Height);
                    return frame.Keep(DarkroomPlugIn.Clock, staging[KeptSize.Print.File, s_layers], longSide, stamp)
                        >> when(side < longSide, frame.Keep(DarkroomPlugIn.Clock, staging[KeptSize.Picture.File, s_layers], side, stamp)).As()
                        >> FilePublication.Serialized(folder, EntryName(entry), Publish(folder, staging, entry, moment).Uninterrupted);
                }, static staging => IO.lift(() => DeleteFolder(staging.To())));

        return from valid in IO.lift(Fault.Unless(side > 0, RhinoReason.OutOfRange, side))
               from folder in Folder
               from saved in IO.liftAsync(env => Task.Run(() => Staged(folder).RunAsync(env).AsTask(), env.Token))
               select saved;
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
           from notified in IO.lift(() => Published?.Invoke(null, reference))
           select reference;

    public static IO<Unit> Drop(Seq<Guid> entries) => entries.IsEmpty ? unitIO : Folder.Bind(folder => entries.Distinct().IterM(entry =>
        FilePublication.Serialized(folder, EntryName(entry),
            IO.lift(() => DeleteFolder(EntryFolder(folder, entry))) >> s_latest.SwapIO(frames => frames.Remove(entry)).Map(unit))));

    private static Unit DeleteFolder(string path) => Conversions.Present(Directory.Exists(path), path).Iter(static dir => Directory.Delete(dir, recursive: true));

    // --- [GENERATIONS]

    private static NamePart EntryName(Guid entry) => NamePart.Create(entry.ToString("N"));

    private static string EntryFolder(FolderPath folder, Guid entry) => Path.Join(folder.To(), EntryName(entry).To());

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
                Directories(parent).Choose(path => Generation(path, number, Path.GetFileName(path)))))
            .Concat(Directories(EntryFolder(folder, entry), moment.Map(static at => string.Create(CultureInfo.InvariantCulture, $"{at}.*")).IfNone("*"))
                .Choose(path => Path.GetExtension(path) is ['.', .. var suffix]
                    ? IndexNumber(Path.GetFileNameWithoutExtension(path)).Bind(number => Generation(path, number, suffix)) : None));

        static Option<int> IndexNumber(string name) => int.TryParse(name, NumberStyles.None, CultureInfo.InvariantCulture, out int index) ? Some(index) : None;

        static Option<(SequenceNumber Moment, long Generation, FolderPath Folder)> Generation(string dir, int index, string suffix)
            => suffix.Length is 19 && long.TryParse(suffix, NumberStyles.None, CultureInfo.InvariantCulture, out long generation) && generation > 0
                ? from number in SequenceNumber.From(index).ToOption()
                  from located in FolderPath.From(dir).ToOption()
                  where File.Exists(located[KeptSize.Print.File, s_layers].To())
                  select (number, generation, located)
                : None;

        static Seq<string> Directories(string directory, string pattern = "*")
            => Directory.Exists(directory) ? toSeq(Directory.EnumerateDirectories(directory, pattern)) : [];
    }

    private static Seq<KeptGeneration> Frames(FolderPath folder, Guid entry, int moment, Option<KeptGeneration> before = default)
        => toSeq(Rows(folder, entry, Some(moment)).Where(row => before.ForAll(kept => row.Generation < kept.Generation))
            .OrderByDescending(static row => row.Generation).Select(row => Reference(entry, row.Moment, row.Generation, row.Folder)));

    private static Option<FilePath> Located(FolderPath folder, KeptGeneration kept, KeptSize size) {
        string suffix = Suffix(kept.Generation);
        string path = Path.Join(MomentFolder(folder, kept.Entry, kept.Moment.To()), suffix);
        string legacy = Path.Join(EntryFolder(folder, kept.Entry), string.Create(CultureInfo.InvariantCulture, $"{kept.Moment.To()}.{suffix}"));
        return from held in FolderPath.From(Directory.Exists(path) ? path : legacy).ToOption()
               let print = held[KeptSize.Print.File, s_layers]
               where File.Exists(print.To()) && File.GetLastWriteTimeUtc(print.To()) == kept.Written
               let requested = held[size.File, s_layers]
               select size == KeptSize.Picture && File.Exists(requested.To()) ? requested : print;
    }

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

    internal static IO<Option<GradedFrame>> Find(RhinoDoc doc, KeptGeneration kept, KeptSize size)
        => from located in Scanned(folder => Located(folder, kept, size))
           from read in located.Traverse(path => DarkroomEffect.Definition.Run(Some(doc), EffectChain.Empty).Bind(run => GradedFrame.Read(run, path))).As()
           select read;

    public static IO<Option<GradedFrame>> Find(RhinoDoc doc, Guid entry, int moment, KeptSize size, bool previous = false)
        => At(entry, moment, previous).Bind(found => found.Traverse(kept => Find(doc, kept, size)).As().Map(static read => read.Flatten()));

    public static IO<Option<DocumentStamp>> Stamp(Guid entry, int moment, KeptSize size)
        => from kept in At(entry, moment)
           from located in kept.Traverse(frame => Metadata(frame, size)).As()
           from stamp in IO.lift(located.Flatten().Traverse(static header => header.Stamp).As())
           select stamp.Flatten();

    internal static IO<Option<KeptMetadata>> Metadata(KeptGeneration kept, KeptSize size)
        => Scanned(folder => Located(folder, kept, size)).Bind(located => located.Traverse(path =>
            IO.lift(() => s_metadata.TryGet((kept, path), out KeptMetadata? header) ? Some(header) : None)
                .Bind(held => held.Match(Some: IO.pure, None: () =>
                    (from file in ImageFile.Metadata(path.To())
                     from header in IO.lift(Decoded(file))
                     select s_metadata.GetOrAdd((kept, path), static (_, loaded) => loaded, header))))).As());

    private static Fin<KeptMetadata> Decoded(FileMetadata file)
        => from camera in Field<CameraView>(file, nameof(CameraView))
           from region in Field<Rectangle>(file, nameof(RenderSession.DataWindow))
           from guides in Field<Seq<GuideRole>>(file, nameof(GuideRole))
           select new KeptMetadata(camera, region, guides.Map(static roles => GradedFrame.CaptureChannels.Take(1)
               + roles.Map<RenderChannel>(static role => role.Channel)), Field<DocumentStamp>(file, nameof(DocumentStamp)));

    private static Fin<Option<T>> Field<T>(FileMetadata file, string key)
        => file.Fields.Find(key).Traverse(static text => new StoreCodec<T>.Json(DictionaryCodec.Info<T>())
            .Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As();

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

    public static IO<GradedFrame> Patch(Guid entry, int moment, GradedFrame prior, IRenderedFrame patch, Rectangle region, int side,
        Option<DocumentStamp> stamp = default, int feather = 32)
        => Scopes.Transfer(prior.Patched(patch, region, feather, stamp), next => Keep(entry, moment, next, side).Map(_ => next));

    public static IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> PhonePicture(RhinoDoc doc, KeptGeneration print, EffectChain stack)
        => Find(doc, print, KeptSize.Picture).Bind(found => found.Traverse(frame =>
            (from kept in use(() => frame)
             from run in DarkroomEffect.Definition.Run(Some(doc), stack)
             from pixels in kept.Proxy(1280, proxy => (run with { Depth = Some(OutputDepth.UInt8), Camera = Some(kept.Camera) }).Rendered(proxy))
             from codec in IO.lift(RasterCodec.Jpeg.Validated(82, JpegColor.Ratio420))
             from metadata in OutputTarget.Metadata(doc, Some(frame.Camera))
             from bytes in use(static () => new MemoryStream())
             from written in new ImageFile.Raster(pixels, Alpha: false, codec).Write(metadata, bytes)
             select (Filename: $"{print.Entry:N}.jpg", Picture: new ReadOnlyMemory<byte>(bytes.ToArray()))).Bracket()).As());
}
