using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO.Hashing;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union RunOutput(TextureLease, IMTLTexture, BufferRange);

internal readonly union Made(MPSImage, IMTLTexture, BufferRange, Seq<RunOutput>);

internal sealed class CommandScope {
    private readonly Option<FrameOrder> _order;
    private readonly Option<FrameTextures> _frame;
    private readonly PictureGraph _graph;
    private readonly string _operation;
    private readonly int _stages;
    private readonly Option<IProgress<double>> _progress;
    private Activity? _span;
    private IMTLSharedEvent? _signal;
    private TemporalFrame? _temporal;
    private int _abandoned;
    private readonly Dictionary<UInt128, Made> _made = [];
    private readonly Dictionary<NativeHandle, ulong> _versions = [];
    private HashMap<UInt128, int> _readers;
    private Seq<(MPSTemporaryImage Image, nuint Count)> _pinned;
    private Option<(UInt128 Digest, IMTLTexture Target)> _published;
    private Option<(UInt128 Digest, MPSImage Image)> _given;
    private Option<IO<Unit>> _publishing;
    private List<MPSImage> _images = [];

    internal MetalRenderer Renderer { get; }

    internal CommandStream Stream { get; }

    [Description("Stream that rests before the picture this scope makes, with the digest of that picture")]
    internal Option<(UInt128 Digest, GraphicsStream Stream)> Coding { get; init; }

    internal CommandScope(
        MetalRenderer renderer, CommandStream buffer, Option<FrameOrder> order, PictureGraph graph, string operation, int stages, Activity? span, Option<IProgress<double>> progress) {
        Renderer = renderer;
        Stream = buffer;
        _order = order;
        _frame = order.Bind(static held => held.Textures);
        _graph = graph;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span;
        _signal = progress.IsSome ? renderer.Device.CreateSharedEvent() : null;
    }

    // --- [IMAGES]

    internal IO<MPSImage> Image(Picture pass)
        => IO.lift(() => Found(pass)).Bind(found => found.Made switch {
            MPSImage image => IO.pure(image),
            IMTLTexture texture => Wrap(texture).Map(image => {
                _made[found.Digest] = new Made(image);
                return image;
            }),
            BufferRange or Seq<RunOutput> => IO.fail<MPSImage>(Fault.Of(ImagingReason.Unsupported, pass.GetType())),
        });

    [Description("Texture behind a picture or a volume in the format it has, for reads that take no image")]
    internal IO<IMTLTexture> Texture(KernelResource read) => read is KernelVolume volume ? Volume(volume) : IO.lift(() => Stands(read));

    [Description("The same at once, for an operation that is stated by the size or format of what it reads")]
    internal Fin<IMTLTexture> Stands(KernelResource read)
        => read switch {
            Picture.Image { Source: PixelSource.Held held } => held.Resource.Texture(Stream.Resources),
            Picture.Image { Source: PixelSource.Frame table } when _graph.Digest(read).IsFail => Table(table.Data),
            _ => Found(read).Bind(found => found.Made switch {
                MPSImage image => Fin.Succ(image.Texture),
                IMTLTexture texture => Fin.Succ(texture),
                BufferRange or Seq<RunOutput> => Fault.Of(ImagingReason.Unsupported, read.GetType()),
            }),
        };

    private Fin<(UInt128 Digest, Made Made)> Found(KernelResource read)
        => _graph.Digest(read).Bind(digest => _made.TryGetValue(digest, out Made made) ? Fin.Succ((digest, made)) : Fault.Of(MetalReason.Missing, read.GetType()));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels,
        MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => IO.lift(TexturePool.Bounded(extent)).Map(bounded => {
            using NSAutoreleasePool pool = new();
            return Owned(TexturePool.Temporary(Stream, bounded, readers, channels, format));
        });

    internal IO<MPSImage> Wrap(IMTLTexture texture)
        => IO.lift(() => Fault.Unless(texture.PixelFormat is not MTLPixelFormat.R32Uint, ImagingReason.Unsupported, texture.PixelFormat)
            .Bind(_ => texture.Dimensions).Bind(TexturePool.Bounded).Map(_ => Owned(new MPSImage(texture, texture.PixelFormat switch {
                MTLPixelFormat.R32Float or MTLPixelFormat.R16Float => 1u,
                MTLPixelFormat.RG32Float or MTLPixelFormat.RG16Float => 2u,
                _ => 4 * texture.ArrayLength,
            }))));

    private T Owned<T>(T image) where T : MPSImage {
        _images.Add(image);
        return image;
    }

    internal IO<MPSTemporaryImage> Scratch(PixelExtent extent, int channels = 4, MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => Temporary(extent, int.MaxValue, channels, format).Bind(static image => use(() => image, static held => IO.lift(held.Free)));

    internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step,
        MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32, int channels = 4)
        => from next in Scratch(extent, channels, format)
           from encoded in step(prior, next)
           from freed in IO.lift(prior.Free)
           select next;

    internal IO<Seq<MPSImage>> Slices(MPSImage image)
        => image.FeatureChannels is 4
            ? IO.pure(Seq(image))
            : Range(0, (int)image.FeatureChannels / 4).MapM(slice => Viewed(image.Texture, MTLTextureType.k2D, slice).Bind(Wrap));

