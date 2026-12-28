using System.Collections.Generic;
using System.ComponentModel;
using MathNet.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Traversals;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A step that can read around each pixel: a filter, a rounding to fewer levels or colors, or what is drawn over a picture")]
public readonly union PictureStep(ImageFilter, QuantizationScheme, PictureGenerator, SortOrder);

public sealed record EffectReach(
    [property: Description("Pixels read on every side of one")] int Pixels,
    [property: Description("Pixels a window starts on a multiple of")] int Grid = 1) {
    [Description("Reach of a step that reads what another one drew")]
    public static EffectReach operator +(EffectReach first, EffectReach second) => new(first.Pixels + second.Pixels, Shared(first, second));

    [Description("Reach of two steps that read one picture beside each other")]
    public static EffectReach operator |(EffectReach first, EffectReach second) => new(int.Max(first.Pixels, second.Pixels), Shared(first, second));

    [Description("Reach of a step done on a picture so many times smaller each way, whose detail is put back after")]
    public static EffectReach operator *(EffectReach reach, int times) => times is 1 ? reach : new(times * (reach.Pixels + 2), times * reach.Grid);

    internal static Option<EffectReach> Widest<T>(Seq<T> parts, Func<T, Option<EffectReach>> reach)
        => parts.Traverse(part => reach(part)).As().Map(static reaches => reaches.Fold(new EffectReach(0), static (held, part) => held | part));

    private static int Shared(EffectReach first, EffectReach second) => (int)Euclid.LeastCommonMultiple(first.Grid, second.Grid);
}

[Description("Pictures of numbers a step makes of all of a picture, so many times smaller each way, with how far they read around a pixel of it")]
internal sealed record EffectSweep(int Reduction, int Count, EffectReach Reach, Func<Picture, EffectContext, Fin<Seq<Picture>>> Made);

public sealed record EffectNeeds {
    private sealed record OptionalReader(object State, ImmutableHashSet<object> Ancestors) : IShapeReader<EffectNeeds> {
        public EffectNeeds Read<T>() where T : notnull
            => State is Option<T> held ? held.Map(value => EffectNeeds.Read(value, Ancestors)).IfNone(None) : None;
    }

    public static EffectNeeds None { get; } = new();

    public Seq<PlaneRole> Guides { get; init; }
    public Seq<PlaneRole> OptionalGuides { get; init; }
    public Seq<PlaneRole> RequestedGuides => (Guides + OptionalGuides).Distinct();
    public Seq<Guid> Lights { get; init; }
    public Seq<Guid> Owners { get; init; }
    public Seq<string> Images { get; init; }
    public Seq<string> Luts { get; init; }
    public Seq<string> Clips { get; init; }
    public bool Subject { get; init; }

    [Description("Whether it follows regions found in the picture")]
    public bool Regions { get; init; }
    public bool Time { get; init; }

    [Description("Whether it reads frames of the shot other than the one drawn, or what those before it have left")]
    public bool Shot { get; init; }

    internal static EffectNeeds FromSettings(object state) => Read(state, ImmutableHashSet.Create<object>(ReferenceEqualityComparer.Instance));

    private static EffectNeeds Read(object state, ImmutableHashSet<object> ancestors)
        => state switch {
            Coverage coverage => coverage.Needs,
            CoverageLayer layer => layer.Source.Needs,
            CoverageSource source => source.Needs,
            Scatter scatter => scatter.Needs,
            Clip clip => new EffectNeeds { Clips = [clip.Source] } + clip.Clock.Needs,
            _ when ancestors.Contains(state) => None,
            _ => Read(StateShape.Of(state.GetType()), state, ancestors.Add(state)),
        };

    private static EffectNeeds Read(StateShape shape, object state, ImmutableHashSet<object> ancestors)
        => shape switch {
            StateShape.Record => shape.Stored.Choose(member => member.Held(state)).Fold(None, (needs, value) => needs + Read(value, ancestors)),
            StateShape.Sequence when state is System.Collections.IEnumerable items =>
                items.OfType<object>().Aggregate(None, (needs, value) => needs + Read(value, ancestors)),
            StateShape.Maybe { Inner: var inner } => inner.Read(new OptionalReader(state, ancestors)),
            StateShape.Mapping map => map.ToEntries(state).Match(
                Succ: entries => entries.Fold(None, (needs, row) => needs + Read(row.Key, ancestors)
                    + Optional(row.Value).Map(value => Read(value, ancestors)).IfNone(None)),
                Fail: static _ => None),
            StateShape.Cases cases => cases.Unmarshal(state).Filter(row => !ReferenceEquals(row.Payload, state))
                .Map(row => Read(row.Payload, ancestors)).IfNone(None),
            StateShape.Value or StateShape.Choice or StateShape.Sequence => None,
        };

    public static EffectNeeds operator +(EffectNeeds left, EffectNeeds right)
        => ReferenceEquals(left, None) ? right
            : ReferenceEquals(right, None) ? left
            : new() {
                Guides = (left.Guides + right.Guides).Distinct(),
                OptionalGuides = (left.OptionalGuides + right.OptionalGuides).Distinct(),
                Lights = (left.Lights + right.Lights).Distinct(),
                Owners = (left.Owners + right.Owners).Distinct(),
                Images = (left.Images + right.Images).Distinct(),
                Luts = (left.Luts + right.Luts).Distinct(),
                Clips = (left.Clips + right.Clips).Distinct(),
                Subject = left.Subject || right.Subject,
                Regions = left.Regions || right.Regions,
                Time = left.Time || right.Time,
                Shot = left.Shot || right.Shot,
            };
}

public sealed record EffectFiles(FileCache<PixelFrame> Images, FileCache<ColorTransform> Luts, FileCache<PictureSequence> Clips) {
    internal static FileRules Picture { get; } = new(FileChoice.Open) { Kinds = [("Image", toSeq(PictureFile.Extensions).Strict())] };

    public Func<string, IO<string>> Resolve { get; init; } = static path => IO.pure(path);

    public static EffectFiles Create(int capacity = 16, Option<Func<string, IO<PixelFrame>>> image = default)
        => new(new FileCache<PixelFrame>(image.IfNone(static path => PictureFile.Read(path)), capacity), new FileCache<ColorTransform>(LutFormat.Read, capacity),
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
