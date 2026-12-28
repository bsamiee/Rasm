using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectFiles(FileCache<PixelFrame> Images, FileCache<ColorTransform> Luts, FileCache<PictureSequence> Clips) {
    internal static FileRules Picture { get; } = new(FileChoice.Open) { Kinds = [("Image", toSeq(ImageFile.Extensions).Strict())] };

    public Func<string, IO<string>> Resolve { get; init; } = static path => IO.pure(path);

    public static EffectFiles Create(int capacity = 16, Option<Func<string, IO<PixelFrame>>> image = default)
        => new(new FileCache<PixelFrame>(image.IfNone(static path => ImageFile.Read(path)), capacity), new FileCache<ColorTransform>(LutFormat.Read, capacity),
            new FileCache<PictureSequence>(Clip.Open, capacity));

    public IO<Unit> Check(EffectNeeds needs) => Read(needs).Map(unit);

    internal IO<(HashMap<string, PixelFrame> Images, HashMap<string, ColorTransform> Luts, HashMap<string, PictureSequence> Clips)> Read(EffectNeeds needs)
        => from paths in (needs.Images + needs.Luts + needs.Clips).Distinct().MapM(path => Resolve(path).Map(resolved => (path, resolved)))
           let resolved = toHashMap(paths)
           from images in Read(Images, needs.Images, resolved)
           from luts in Read(Luts, needs.Luts, resolved)
           from clips in Read(Clips, needs.Clips, resolved)
           select (images, luts, clips);

    private static IO<HashMap<string, T>> Read<T>(FileCache<T> cache, Seq<string> paths, HashMap<string, string> resolved) where T : notnull {
        Seq<(string Stored, string Resolved)> entries = paths.Choose(path => resolved.Find(path).Map(target => (Stored: path, Resolved: target))).Strict();
        return from files in toSeq(entries.AsEnumerable().DistinctBy(static entry => entry.Resolved, StringComparer.Ordinal))
                   .MapM(entry => (cache.Read(entry.Resolved)
                       | @catch(static error => error.IsType<Fault<ImagingReason>>(), error => IO.fail<T>(Fault.Of(ImagingReason.Unreadable, entry, inner: error))))
                       .Map(value => (Path: entry.Resolved, Value: value)))
               from retained in cache.Retain(files.Map(static file => file.Path))
               let loaded = toHashMap(files)
               select toHashMap(entries.Choose(entry => loaded.Find(entry.Resolved).Map(value => (entry.Stored, value))));
    }
}