    [Description("Pictures as copies of them stand in one texture. One picture that is as asked for stays as it is")]
    internal IO<Option<IMTLTexture>> Copied(PictureCopies copies)
        => copies.Pictures.MapM(Image).Bind(images => images switch {
            [] => IO.pure(Option<IMTLTexture>.None),
            [var only] when copies.Layer.IsSome => Viewed(only.Texture, MTLTextureType.k2D, copies.Layer.IfNone(0)).Map(Some),
            [var only] when !copies.Mipmapped => (copies.Layered ? Layers(only) : IO.pure(only.Texture)).Map(Some),
            [var only] when !copies.Layered && only.Texture.MipmapLevelCount > 1 => IO.pure(Some(only.Texture)),
            _ => Stacked(images, copies).Map(Some),
        });

    [Description("An image as an array of its layers, also where it has one")]
    internal static IO<IMTLTexture> Layers(MPSImage image)
        => image.Texture.TextureType is MTLTextureType.k2DArray ? IO.pure(image.Texture) : Viewed(image.Texture, MTLTextureType.k2DArray, 0);

    private static IO<IMTLTexture> Viewed(IMTLTexture texture, MTLTextureType type, int slice)
        => use(IO.lift(() => Optional(texture.CreateTextureView(texture.PixelFormat, type, new NSRange(0, 1), new NSRange(slice, 1)))
            .ToFin(Fault.Of(MetalReason.Refused, (texture.PixelFormat, texture.ArrayLength, slice)))));

