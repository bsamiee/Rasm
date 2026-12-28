using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using TinyEXR;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum TargetKind { Written, Drawn }

internal closed record Work {
    internal TargetKind Target => this is FusedChain or Layers ? TargetKind.Drawn : TargetKind.Written;

    public sealed record Supplied(Option<PlaneRole> Role = default) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record FusedChain(Picture Source, Seq<KernelRecord> Steps) : Work;
    public sealed record Layers(Picture Backdrop, Seq<(KernelRecord Blend, Picture Layer)> Drawn) : Work;
    public sealed record Kernel(KernelRecord Record, Seq<KernelSource> Reads, Option<PixelExtent> Extent = default) : Work;
    public sealed record Run(KernelRun Stated, KernelRecord Record) : Work;
    public sealed record Output(UInt128 Run, int Index, bool Textured) : Work;

    public sealed record Render(
        Func<PictureDigest, Fin<(XxHash128 Digest, Seq<UInt128> Edges)>> Digest,
        Func<CommandScope, Node, IO<MPSImage>> Encode,
        bool Stable = true, bool CacheOutput = true, bool Retain = false) : Work;

    internal static Work Draw<T>(
        T state, TensorImage output, Func<CommandScope, T, MPSImage, IO<Unit>> encode)
        => new Render(hash => hash.Appended((new XxHash128(), []), (state, output)),
            (scope, node) => scope.Produced(node, output, destination => encode(scope, state, destination)));

    internal static Work Transform<T>(
        Picture input, T state, Func<CommandScope, T, MPSImage, MPSImage, IO<Unit>> encode,
        Func<T, PixelExtent, Fin<PixelExtent>>? size = null, bool stable = true, bool cacheOutput = true, bool retain = false)
        => new Render(hash => hash.Appended((new XxHash128(), []), (input, state)),
            (scope, node) => scope.Transform(node, input, extent => size is null ? extent : size(state, extent),
                (source, destination) => encode(scope, state, source, destination)),
            stable, cacheOutput, retain);
}

internal sealed record Node(
    UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key,
    Seq<TextureKey> Ancestors = default, HashMap<UInt128, UInt128> Stamps = default) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);
}

internal readonly union GraphItem(KernelResource, KernelRun) {
    internal object Identity => this switch { KernelResource resource => resource, KernelRun run => run };
}

internal sealed class PictureGraph {
    private readonly Func<ImageSource, Fin<UInt128>> _content;
    private readonly Func<PixelKernel, Fin<bool>> _stitched;
    private readonly GpuSupport _support;
    private readonly Option<FramePixels> _supplied;
    private LanguageExt.HashSet<UInt128> _outputs;

    private readonly Dictionary<object, UInt128> _digests = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];
    private ImmutableHashSet<UInt128> _retained = [];
    private Seq<(ImageSource Source, UInt128 Digest)> _sources;

    private PictureGraph(Func<ImageSource, Fin<UInt128>> content, Func<PixelKernel, Fin<bool>> stitched, GpuSupport support, Option<FramePixels> supplied)
        => (_content, _stitched, _support, _supplied) = (content, stitched, support, supplied);

    // --- [DIGESTS]

    internal static Fin<PictureGraph> Lowered(
        GraphItem root, Seq<Picture.Measured> readings, Func<ImageSource, Fin<UInt128>> content, Func<PixelKernel, Fin<bool>> stitched, GpuSupport support,
        Option<FramePixels> supplied = default) {
        PictureGraph graph = new(content, stitched, support, supplied);
        return root.Cons(readings.Map(static reading => new GraphItem(reading))).Traverse(graph.Digest).As().Map(outputs => {
            graph._outputs = toHashSet(outputs);
            return graph;
        });
    }

    [Description("Whether every file and held texture still has the content this graph was lowered from")]
    internal bool Current(Func<ImageSource, Fin<UInt128>> content) => _sources.ForAll(read => content(read.Source).Exists(digest => digest == read.Digest));

    private Fin<UInt128> Content(ImageSource source)
        => _content(source).Map(digest => {
            _sources = _sources.Add((source, digest));
            return digest;
        });

    private UInt128 Retain(UInt128 digest) {
        _retained = _retained.Add(digest);
        return digest;
    }

    internal Fin<UInt128> Digest(GraphItem root) {
        return _digests.TryGetValue(root.Identity, out UInt128 known)
            ? known
            : Monad.recur<Fin, Walk, UInt128>(
                new([(root, false)], ImmutableHashSet.Create<object>(ReferenceEqualityComparer.Instance)), Advance).As();

        Fin<Next<Walk, UInt128>> Advance(Walk walk)
            => walk.Stack switch {
                [] => Next.Done<Walk, UInt128>(_digests[root.Identity]),
                [(var item, var expanded), ..] when _digests.ContainsKey(item.Identity) || (!expanded && walk.Seen.Contains(item.Identity))
                    => Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail }),
                [(var item, true), ..] => Lowering(item).Map(digest => {
                    _digests[item.Identity] = digest;
                    return Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail });
                }),
                [(var item, false), ..] => (item is Picture pass ? _support.Accepts(pass) : unit).Map(_ => Next.Loop<Walk, UInt128>(walk with {
                    Stack = Inputs(item).Map(static input => (Item: input, Expanded: false)) + (Item: item, Expanded: true).Cons(walk.Stack.Tail),
                    Seen = walk.Seen.Add(item.Identity),
                })),
            };
    }

    private sealed record Walk(Seq<(GraphItem Item, bool Expanded)> Stack, ImmutableHashSet<object> Seen);

    private static Seq<GraphItem> Inputs(GraphItem item)
        => item switch {
            KernelRun run => (run.Kernel.Reads + run.Kernel.Reads.Bind(static read => Rowed(read)) + Handled(run.Kernel.Record) + run.Outputs.Bind(static output => output switch {
                KernelOutput.Updated updated => Seq(updated.Prior),
                KernelOutput.Picture picture => picture.Like.Map(static like => (KernelResource)like).ToSeq(),
                KernelOutput.Volume or KernelOutput.Rows => [],
            })).Filter(static read => read is Picture or KernelRows.Written or KernelVolume.Written).Map(static read => new GraphItem(read)),
            Picture.Kernel kernel => [kernel.Run],
            KernelRows.Written rows => [rows.Run],
            KernelVolume.Written volume => [volume.Run],
            Picture pass => Optical(pass).Match(Some: static convolved => Seq<KernelResource>(convolved.Input), None: () => PictureDigest.Inputs(pass)).Map(static read => new GraphItem(read)),
            KernelResource => [],
        };

    private static Seq<KernelResource> Handled(BoundRecord<KernelResource> record) => record.Handles.Map(static handle => handle.Source);

    private static Seq<KernelResource> Rowed(KernelResource read) => read is KernelRows.Stated rows ? Handled(rows.Record) : [];

    private Fin<UInt128> Lower(GraphItem item, Work work)
        => HashWork(item, work).Map(hashed => {
            UInt128 key = hashed.Digest.GetCurrentHashAsUInt128();
            Seq<UInt128> inputs = hashed.Edges.Distinct().Strict();
            Option<Seq<UInt128>> bound = work switch {
                Work.Supplied => Some(Seq(key)),
                Work.Render { Stable: false } or Work.Data { Source: ImageSource.Held { Resource.Version.IsNone: true } } => None,
                Work.Run { Stated: var run } when Held(run).Exists(static held => held.Version.IsNone) || run.Outputs.Exists(static output => output is KernelOutput.Updated { Prior: var prior } && Held(prior).IsSome) => None,
                Work.Data or Work.Cached or Work.FusedChain or Work.Layers or Work.Kernel or Work.Run or Work.Output or Work.Render =>
                    inputs.Traverse(input => _lowered[input].Bound).As().Map(static dependencies => dependencies.Flatten().Distinct().Strict()),
            };
            _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, bound, Key: None));
            return work is Work.Render { Retain: true } ? Retain(key) : key;
        });

    private static Seq<IGpuResource> Held(KernelRun run)
        => (run.Kernel.Reads + run.Kernel.Reads.Bind(static read => Rowed(read)) + Handled(run.Kernel.Record)).Choose(static read => Held(read));

    private static Option<IGpuResource> Held(KernelResource read)
        => read switch {
            KernelRows.Held rows => Some(rows.Resource),
            KernelVolume.Held volume => Some(volume.Resource),
            Picture.Image { Source: ImageSource.Held image } => Some(image.Resource),
            _ => None,
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashWork(GraphItem self, Work work)
        => work switch {
            Work.FusedChain chain => Digest(chain.Source).Bind(source =>
                chain.Steps.FoldM((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count), Edges: Seq(source)), HashRecord).As()),
            Work.Layers layers => Digest(layers.Backdrop).Bind(backdrop =>
                layers.Drawn.FoldM((Digest: new XxHash128().Integer(3).Integer(backdrop).Integer(layers.Drawn.Count), Edges: Seq(backdrop)),
                    (held, drawn) => HashRecord(held, drawn.Blend).Bind(written => HashRead(written, drawn.Layer))).As()),
            Work.Kernel kernel => HashRecord((new XxHash128().Integer(2).Integer(kernel.Reads.Count).Optional(kernel.Extent, static (written, extent) => written.ExtentValue(extent)), []), kernel.Record)
                .Bind(record => kernel.Reads.FoldM(record, HashSource).As()),
            Work.Run run => HashRecord((new XxHash128().Integer(4).Integer(run.Stated.Kernel.Reads.Count).Integer(run.Stated.Outputs.Count), []), run.Record)
                .Bind(record => run.Stated.Kernel.Reads.FoldM(record, HashRead).As())
                .Bind(read => run.Stated.Outputs.FoldM(read, HashOutput).As()),
            Work.Output output => (new XxHash128().Integer(5).Integer(output.Run).Integer(output.Index), Seq(output.Run)),
            Work.Render render => render.Digest(new PictureDigest(self.Identity, HashRead, Content)),
            Work.Supplied or Work.Data or Work.Cached => new PictureDigest(self.Identity, HashRead, Content).Appended((new XxHash128(), []), work),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashRecord((XxHash128 Digest, Seq<UInt128> Edges) held, KernelRecord record)
        => record.Stated(record.Buffers).FoldM(
            (held.Digest.Integer(PictureDigest.s_library(record.Library)).Text(record.Function).Integer(record.GroupBytes)
                .Sequence(record.Constants, static (written, constant) => written.Integer(constant.Index).Integer(constant.Value))
                .Optional(record.Grid, static (written, grid) => written.Integer(grid.Width).Integer(grid.Height).Integer(grid.Depth).Flag(grid.Grouped).Flag(grid.Tiled)), held.Edges),
            (written, buffer) => buffer switch {
                BoundRecord<KernelSource> rows => rows.Handles.FoldM((written.Digest.Bytes(rows.Bytes.Span).Integer(rows.Handles.Count), written.Edges),
                    (read, handle) => HashSource((read.Digest.Integer(handle.Offset), read.Edges), handle.Source)).As(),
                BufferRange => Fault.Of(ImagingReason.Unsupported, (record.Name, nameof(BufferRange))),
            }).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashSource((XxHash128 Digest, Seq<UInt128> Edges) held, KernelSource source)
        => source switch {
            Picture pass => HashRead(held, pass),
            KernelVolume volume => HashRead(held, volume),
            PixelTable table => HashRead(held, table),
            Fin<PixelTable> table => table.Bind(value => HashRead(held, value)),
            Lut3D lattice => (held.Digest.Integer(2).Integer(TextureCache.Digest(lattice)), held.Edges),
            Lut1D curve => (held.Digest.Integer(3).Integer(TextureCache.Digest(curve)), held.Edges),
            MPSImage => Fault.Of(ImagingReason.Unsupported, nameof(MPSImage)),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashRead((XxHash128 Digest, Seq<UInt128> Edges) held, KernelResource read)
        => read switch {
            Picture or KernelRows.Written or KernelVolume.Written => Digest(read).Map(edge => (held.Digest.Integer(0).Integer(edge), held.Edges.Add(edge))),
            PixelTable table => (held.Digest.Integer(1).Integer(TextureCache.Digest(table)), held.Edges),
            KernelRows.Stated rows => rows.Record.Handles.FoldM((held.Digest.Integer(4).Integer(rows.Stride).Bytes(rows.Record.Bytes.Span), held.Edges),
                (written, handle) => HashRead((written.Digest.Integer(handle.Offset), written.Edges), handle.Source)).As(),
            KernelRows.Held rows => (held.Digest.Integer(5).Integer(rows.Resource.Identity).Integer(rows.Offset).Integer(rows.Count).Integer(rows.Stride), held.Edges),
            KernelVolume.Held volume => (held.Digest.Integer(6).Integer(volume.Resource.Identity), held.Edges),
            _ => (held.Digest.Integer(7), held.Edges),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashOutput((XxHash128 Digest, Seq<UInt128> Edges) held, KernelOutput output)
        => output switch {
            KernelOutput.Picture picture => picture.Like.Fold(
                Fin.Succ((Digest: held.Digest.Integer(0).Integer(picture.Channels).Optional(picture.Extent, static (written, extent) => written.ExtentValue(extent)), held.Edges)),
                (written, like) => written.Bind(read => HashRead(read, like))),
            KernelOutput.Volume volume => (held.Digest.Integer(1).ExtentValue(volume.Extent).Integer(volume.Depth).Integer(volume.Channels), held.Edges),
            KernelOutput.Rows rows => (held.Digest.Integer(2).Integer(rows.Count).Integer(rows.Stride), held.Edges),
            KernelOutput.Updated updated => HashRead((held.Digest.Integer(3), held.Edges), updated.Prior),
        };

    internal Option<GraphItem> Item(UInt128 digest) => toSeq(_digests).Find(entry => entry.Value == digest).Bind(static entry => Optional(entry.Key as GraphItem));

    // --- [CONTENT]

    internal Seq<(Node Node, bool Required)> Identified() {
        LanguageExt.HashSet<UInt128> required = toHashSet(_retained.SelectMany(digest => _lowered[digest].Bound.ToSeq().Flatten()));
        return toSeq(_lowered.Values).Filter(static node => node.Work is Work.Supplied).Map(node => (node, required.Contains(node.Digest))).Strict();
    }

    private static Option<TextureKey> Key(Node node, Option<Seq<(UInt128 Digest, UInt128 Value)>> stamps)
        => node.Work switch {
            Work.Supplied or Work.Render { CacheOutput: false } or Work.Data { Source: ImageSource.Held } or Work.Run { Stated.Outputs: not [KernelOutput.Picture] }
                or Work.Output { Textured: false } => None,
            Work.Data { Source: ImageSource.File file } => Some(new TextureKey(typeof(ImageSource.File), TextureCache.PathDigest(file), Content: node.Digest)),
            _ => stamps.Map(held => TextureKey.Pass(node.Digest) with {
                Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, stamp) => digest.Integer(stamp.Value)).GetCurrentHashAsUInt128(),
            }),
        };

    private Option<Seq<(UInt128 Digest, UInt128 Value)>> Stamps(Node node, HashMap<UInt128, UInt128> contents)
        => node.Bound.Filter(bound => bound.IsEmpty || _retained.Contains(node.Digest))
            .Bind(bound => bound.Traverse(digest => contents.Find(digest).Map(value => (digest, value))).As());

    // --- [SCHEDULE]

    internal Seq<Node> Compiled(HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached) {
        Seq<Node> lowered = toSeq(_lowered.Values);
        HashMap<UInt128, Node> lineage = lowered.Fold(HashMap<UInt128, Node>(), (held, node) => {
            Option<Seq<(UInt128 Digest, UInt128 Value)>> stamps = Stamps(node, contents);
            return held.Add(node.Digest, node with {
                Key = Key(node, stamps),
                Ancestors = node.Inputs.Bind(input => held[input].Key.ToSeq() + held[input].Ancestors).Distinct().Strict(),
                Stamps = stamps.Map(static values => toHashMap(values)).IfNone(HashMap<UInt128, UInt128>()),
            });
        });
        HashMap<UInt128, LanguageExt.HashSet<UInt128>> outputs = toHashMap(toSeq(_outputs).Map(static top => (top, HashSet<UInt128>())));
        HashMap<UInt128, Node> kept = lowered.FoldBack((Readers: outputs, Kept: HashMap<UInt128, Node>()), (held, node) =>
            (from readers in held.Readers.Find(node.Digest)
             let read = lineage[node.Digest] with { Readers = readers.Count }
             let placed = (read.Key.Bind(cached).Map(texture => read with { Work = new Work.Cached(texture), Inputs = [] }) || Fuse(read, readers, held.Kept)).IfNone(read)
             select (
                 placed.Inputs.Filter(input => !_outputs.Contains(input)).Fold(held.Readers, (reading, input) =>
                     reading.AddOrUpdate(input, found => found.TryAdd(placed.Digest), HashSet(placed.Digest))),
                 held.Kept.AddOrUpdate(placed.Digest, placed))).IfNone(held)).Kept;
        return lowered.Choose(node => kept.Find(node.Digest)).Strict();
    }

    private Option<Node> Fuse(Node inner, LanguageExt.HashSet<UInt128> readers, HashMap<UInt128, Node> kept) {
        return _retained.Contains(inner.Digest) || readers.Count is not 1 ? None
            : from outer in kept.Find(readers.First()).Filter(outer => outer.Constant == inner.Constant)
              from work in Merged(outer.Work)
              select outer with {
                  Work = work,
                  Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct(),
              };

        Option<Work> Merged(Work outer)
            => (inner.Work, outer) switch {
                (Work.FusedChain before, Work.FusedChain after) when before.Steps.Count + after.Steps.Count <= (int)Color_program_limit.steps && Reads(after.Source) && !after.Steps.Exists(Binds) && Told(before.Steps, after.Steps)
                    => new Work.FusedChain(before.Source, Joined(before.Steps, after.Steps)),
                (Work.Layers below, Work.Layers above) when below.Drawn.Count + above.Drawn.Count <= (int)Layer_limit.layers && Reads(above.Backdrop) && !above.Drawn.Exists(drawn => Reads(drawn.Layer) || Binds(drawn.Blend))
                    => new Work.Layers(below.Backdrop, below.Drawn + above.Drawn),
                _ => None,
            };

        bool Binds(KernelRecord step) => step.Record.Handles.Exists(handle => handle.Source is Picture pass && Reads(pass));

        static bool Told(Seq<KernelRecord> before, Seq<KernelRecord> after)
            => !before.Exists(step => after.Exists(next => next.Library != step.Library && string.Equals(next.Function, step.Function, StringComparison.Ordinal)));

        bool Reads(Picture pass) => _digests.TryGetValue(pass, out UInt128 digest) && digest == inner.Digest;
    }

    private static Seq<KernelRecord> Joined(Seq<KernelRecord> inner, Seq<KernelRecord> outer)
        => inner.Last == PixelKernels.Premultiply && outer.Head == PixelKernels.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelRecord> Straight(Picture input, Seq<KernelRecord> steps)
        => !steps.IsEmpty && input.Content.Code() is metal_pixel_alpha.premultiplied
            ? PixelKernels.Unpremultiply.Cons(steps).Add(PixelKernels.Premultiply)
            : steps;

    private static Seq<KernelRecord> ColorSteps(ColorTransform transform, Picture input) => Straight(input, ColorKernels.Encode(transform, input));

    private static Work.Kernel Jpeg(QuantizationScheme.Jpeg jpeg, Picture input)
        => KernelRecord.Dispatch(KernelRecord.Of(new Jpeg_parameters {
            quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Map(
                luminance: Jpeg_color_code.luminance, ratio444: Jpeg_color_code.ratio444, ratio422: Jpeg_color_code.ratio422, ratio420: Jpeg_color_code.ratio420,
                ratio411: Jpeg_color_code.ratio411, ratio410: Jpeg_color_code.ratio410, rgb: Jpeg_color_code.rgb, cmyk: Jpeg_color_code.cmyk, ycck: Jpeg_color_code.ycck),
        }).Called(ShaderFunction.ImagingJpeg), input);

    private static Picture.Point Compressed(Picture input, QuantizationScheme.Jpeg jpeg) {
        QuantizationScheme.Jpeg generation = jpeg with { Generations = 1, Coded = None, Encoding = new Transfer.Linear() };
        static Picture Resized(Picture pass, PixelExtent extent) => new Picture.Filtered(pass, new ImageFilter.Scale(extent, Sampling.Linear));
        Picture signal = new Picture.Point(input, jpeg.Encoding.Encode);
        Picture coded = Range(0, int.Min(jpeg.Generations, (int)Jpeg_limit.generations))
            .Fold(jpeg.Coded.Map(extent => Resized(signal, extent)).IfNone(signal), (pass, _) => new Picture.Quantized(pass, generation));
        Picture shown = jpeg.Coded.Bind(_ => jpeg.Shown).Map(extent => input.Recolored(Resized(coded, extent))).IfNone(coded);
        return new Picture.Point(shown, jpeg.Encoding.Decode);
    }

    private Fin<UInt128> Lowering(GraphItem item)
        => item switch {
            KernelRun run => Ran(run),
            Picture.Kernel { Run: { Outputs: [KernelOutput.Picture] } run, Output: 0 } => Digest(run),
            Picture.Kernel kernel => Taken(kernel, kernel.Run, kernel.Output, static output => output is KernelOutput.Picture or KernelOutput.Updated { Prior: Picture }),
            KernelVolume.Written volume => Taken(volume, volume.Run, volume.Output, static output => output is KernelOutput.Volume or KernelOutput.Updated { Prior: KernelVolume }),
            KernelRows.Written rows => Taken(rows, rows.Run, rows.Output, static output => output is KernelOutput.Rows or KernelOutput.Updated { Prior: KernelRows }, textured: false),
            Picture pass => Lowering(pass),
            KernelResource read => Fault.Of(ImagingReason.Unsupported, read.GetType()),
        };

    private Fin<UInt128> Taken(GraphItem item, KernelRun run, int output, Func<KernelOutput, bool> sort, bool textured = true)
        => from stated in run.Outputs.At(output).Filter(sort).ToFin(Fault.Of(ImagingReason.Unsupported, (run.Kernel.Entry, Output: output)))
           from made in Digest(run)
           from digest in Lower(item, new Work.Output(made, output, textured))
           select digest;

    private Fin<UInt128> Ran(KernelRun run)
        => from record in KernelRecord.Of(run.Kernel).Map(record => record with { Grid = run.Grid, GroupBytes = run.GroupBytes })
           from step in run is {
               Outputs: [KernelOutput.Picture { Extent.IsNone: true, Channels: 4 }], Grid.IsNone: true, GroupBytes: 0, Kernel: { Reads: [Picture input], Constants.IsEmpty: true },
           } ? _stitched(run.Kernel).Map(joins => joins ? Some(input) : None) : Option<Picture>.None
           from digest in Lower(run, step.Match<Work>(Some: read => new Work.FusedChain(read, [record]), None: () => new Work.Run(run, record)))
           select digest;

    private Fin<UInt128> Lowering(Picture pass)
        => pass switch {
            Picture.Retained retained => Digest(retained.Input).Map(Retain),
            Picture.Frame frame => Lower(frame, _supplied.Bind(static held => held.Frame).Map<Work>(static pixels =>
                new Work.Data(new ImageSource.Frame(pixels))).IfNone(static () => new Work.Supplied())),
            Picture.Guide guide => Lower(
                guide, _supplied.Bind(held => held.Guides.Find(guide.Role)).Map<Work>(static pixels => new Work.Data(new ImageSource.Frame(pixels))).IfNone(() =>
                    new Work.Supplied(Some(guide.Role)))),
            Picture.Image image => Lower(image, new Work.Data(image.Source)),
            Picture.Point { Transform: ColorTransform.Sequence sequence } point when !sequence.Statistics.IsEmpty || ColorSteps(sequence, point.Input).Count > (int)Color_program_limit.steps
                => Digest(sequence.Steps.Fold(point.Input, static (pass, step) => new Picture.Point(pass, step))),
            Picture.Point point => ColorSteps(point.Transform, point.Input) switch {
                [] => Digest(point.Input),
                var steps => Lower(point, new Work.FusedChain(point.Input, steps)),
            },
            Picture.Positional positional => positional.Operation switch {
                PositionalOperation.Unpremultiply when positional.Input is Picture.Positional { Operation: PositionalOperation.Premultiply } paired => Digest(paired.Input),
                PositionalOperation.EdgeSource { Channel: var channel } when channel == EdgeChannel.Color => Digest(positional.Input),
                Screening screening => PixelKernels.Positional(screening, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, Straight(positional.Input, [step])))),
                var operation => PixelKernels.Positional(operation, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, [step]))),
            },
            Picture.Filtered filtered => Lower(filtered, Filtering.Plan(filtered)),
            Picture.Warped warped => WarpMaps.Groups(warped.Samples) switch {
                [] or [_] => WarpMaps.Encode(warped).Bind(dispatch => Lower(warped, new Work.Kernel(dispatch, [warped.Input, .. warped.Before.ToSeq()]))),
                var groups => Digest(groups.Fold(warped.Before, (before, samples) =>
                    Some<Picture>(new Picture.Warped(warped.Input, samples) { Share = warped.Share, Weight = warped.Weight, Before = before })).IfNone(warped)),
            },
            Picture.Placed placed => WarpMaps.Encode(placed).Bind(dispatch => Lower(placed, new Work.Kernel(dispatch, [placed.Input]))),
            Picture.Generated { Field: ProceduralField.DensityLayer layer } generated when layer.Source.Basis is not NoiseBasis.White =>
                Sampled(generated, frame => layer with { Frame = frame * layer.Frame }, layer.Source.Basis is NoiseBasis.Voronoi ? 2 : 1,
                    double.Min(double.Abs(layer.Source.ScaleX), double.Abs(layer.Source.ScaleY))),
            Picture.Generated { Field: ProceduralField.Bolt bolt } generated => Sampled(generated, frame => bolt with { Frame = frame * bolt.Frame }),
            Picture.Generated { Field: ProceduralField.Surface { Glass: GlassSurface.Raindrops } drops } generated => Sampled(generated, _ => drops, 3),
            Picture.Generated { Field: ProceduralField.Particles motes } generated =>
                Sampled(generated, _ => motes, motes.Shutter > 0d ? 3 : 2),
            Picture.Generated generated => ProceduralKernels.Generated(generated).Bind(work => Lower(generated, work)),
            Picture.Convolved convolved => Optical(convolved).Match(
                Some: optical => Scattered(optical).Bind(work => Lower(convolved, work)),
                None: () => Lower(convolved, Work.Transform(convolved.Input, convolved, static (scope, pass, source, destination) =>
                    scope.Image(pass.Spread).Bind(spread => Fourier.Convolved(scope, source, spread, pass, destination))))),
            Picture.Composited composited => Fault.Unless(composited.Masks.Count <= (int)Selection_limit.terms
                    && composited.Space is { White: > 0f and < float.PositiveInfinity } and (BlendingSpace.Display or BlendingSpace.Signal
                        or BlendingSpace.SceneLinear { Grey: > 0f and < float.PositiveInfinity } or BlendingSpace.Logarithmic { Grey: > 0f and < float.PositiveInfinity, Latitude: > 1f }),
                ImagingReason.Range, (composited.Masks.Count, composited.Space))
                .Bind(_ => Lower(composited, new Work.Layers(composited.Backdrop, [(PixelKernels.Composited(composited), composited.Layer)]))),
            Picture.Measured measured => Lower(measured, Statistics.Plan(measured)),
            Picture.Quantized owner => owner.Scheme switch {
                QuantizationScheme.Uniform uniform => Lower(owner, Uniform(owner.Input, uniform)),
                Posterized posterized => Lower(owner, new Work.FusedChain(owner.Input, Straight(owner.Input, [QuantizationKernels.Posterized(posterized)]))),
                Palettized palette => Lower(owner, Work.Transform(owner.Input, (Palette: palette, Dither: QuantizationKernels.Palette(palette)),
                    static (scope, state, source, destination) => CoreImageRendering.Palettized(scope, state.Palette, state.Dither, source, destination))),
                QuantizationScheme.Jpeg { Generations: <= 0, Coded.IsNone: true } => Digest(owner.Input),
                QuantizationScheme.Jpeg { Generations: 1, Coded.IsNone: true, Encoding: Transfer.Linear } jpeg => Lower(owner, Jpeg(jpeg, owner.Input)),
                QuantizationScheme.Jpeg jpeg => Digest(Compressed(owner.Input, jpeg)),
            },
            Picture.Sorted sorted => Lower(sorted, Work.Transform(sorted.Input, sorted.Order, Sorting.Sorted)),
            Picture.Denoised denoised => Lower(denoised, Work.Transform(denoised.Input, denoised, DenoisedPicture.Encode,
                retain: denoised.Filter is DenoiseFilter<Picture>.Beauty or DenoiseFilter<Picture>.Lightmap)),
            Picture.Reconstructed view => Lower(view, Work.Transform(view.Input, view, ReconstructedPicture.Encode, static (pass, _) => pass.Extent, stable: false)),
            Picture.Kernel kernel => Fault.Of(ImagingReason.Unsupported, kernel.Run.Kernel.Entry),
        };

    private static Work Uniform(Picture input, QuantizationScheme.Uniform uniform) {
        KernelRecord dispatch = QuantizationKernels.Uniform(uniform);
        return dispatch.GroupBytes > 0 ? new Work.Kernel(dispatch, [input]) : new Work.FusedChain(input, Straight(input, [dispatch]));
    }

    private Fin<UInt128> Sampled(Picture.Generated pass, Func<Matrix3x2, ProceduralField> field, int spacing = 1, double period = 1d) {
        PixelExtent extent = pass.Extent;
        int rate = extent.ShortSide / PixelExtent.Reference.ShortSide;
        int step = int.Min(rate * spacing, int.CreateSaturating(period * extent.ShortSide / 16d));
        return rate < 2 || step < 2
            ? ProceduralKernels.Generated(pass).Bind(work => Lower(pass, work))
            : PixelExtent.Validated(extent.Width / step, extent.Height / step).Bind(size => {
                Vector2 scale = extent.Point(Vector2.One) / size.Point(Vector2.One);
                return Digest(KernelRecord.Kernel(ShaderFunction.CubicUpsample).Drawn(extent, new Picture.Generated(size, field(Matrix3x2.CreateScale(scale)))));
            });
    }

    private static Option<(Picture Input, PixelExtent Frame, PointSpread Function, WrapMode Border)> Optical(Picture pass)
        => pass is Picture.Convolved {
            Spread: Picture.Generated { Extent: var extent, Field: ProceduralField.Spread { Function: PointSpread.Veiling or PointSpread.Diffraction } field },
        } convolved && extent.ShortSide >= PixelExtent.Reference.ShortSide
            ? Some((convolved.Input, extent, field.Function, convolved.Border))
            : None;

    private static Fin<Work> Scattered((Picture Input, PixelExtent Frame, PointSpread Function, WrapMode Border) optical) {
        int width = optical.Frame.Width / 2 + 1;
        int height = optical.Frame.Height / 2 + 1;
        int step = int.Max(2, int.Min(width, height) / (PixelExtent.Reference.ShortSide / (optical.Function is PointSpread.Diffraction ? 6 : 3)));
        int columns = width / step;
        int rows = height / step;
        int support = optical.Function is PointSpread.Diffraction ? int.Max(1, int.Min(columns, rows) / 4) : int.Max(columns, rows);
        Fin<PointSpread> scaled = optical.Function switch {
            PointSpread.Diffraction diffraction => diffraction with { Airy = diffraction.Airy * rows / height },
            PointSpread.Veiling veiling => veiling with { DegreesPerPixel = veiling.DegreesPerPixel * width / columns },
            PointSpread.Bokeh bokeh => Fault.Of(ImagingReason.Unsupported, bokeh),
        };
        return from size in PixelExtent.Validated(columns, rows)
               from kernel in PixelExtent.Validated(2 * int.Min(columns, support) - 1, 2 * int.Min(rows, support) - 1)
               from spread in scaled
               select Work.Transform(optical.Input, (Spread: new Picture.Generated(kernel, new ProceduralField.Spread(spread)), Size: size, optical.Border), Fourier.Optical);
    }
}