    private IO<IMTLTexture> Stacked(Seq<MPSImage> images, PictureCopies copies)
        => from size in IO.lift(images[0].Dimensions)
           from alike in IO.lift(Fault.Unless(images.ForAll(image => (image.Width, image.Height) == (images[0].Width, images[0].Height)), ImagingReason.Mismatch, size))
           from stack in Rented(() => new MTLTextureDescriptor {
               TextureType = copies.Layered ? MTLTextureType.k2DArray : MTLTextureType.k2D, PixelFormat = copies.Format, Width = (nuint)size.Width, Height = (nuint)size.Height,
               ArrayLength = (nuint)images.Count, MipmapLevelCount = copies.Mipmapped ? (nuint)(int.Log2(int.Max(size.Width, size.Height)) + 1) : 1,
               StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
           })
           from drawn in images.Map((image, slice) => Viewed(stack, MTLTextureType.k2D, slice).Bind(Wrap).Bind(plane => Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), plane, [Some(image)]))).IterM(identity)
           from reduced in when(stack.MipmapLevelCount > 1, Stream.Blit(blit => blit.GenerateMipmapsForTexture(stack))).As()
           select Following(stack, images.Map(static image => image.Texture));

    internal IO<IMTLTexture> Rented(Func<MTLTextureDescriptor> shape)
        => IO.lift(() => {
            using MTLTextureDescriptor descriptor = shape();
            return Stream.Resources.Texture(descriptor);
        });

    internal Unit ReleaseImages() {
        using NSAutoreleasePool pool = new();
        List<MPSImage> images = _images;
        _images = [];
        images.ForEach(static image => {
            ignore(image is MPSTemporaryImage temporary ? temporary.Free() : unit);
            image.Dispose();
        });
        return unit;
    }

    // --- [NODES]

    internal IO<Unit> Encoded(Seq<Node> nodes, GraphItem root)
        => IO.lift(() =>
                from kept in _order.Traverse(held => held.Kept(Stream.Resources).Map(_ => Stream.After(held.Waits))).As()
                from begun in Begun(nodes.Filter(static node => node.Work is Work.Render { Stable: false } or Work.Planned { Plan.Kept.IsSome: true }).Count)
                let counted = _readers = toHashMap(nodes.Filter(static node => node.Key.IsNone).Map(static node => (node.Digest, node.Readers)))
                from digest in _graph.Digest(root)
                select ignore(_published = _frame
                    .Filter(textures => textures.Region.IsNone && !nodes.Exists(node => node.Inputs.Exists(input => input == digest)) && textures.Writable(Renderer.Device))
                    .Map(textures => (digest, textures.Write.Texture))))
            .Bind(_ => nodes.Index().IterM(entry => Encoded(entry.Item, entry.Index)));

    private Fin<Unit> Begun(int steps)
        => (_order.Bind(static held => held.History).Map(history => (History: history, Lent: Stream.Purpose is CommandPurpose.Lent ? Some(Stream.RootCommandBuffer) : None))
                || (steps > 0 ? Some((History: Stream.Resources.Hold(new TemporalHistory()), Lent: Option<IMTLCommandBuffer>.None)) : None))
            .Traverse(row => row.History.Begin(steps, _order.Exists(static held => held.Reset), row.Lent)).As()
            .Map(begun => begun.Iter(frame => _temporal = frame));

    internal IO<(T State, bool Continues)> Step<TKey, T>(TKey key, Func<Fin<T>> create) where TKey : notnull where T : IDisposable
        => IO.lift(() => Optional(_temporal).ToFin(Fault.Of(MetalReason.Missing, nameof(TemporalHistory)))
            .Bind(frame => frame.Step(key, _ => create()))
            .Map(found => (State: Stream.Resources.Hold(found.State).Value, found.Continues)));

    [Description("Seconds of a step's own clock since the frame before, either way. 0 where it doesn't go on from one")]
    internal IO<double> Elapsed(object key, double seconds) => Step(key, static () => Fin.Succ(new StepClock())).Map(held => held.State.Passed(seconds, held.Continues));

    [Description("What a step keeps from frame to frame, empty where it doesn't continue. A stream in place of a name is that itself")]
    internal IO<GraphicsStream> Kept(object key)
        => key is GraphicsStream own ? IO.pure(own) : Coding.Match(Some: static coded => IO.pure(coded.Stream), None: () =>
            from held in Step(key, GraphicsStream.Create)
            from cleared in when(!held.Continues, IO.lift(held.State.Cleared)).As()
            select held.State);

    [Description("Records an operation over a picture of a size, into what stands for each role it writes. The library makes what is left empty. Answers all it wrote, held until the GPU ends")]
    internal IO<HashMap<uint, IMTLResource>> Record(PlannedOperation operation, PixelExtent size, params Seq<PlannedSource> outputs) {
        return from read in operation.Read.MapM(row => Standing(row.Role, row.Source))
               from written in operation.Written.Map((role, index) => (Role: role, Source: outputs.At(index).IfNone(new PlannedSource(Option<IMTLTexture>.None)))).MapM(row => Standing(row.Role, row.Source, filled: false))
               from reached in operation.Reached.MapM(source => Standing(0u, source))
               from stream in operation.Kept.Traverse(Kept).As()
               from made in IO.lift(() => Recorded(read.Filter(static resource => resource.Object.IsSome) + written, reached.Choose(static resource => resource.Object).Strict(), stream))
               select made + toHashMap(written.Choose(static resource => resource.Object.Map(held => (resource.Role, held))));

        Fin<HashMap<uint, IMTLResource>> Recorded(Seq<PlannedResource> resources, Seq<IMTLResource> reached, Option<GraphicsStream> stream)
            => GraphicsSession.Of(Renderer).Bind(session => GraphicsSession.Shaders(Renderer, operation.Library).Bind(shaders => {
                using PlannedCall call = new(operation, operation.Size.IfNone(size), resources) { Reached = reached, Stream = stream, Shaders = shaders };
                return session.Record(Stream, call, operation.Name);
            }));
    }

    [Description("Draws an operation into a picture of its own, as large as the size it is drawn over unless its plan decides")]
    internal IO<Made> Operated(Node node, WorkSize over, Func<PixelExtent, Fin<PlannedOperation>> stated, bool numbers)
        => (from size in over switch { PixelExtent extent => IO.pure(extent), Picture picture => Extent(picture) }
            from operation in IO.lift(() => stated(size))
            from extent in IO.lift(() => operation.Made(size))
            from made in numbers
                ? Numbered(node, extent, texture => Record(operation, size, new PlannedSource((IMTLResource)texture)).Map(static _ => unit)).Map(static texture => new Made(texture))
                : Produced(node, extent, destination => Record(operation, size, destination).Map(static _ => unit)).Map(static image => new Made(image))
            select made).Bracket();

    private IO<PlannedResource> Standing(uint role, PlannedSource source, bool filled = true) {
        return source switch {
            Option<Picture> picture => IO.lift(() => picture.Traverse(Stands).As()).Map(Textured),
            KernelResource resource => Argument(resource).Bind(argument => argument switch {
                Option<IMTLTexture> texture => IO.pure(Textured(texture)),
                KernelBuffer rows => rows switch {
                    BufferRange range => IO.pure(Ranged(range)),
                    BoundRecord { Handles.IsEmpty: true, Bytes: var bytes } => IO.lift(() => Renderer.Textures.Leased<byte>(bytes.Span).Map(Stream.Resources.Hold))
                        .Map(lease => Placed(Some<IMTLResource>(lease.Buffer))),
                    BoundRecord => IO.fail<PlannedResource>(Fault.Of(ImagingReason.Unsupported, (role, nameof(KernelRows.Stated)))),
                },
            }),
            PictureCopies copies => Copied(copies).Map(Textured),
            MPSImage image => IO.pure(Textured(Some(image.Texture))),
            Option<IMTLTexture> texture => IO.pure(Textured(texture)),
            BufferRange range => IO.pure(Ranged(range)),
            IMTLResource resource => IO.pure(Placed(Some(resource))),
        };

        PlannedResource Textured(Option<IMTLTexture> texture)
            => Placed(texture.Map(static held => (IMTLResource)held)) with { Version = texture.Filter(_ => filled).Map(VersionOf).IfNone(0UL) };

        PlannedResource Ranged(BufferRange range) => Placed(Some<IMTLResource>(range.Buffer)) with { Offset = range.Offset };

        PlannedResource Placed(Option<IMTLResource> held) => new(role, held, filled);
    }

    private Unit Ended(bool completed) => Optional(Interlocked.Exchange(ref _temporal, value: null)).Iter(frame => frame.Ended(completed));

    internal Unit Drained() => _publishing.IsSome ? unit : ReleaseImages();

    internal Error Abandon(Error error) {
        Volatile.Write(ref _abandoned, 1);
        ignore(Ended(completed: false));
        using (Activity? active = Interlocked.Exchange(ref _span, value: null))
            _ = active.Failed(error);
        return error;
    }

    internal void Drop() {
        Volatile.Write(ref _abandoned, 1);
        ignore(Ended(completed: false));
        Interlocked.Exchange(ref _span, value: null)?.Dispose();
        Interlocked.Exchange(ref _signal, value: null)?.Dispose();
        ignore(ReleaseImages());
    }

    internal Fin<Unit> Finished(Option<IMTLTexture> root) {
        CommandStream stream = Stream.Settled();
        return stream.Output(_publishing.Map(work => work.Map(_ => ReleaseImages())), root, _order, outcome => {
            _ = Interlocked.Or(ref _abandoned, outcome.IsSucc ? 0 : 1);
            ignore(Ended(outcome.IsSucc));
            ignore(outcome.IsFail ? _order.Iter(static held => held.Raised()) : unit);
            using IMTLSharedEvent? signal = Interlocked.Exchange(ref _signal, value: null);
            using Activity? active = Interlocked.Exchange(ref _span, value: null);
            (double gpu, double schedule) = stream.Took;
            ignore(stream.Purpose is CommandPurpose.Own ? fun(() => MetalRenderer.RecordMetrics(gpu, schedule, outcome.IsSucc, _operation))() : unit);
            _ = active?.SetTag("metal.device", Renderer.Device.Name).SetTag("metal.stages", _stages).SetTag("metal.gpu.duration_s", gpu)
                .SetTag("metal.schedule.duration_s", schedule);
            ignore(outcome.IfFail(error => active.Failed(error)));
        });
    }

    private Error Refused(Node node, Error error)
        => Stream.Purpose is not CommandPurpose.Own && error.HasReason(MetalReason.Unsupported)
            ? _graph.Item(node.Digest).Match(Some: item => Fault.Of(MetalReason.Unsupported, item is KernelRun run ? run.Function : item.GetType(), inner: error), None: () => error)
            : error;

    private IO<Unit> Encoded(Node node, int stage)
        => from pins in IO.lift(() => Pin(node.Inputs))
           from made in Encoded(node).Ensuring(IO.lift(() => Unpin(node))).MapFail(error => Refused(node, error))
           select Recorded(node, made, stage);

    private IO<Made> Encoded(Node node)
        => node.Work switch {
            Work.Supplied supplied => Bound(supplied).Map(static texture => new Made(texture)),
            Work.Data { Source: PixelSource.Held held } => IO.lift(() => held.Resource.Texture(Stream.Resources)).Map(static texture => new Made(texture)),
            Work.Data data => Uploaded(node, data.Source).Map(static texture => new Made(texture)),
            Work.Cached cached => IO.pure(new Made(cached.Texture)),
            Work.FusedChain chain => Image(chain.Source).Bind(source => Published(node, source).Match(
                Some: target => Wrap(target).Bind(destination => Stitched(chain, source, destination, Deferred).Map(_ => destination)),
                None: () => Transform(node, chain.Source, Fin.Succ, (read, destination) => Stitched(chain, read, destination, identity)))).Map(static image => new Made(image)),
            Work.Layers layers => Operated(node, layers.Backdrop, _ => Passes.Layers.Stated(layers.Backdrop, layers.Laid)),
            Work.Kernel kernel =>
                (from reads in kernel.Reads.MapM(Texture)
                 from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Sized(reads.Head))
                 from image in Produced(node, extent, destination => Handles(kernel.Record, kernel.Record.Buffers).Bind(handles =>
                     kernel.Record.Encode(Stream, Some(destination.Texture).Cons(reads.Map(static read => Some(read))), handles)))
                 select new Made(image)).Bracket(),
            Work.Run run => Ran(node, run).Bracket(),
            Work.Planned { Stated.Outputs: var outputs, Plan: var plan } => Planned(node, plan, outputs).Bracket(),
            Work.Output output => IO.lift(() => Claimed(node, output)),
            Work.Render render => render.Encode(this, node),
        };

    [Description("Size of a picture, which an operation over it takes where it writes something of another")]
    internal IO<PixelExtent> Extent(Picture picture) => Texture(picture).Bind(static texture => Sized(Some(texture)));

    private static IO<PixelExtent> Sized(Option<IMTLTexture> texture)
        => IO.lift(texture.ToFin(Fault.Of(MetalReason.Missing, nameof(PixelExtent))).Bind(static read => read.Dimensions));

    // --- [RUNS]

    private IO<Made> Ran(Node node, Work.Run run) {
        Option<Picture> first = run.Stated.Reads.Choose(static read => read is Picture pass ? Some(pass) : None).Head;
        return run.Stated.Outputs is [KernelOutput.Picture only]
            ? from extent in Shaped(only)
              from image in Produced(node, extent, destination => Issued([new KernelArgument(Some(destination.Texture))]), only.Channels)
              select new Made(image)
            : from outputs in run.Stated.Outputs.MapM(Stored)
              from issued in Issued(outputs.Map(static output => output switch {
                  TextureLease lease => new KernelArgument(Some(lease.Texture)),
                  IMTLTexture texture => new KernelArgument(Some(texture)),
                  BufferRange rows => new KernelArgument(new KernelBuffer(rows)),
              }).Strict())
              select new Made(outputs.Strict());

        IO<PixelExtent> Shaped(KernelOutput.Picture picture)
            => picture.Extent.Match(Some: static stated => IO.pure(stated), None: () => (picture.Like || first).Traverse(Texture).As().Bind(Sized));

        IO<Unit> Issued(Seq<KernelArgument> written)
            => from read in run.Stated.Reads.MapM(Argument)
               from handles in Handles(run.Record, read.Choose(static argument => argument is KernelBuffer rows ? Some(rows) : None).Strict())
               from issued in run.Record.Encode(Stream, written, read, handles)
               select issued;

        IO<RunOutput> Stored(KernelOutput output)
            => output switch {
                KernelOutput.Picture picture => Shaped(picture).Bind(extent => IO.lift(() => Renderer.Textures.Leased(extent, picture.Channels, TargetKind.Written)
                    .Map(lease => new RunOutput(Stream.Resources.Hold(lease))))),
                KernelOutput.Volume volume => IO.lift(() => {
                    using MTLTextureDescriptor shape = new() {
                        TextureType = MTLTextureType.k3D, PixelFormat = TexturePool.Floats(volume.Channels),
                        Width = (nuint)volume.Extent.Width, Height = (nuint)volume.Extent.Height, Depth = (nuint)volume.Depth,
                        StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                    };
                    return Renderer.Textures.Leased(shape).Map(lease => new RunOutput(Stream.Resources.Hold(lease)));
                }),
                KernelOutput.Rows rows => IO.lift(() => Stream.Resources.Buffer(nuint.Max(1, (nuint)rows.Count * (nuint)rows.Stride))).Map(static buffer => new RunOutput(new BufferRange(buffer))),
                KernelOutput.Updated updated => Changed(updated.Prior),
            };
    }

    [Description("Records a plan of any library between the pictures it reads and those that read it")]
    private IO<Made> Planned(Node node, KernelPlan plan, Seq<KernelOutput> outputs) {
        PlannedOperation operation = new(plan.Library, plan.Planner, _ => {
            (nint address, IDisposable owner) = plan.Record();
            ignore(Stream.Resources.Keep(owner));
            return address;
        }, plan.Writes, plan.Reads.Map(read => (read.Role, read.Resource is Picture picture && plan.Mipmapped.Exists(role => role == read.Role)
            ? new PlannedSource(PictureCopies.WithMipmaps(Some(picture))) : new PlannedSource(read.Resource))).Strict()) {
            Library = plan.Library, Kept = plan.Kept, Reached = plan.Reached.Map(static read => new PlannedSource(read)).Strict(),
        };
        return outputs is [KernelOutput.Picture { Channels: 4, Extent: { IsSome: true } sized }]
            ? Produced(node, sized.IfNone(plan.Size), destination => Record(operation, plan.Size, destination).Map(static _ => unit)).Map(static image => new Made(image))
            : from matched in IO.lift(Fault.Unless(outputs.Count == plan.Writes.Count, ImagingReason.Mismatch, (outputs.Count, plan.Writes.Count)))
              from given in outputs.MapM(Given)
              from made in Record(operation, plan.Size, given.Map(static held => held.Map(Stood).IfNone(new PlannedSource(Option<IMTLTexture>.None))).Strict())
              from results in plan.Writes.Zip(given).Zip(outputs, static (row, output) => (Role: row.First, Given: row.Second, Output: output)).MapM(row => IO.lift(
                  (row.Given || made.Find(row.Role).Bind(resource => Written(resource, row.Output))).ToFin(Fault.Of(MetalReason.Missing, row.Role))))
              select outputs is [KernelOutput.Picture] && results is [var alone] ? Alone(alone) : new Made(results.Strict());

        IO<Option<RunOutput>> Given(KernelOutput output)
            => output switch {
                KernelOutput.Picture { Extent: var extent, Channels: var channels } => extent.Traverse(size => IO.lift(() => Renderer.Textures.Leased(size, channels, TargetKind.Written)
                    .Map(lease => new RunOutput(Stream.Resources.Hold(lease))))).As(),
                KernelOutput.Updated { Prior: var prior } => Changed(prior).Map(Some),
                KernelOutput.Volume or KernelOutput.Rows => IO.pure(Option<RunOutput>.None),
            };

        static PlannedSource Stood(RunOutput held)
            => held switch { TextureLease lease => new PlannedSource((IMTLResource)lease.Texture), IMTLTexture texture => new PlannedSource((IMTLResource)texture), BufferRange rows => new PlannedSource(rows) };

        static Option<RunOutput> Written(IMTLResource resource, KernelOutput output)
            => output is KernelOutput.Rows ? resource.As<IMTLBuffer>().Map(static buffer => new RunOutput(new BufferRange(buffer))) : resource.As<IMTLTexture>().Map(static texture => new RunOutput(texture));
    }

    private Fin<Made> Claimed(Node node, Work.Output output)
        => (_made.TryGetValue(output.Run, out Made made) && made is Seq<RunOutput> outputs ? outputs.At(output.Index) : None).ToFin(Fault.Of(MetalReason.Missing, output))
            .Bind(claimed => claimed is TextureLease lease ? node.Key.Match(
                Some: key => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)).Map(kept => new Made(Stream.Resources.Made(key, kept, node.Ancestors, node.Stamps))),
                None: () => Fin.Succ(Alone(claimed))) : Alone(claimed));

    private static Made Alone(RunOutput result) => result switch { TextureLease lease => new Made(lease.Texture), IMTLTexture texture => new Made(texture), BufferRange rows => new Made(rows) };

    private IO<RunOutput> Changed(KernelResource prior) {
        return prior switch {
            KernelRows.Held or KernelVolume.Held or Picture.Image { Source: PixelSource.Held } => Argument(prior).Bind(argument => IO.lift(Kept(argument))),
            Picture or KernelVolume.Written or KernelRows => from argument in Argument(prior)
                                                             from changed in Alone(prior) ? IO.lift(Kept(argument)) : Copied(argument)
                                                             select changed,
            _ => IO.fail<RunOutput>(Fault.Of(ImagingReason.Unsupported, prior.GetType())),
        };

        bool Alone(KernelResource read)
            => read is KernelRows.Written or KernelVolume.Written && _graph.Digest(read).ToOption().Bind(_readers.Find).Exists(static readers => readers is 1);

        static Fin<RunOutput> Kept(KernelArgument argument)
            => argument switch {
                Option<IMTLTexture> texture => texture.Map(static held => new RunOutput(held)).ToFin(Fault.Of(MetalReason.Missing, nameof(KernelOutput.Updated))),
                KernelBuffer rows => rows is BufferRange range ? new RunOutput(range) : Fault.Of(ImagingReason.Unsupported, nameof(KernelRows.Stated)),
            };
    }

    private IO<RunOutput> Copied(KernelArgument prior)
        => prior switch {
            Option<IMTLTexture> texture => from source in IO.lift(texture.ToFin(Fault.Of(MetalReason.Missing, nameof(KernelOutput.Updated))))
                                           from target in IO.lift(() => {
                                               using MTLTextureDescriptor shape = new() {
                                                   TextureType = source.TextureType, PixelFormat = source.PixelFormat, Width = source.Width, Height = source.Height, Depth = source.Depth,
                                                   ArrayLength = source.ArrayLength, StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                                               };
                                               return Renderer.Textures.Leased(shape).Map(Stream.Resources.Hold);
                                           })
                                           from copied in Stream.Blit(blit => blit.Copy(source, 0, 0, target.Texture, 0, 0, source.ArrayLength, 1))
                                           select new RunOutput(target),
            KernelBuffer rows => from source in rows switch {
                BufferRange range => IO.pure((range.Buffer, range.Offset, Length: range.Buffer.Length - range.Offset)),
                BoundRecord { Bytes: var bytes } => IO.lift(() => Renderer.Textures.Leased<byte>(bytes.Span).Map(Stream.Resources.Hold))
                    .Map(lease => (lease.Buffer, Offset: (nuint)0, Length: (nuint)bytes.Length)),
            }
                                 from target in IO.lift(() => Stream.Resources.Buffer(source.Length))
                                 from copied in Stream.Blit(blit => blit.CopyFromBuffer(source.Buffer, source.Offset, target, 0, source.Length))
                                 select new RunOutput(new BufferRange(target)),
        };

    internal IO<KernelArgument> Argument(KernelResource read)
        => read switch {
            Picture or KernelVolume => Texture(read).Map(static texture => new KernelArgument(Some(texture))),
            KernelRows rows => Rows(rows).Map(static buffer => new KernelArgument(buffer)),
            _ => IO.pure(new KernelArgument(Option<IMTLTexture>.None)),
        };

    private IO<IMTLTexture> Volume(KernelVolume volume)
        => volume switch {
            KernelVolume.Written => IO.lift(() => Stands(volume)),
            KernelVolume.Held held => IO.lift(() => held.Resource.Texture(Stream.Resources)),
            KernelVolume.Deferred when Stream.Purpose is CommandPurpose.Lent => IO.fail<IMTLTexture>(Fault.Of(MetalReason.Unsupported, nameof(KernelVolume.Deferred))),
            KernelVolume.Deferred deferred => Stream.Resources.Opened(deferred.Key, deferred.Opened).Bind(cells => IO.lift(() => cells.Texture(Stream.Resources))),
        };

    internal IO<KernelBuffer> Rows(KernelRows rows)
        => rows switch {
            KernelRows.Stated stated => IO.pure(new KernelBuffer(stated.Record)),
            KernelRows.Held held => IO.lift(() => held.Resource.Buffer(Stream.Resources)).Map(buffer => new KernelBuffer(new BufferRange(buffer, (nuint)held.Offset))),
            KernelRows.Deferred when Stream.Purpose is CommandPurpose.Lent => IO.fail<KernelBuffer>(Fault.Of(MetalReason.Unsupported, nameof(KernelRows.Deferred))),
            KernelRows.Deferred deferred => Stream.Resources.Opened(deferred.Key, deferred.Opened).Bind(held => IO.lift(() => held.Buffer(Stream.Resources))).Map(static buffer => new KernelBuffer(new BufferRange(buffer))),
            KernelRows.Written => IO.lift(() => Found(rows).Bind(static found => found.Made is BufferRange range ? Fin.Succ(new KernelBuffer(range)) : Fault.Of(MetalReason.Missing, nameof(KernelRows)))),
        };

    [Description("Copies what a reading asks for out of the commands, for it to be answered once they have ended")]
    internal IO<Unit> Read(KernelResource asked)
        => asked switch {
            Picture.Measured measured => Image(measured).Bind(image => Stream.Reading(measured, image)),
            KernelRows rows => Rows(rows).Bind(held => held is BufferRange range ? Stream.Reading(rows, range) : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, nameof(KernelRows.Stated)))),
            _ => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, asked.GetType())),
        };

    [Description("Draws a picture into an image a pass holds, in the middle of the pass's own commands")]
    internal IO<Unit> Drawn(Picture picture, MPSImage destination)
        => from graph in IO.lift(() => PictureGraph.Lowered(picture, [], MetalRenderer.Contents, Stream.Pipelines.Stitchable, Renderer.Support))
           from root in IO.lift(() => graph.Digest(picture))
           from scope in IO.lift(() => new CommandScope(Renderer, Stream, None, graph, _operation, stages: 0, span: null, None) { _given = Some((root, destination)) })
           from drawn in (from encoded in scope.Encoded(graph.Compiled([], Stream.Resources.Found), picture)
                          from image in scope.Image(picture)
                          from placed in ReferenceEquals(image, destination) ? IO.pure(unit) : Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), destination, [image])
                          select placed).Bracket().Ensuring(IO.lift(scope.ReleaseImages))
           select drawn;

    private Option<IMTLTexture> Published(Node node, MPSImage source)
        => _published.Filter(output => node.Key.IsNone && output.Digest == node.Digest && (output.Target.Width, output.Target.Height) == (source.Width, source.Height))
            .Map(static output => output.Target);

    private IO<Unit> Deferred(IO<Unit> work) => IO.lift(() => ignore(_publishing = Some(work)));

    internal IO<MPSImage> Produced(Node node, PixelExtent extent, Func<MPSImage, IO<Unit>> encode, int channels = 4)
        => _given.Filter(given => given.Digest == node.Digest && (given.Image.Width, given.Image.Height) == ((nuint)extent.Width, (nuint)extent.Height)).Match(
            Some: static given => IO.pure(given.Image),
            None: () => node.Key.Match(
                Some: key => IO.lift(() => Renderer.Textures.Leased(extent, channels, node.Work.Target).Map(texture => Stream.Resources.Made(key, texture, node.Ancestors, node.Stamps))).Bind(Wrap),
                None: () => node.Readers > 0
                    ? Temporary(extent, node.Readers, channels).Map<MPSImage>(static image => image)
                    : IO.lift(() => Stream.Resources.Texture(extent, channels, node.Work.Target)).Bind(Wrap)))
            .Bind(destination => encode(destination).Map(_ => destination));

    [Description("Texture of whole numbers a node writes, which stands in no image")]
    internal IO<IMTLTexture> Numbered(Node node, PixelExtent extent, Func<IMTLTexture, IO<Unit>> encode)
        => IO.lift(() => Renderer.Textures.Leased(new TextureShape(extent, MTLPixelFormat.R32Uint, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))
                .Map(lease => node.Key.Match(Some: key => Stream.Resources.Made(key, lease, node.Ancestors, node.Stamps), None: () => Stream.Resources.Hold(lease).Texture)))
            .Bind(texture => encode(texture).Map(_ => texture));

    internal IO<MPSImage> Transform(Node node, Picture input, Func<PixelExtent, Fin<PixelExtent>> sized, Func<MPSImage, MPSImage, IO<Unit>> encode)
        => from source in Image(input)
           from extent in IO.lift(source.Dimensions)
           from size in IO.lift(sized(extent))
           from image in Produced(node, size, destination => encode(source, destination))
           select image;

    [Description("States that a texture holds the same for as long as its number stays, which native code keeps what it prepares from it by")]
    private IMTLTexture Dated(IMTLTexture texture, UInt128 digest, UInt128 content = default) {
        _versions[texture.Handle] = (ulong)new XxHash128().Integer(digest).Integer(content).GetCurrentHashAsUInt128() | 1UL;
        return texture;
    }

    [Description("The number of a texture, taken from the one it is a view of where it has none of its own. 0 for one that can change")]
    private ulong VersionOf(IMTLTexture texture)
        => _versions.TryGetValue(texture.Handle, out ulong own) ? own : Optional(texture.ParentTexture).Map(VersionOf).Filter(static held => held is not 0UL)
            .Map(held => (ulong)new XxHash128().Integer(held).Integer((ulong)texture.ParentRelativeLevel).Integer((ulong)texture.ParentRelativeSlice).GetCurrentHashAsUInt128() | 1UL)
            .IfNone(0UL);

    [Description("States that a texture copied from others holds the same for as long as they do. It has to stand until the commands end")]
    private IMTLTexture Following(IMTLTexture copy, Seq<IMTLTexture> sources) {
        Seq<ulong> versions = sources.Map(VersionOf).Strict();
        return versions.Exists(static version => version is 0UL)
            ? copy : Dated(copy, new XxHash128().Rows(versions, static (held, version) => held.Integer(version)).GetCurrentHashAsUInt128());
    }

    private Unit Recorded(Node node, Made made, int stage) {
        _made[node.Digest] = made;
        ignore(from texture in made switch { MPSImage image => Some(image.Texture), IMTLTexture held => Some(held), BufferRange or Seq<RunOutput> => None }
               from stated in node.Key.Map(static key => (key.Digest, key.Content))
                   || (node.Work is Work.Data { Source: PixelSource.Held { Resource.Version: var version } } ? version.Map(static digest => (Digest: digest, Content: UInt128.Zero)) : None)
               select Dated(texture, stated.Digest, stated.Content));
        Optional(_signal).Iter(shared => {
            ulong value = (ulong)(stage + 1);
            double fraction = (double)value / _stages;
            shared.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) =>
                _progress.Filter(_ => Volatile.Read(ref _abandoned) is 0).Iter(reporter => reporter.Report(fraction)));
            Stream.Settled().EncodeSignal(shared, value);
        });
        return unit;
    }

    // --- [READ_COUNTS]

    private Unit Pin(Seq<UInt128> inputs) {
        _pinned = inputs.Choose(input => _made[input] is MPSTemporaryImage image ? Some(image) : None).Distinct()
            .Map(static image => (Image: image, Count: image.ReadCount)).Strict();
        return _pinned.Iter(static entry => entry.Image.ReadCount = int.MaxValue);
    }

    private Unit Unpin(Node node) {
        Seq<(MPSTemporaryImage Image, nuint Count)> pins = _pinned;
        bool deferred = _publishing.IsSome && _published.Exists(output => output.Digest == node.Digest);
        _pinned = [];
        return pins.Iter(entry => entry.Image.ReadCount = entry.Count - (deferred ? 0u : 1u));
    }

    private Unit Read(MPSImage image)
        => image is MPSTemporaryImage temporary && !_pinned.Exists(pin => ReferenceEquals(pin.Image, temporary)) && temporary.ReadCount is > 0 and var reads
            ? ignore(temporary.ReadCount = reads - 1)
            : unit;

    // --- [TEXTURES]

    private IO<IMTLTexture> Bound(Work.Supplied work)
        => IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing,
            work.Role.Match<object>(Some: static role => role, None: static () => nameof(Picture.Frame))))).Map(static found => found.Texture);

    private Option<IMTLTexture> Known(TextureKey key) => Stream.Resources.Found(key).Map(texture => Dated(texture, key.Digest, key.Content));

    private IMTLTexture Filled(TextureKey key, TextureLease texture) => Dated(Stream.Resources.Filled(key, texture), key.Digest, key.Content);

    private IO<IMTLTexture> Uploaded(Node node, PixelSource source) {
        TextureKey key = node.Key.IfNone(TextureKey.Pass(node.Digest));
        return IO.lift(() => Known(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => (source switch {
            PixelSource.Frame held => IO.lift(() => Renderer.Textures.Leased(held.Data)),
            PixelSource.Held => IO.fail<TextureLease>(Fault.Of(MetalReason.Unsupported, nameof(PixelSource.Held))),
            PixelSource.Deferred when Stream.Purpose is CommandPurpose.Lent => IO.fail<TextureLease>(Fault.Of(MetalReason.Unsupported, nameof(PixelSource.Deferred))),
            PixelSource.Deferred deferred => deferred.Opened.Bind(pixels => Renderer.Textures.Leased(pixels, Some(deferred.Key))).Bracket(),
        }).Map(lease => Filled(key, lease))));
    }

    private Fin<IMTLTexture> Table(PixelFrame table) {
        TextureKey key = new(typeof(PixelFrame), table.Digest);
        return Known(key).Match(Some: Fin.Succ, None: () => Renderer.Textures.Leased(table).Map(lease => Filled(key, lease)));
    }

    // --- [ENCODING]

    internal IO<Unit> Dispatch(KernelRecord record, MPSImage destination, Seq<Option<MPSImage>> reads)
        => Reading(record, reads.Choose(identity).Strict(), handles =>
            record.Encode(Stream, Some(destination.Texture).Cons(reads.Map(static read => read.Map(static image => image.Texture))), handles));

    internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => Copy(destination, [(source, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty)]);

    internal IO<Unit> Copy(MPSImage destination, Seq<(MPSImage Source, Rectangle Region, Point Place)> parts)
        => Stream.Blit(blit => parts.Iter(part => blit.CopyFromTexture(
            part.Source.Texture, 0, 0, new MTLOrigin(part.Region.X, part.Region.Y, 0), new MTLSize(part.Region.Width, part.Region.Height, 1),
            destination.Texture, 0, 0, new MTLOrigin(part.Place.X, part.Place.Y, 0))));

    private IO<Unit> Stitched(Work.FusedChain chain, MPSImage source, MPSImage destination, Func<IO<Unit>, IO<Unit>> issue) {
        KernelRecord record = KernelRecord.Stitched(chain.Steps, chain.Window);
        bool drawn = destination.Texture.Drawn;
        IO<Unit> compiled = drawn
            ? use(Stream.Drawing(record.Called(ShaderFunction.ImagingColorProgramDrawn), destination.PixelFormat)).Map(static _ => unit).Bracket()
            : use(Stream.Kernel(record)).Map(static _ => unit).Bracket();
        return compiled.Bind(_ => Reading(record, [source], handles => issue(drawn
            ? record.Draw(Stream, destination.Texture, source.Texture, handles)
            : record.Encode(Stream, [Some(destination.Texture), Some(source.Texture)], handles))));
    }

    private IO<Seq<(int Buffer, int Offset, IMTLTexture Texture)>> Handles(KernelRecord record, Seq<KernelBuffer> rows)
        => Bound(record, rows).MapM(handle => Texture(handle.Source).Map(texture => (handle.Buffer, handle.Offset, Texture: texture)));

    private static Seq<(int Buffer, int Offset, KernelResource Source)> Bound(KernelRecord record, Seq<KernelBuffer> rows)
        => record.Stated(rows).Map(static (buffer, index) => buffer is BoundRecord held ? held.Handles.Map(handle => (Buffer: index, handle.Offset, handle.Source)) : []).Bind(identity);

    [Description("Encodes a kernel over images, which count as read once it is issued, with those its record binds")]
    private IO<Unit> Reading(KernelRecord record, Seq<MPSImage> inputs, Func<Seq<(int Buffer, int Offset, IMTLTexture Texture)>, IO<Unit>> encode)
        => from handles in Handles(record, record.Buffers)
           from issued in encode(handles)
           from _ in IO.lift(() => (inputs + Bound(record, record.Buffers).Choose(handle => Found(handle.Source).ToOption().Bind(static found => found.Made is MPSImage image ? Some(image) : None)))
               .Distinct().Iter(image => Read(image)))
           select issued;
}
