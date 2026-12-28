using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using System.Threading.Channels;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using Darkroom.Styles;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Imaging;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PictureKey(Guid SourceId, long SourceRevision, PictureKind Kind, UnitRect Crop, PixelExtent Extent) {
    public bool Fine { get; init; }
    internal Option<KeptGeneration> Kept { get; init; }
    internal Option<ComparisonPage> Comparison { get; init; }

    internal bool Native { get; init; }
}

internal sealed record CaptureKey(ViewportCapture Capture, DocumentStamp Scene, Option<ComparisonPage> Comparison, Option<StyleRevision> Appearance);

[SupportedOSPlatform("macos")]
internal sealed class PictureCache : IDisposable {
    private sealed class Demand(CancellationToken ended) : IDisposable {
        private readonly CancellationTokenSource _source = CancellationTokenSource.CreateLinkedTokenSource(ended);
        internal CancellationToken Token => _source.Token;
        internal int Callers { get; set; }

        public void Dispose() {
            using (_source) _source.Cancel();
        }
    }

    private sealed class Rendered(TextureLease texture, Option<PictureDifference> reach) : IDisposable {
        private int _read;

        internal TextureLease Texture { get; } = texture;
        internal Option<PictureDifference> Reach { get; } = reach;
        internal bool First() => Interlocked.Exchange(ref _read, 1) is 0;
        public void Dispose() => Texture.Dispose();
    }

    private const int Capacity = 256;
    private static readonly ConditionalWeakTable<RhinoDoc, PictureCache> s_documents = [];

    private readonly IScopedAsyncCache<PictureKey, Rendered> _pictures = Cached<PictureKey, Rendered>(Capacity);
    private readonly IScopedAsyncCache<CaptureKey, TextureLease> _captures = Cached<CaptureKey, TextureLease>(Capacity);
    private readonly IScopedAsyncCache<KeptGeneration, GradedFrame> _kept = Cached<KeptGeneration, GradedFrame>(24);
    private readonly IScopedAsyncCache<KeptGeneration, GradedFrame> _prints = Cached<KeptGeneration, GradedFrame>(OutputProof.Comparison.Most);
    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly ICache<(Guid Source, long Revision, EffectChain Stack, Guid Effect), PictureDifference> _reaches =
        new ConcurrentLruBuilder<(Guid, long, EffectChain, Guid), PictureDifference>().WithCapacity(Capacity).Build();
    private readonly Ref<Option<Owned<(ComparisonPage Page, CancellationToken Token)>>> _active =
        Ref(Option<Owned<(ComparisonPage, CancellationToken)>>.None);
    private readonly Atom<Option<(DocumentStamp Scene, CameraView Camera)>> _compared = Atom(Option<(DocumentStamp Scene, CameraView Camera)>.None);
    private readonly Channel<Unit> _displaying = Channel.CreateBounded<Unit>(1);
    private readonly Channel<Unit> _reading = Channel.CreateBounded<Unit>(1);
    private readonly Lock _gate = new();
    private readonly Dictionary<(object Cache, object Key), Demand> _wanted = [];
    private int _disposed;
    internal EnvIO Lifetime { get; } = EnvIO.New(token: CancellationToken.None);

    static PictureCache()
        => RhinoDoc.CloseDocument += static (_, args) => toSeq(s_documents)
            .Filter(row => args.DocumentSerialNumber is not 0 && row.Key.RuntimeSerialNumber == args.DocumentSerialNumber).Iter(static row => row.Value.Dispose());

    private static IScopedAsyncCache<TKey, T> Cached<TKey, T>(int capacity) where TKey : notnull where T : class, IDisposable
        => new ConcurrentLruBuilder<TKey, T>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    public static PictureCache Of(RhinoDoc doc) => s_documents.GetValue(doc, static _ => new PictureCache());

    public Source<Unit> Changed => _changes.Source;

    internal IO<T> Read<T>(IO<T> read)
        => IO.env.Bind(scope => Serialized(_reading, read.Scoped(Some(scope))));

    internal static IO<T> Serialized<T>(Channel<Unit> gate, IO<T> work)
        => IO.liftVAsync(scope => gate.Writer.WriteAsync(unit, scope.Token).ToUnit())
            .Using(_ => work, _ => IO.lift(() => ignore(gate.Reader.TryRead(out _))));

    public IO<TextureLease> GetOrRender(PictureKey key, Func<IO<TextureLease>> render)
        => Used(key, () => render().Map(texture => {
            Drop(_pictures, old => key.Native && old.Native && (old.SourceId, old.SourceRevision, old.Kind) != (key.SourceId, key.SourceRevision, key.Kind));
            return new Rendered(texture, None);
        }),
            static picture => IO.lift(() => picture.Texture.Retain().ToFin(Errors.Cancelled)));

    internal IO<Unit> Follow(Option<(DocumentStamp Scene, CameraView Camera)> compared) => _compared.SwapIO(_ => compared).Map(unit);

    internal IO<TextureLease> GetOrCapture(CaptureKey key, Func<IO<TextureLease>> capture)
        => use(Lease(_captures, key, () => (
                from wanted in IO.lift(() => guard<Error>(key.Comparison.IsNone || _compared.Value.ForAll(now => now.Scene == key.Scene && key.Capture.Cameras.ForAll(camera => Stands(now.Camera, camera))),
                    () => Errors.Cancelled).ToFin())
                from texture in capture()
                from dropped in IO.lift(() => Drop(_captures, old => old.Comparison == key.Comparison && old.Capture.Mode == key.Capture.Mode
                    && (old.Scene != key.Scene || (key.Comparison.IsSome && !old.Capture.Cameras.Zip(key.Capture.Cameras).ForAll(static pair => Stands(pair.First, pair.Second)))
                        || old.Appearance.Exists(stale => key.Appearance.Exists(stale.Precedes)))))
                from trimmed in Trim(_captures, texture)
                select texture).Uninterrupted.OnMainThread, key.Comparison))
            .Bind(static held => IO.lift(() => held.Value.Retain().ToFin(Errors.Cancelled))).Bracket();

    private static bool Stands(CameraView left, CameraView right) => (left.Frame, left.Target, left.Lens) == (right.Frame, right.Target, right.Lens);

    internal IO<T> Film<T>(PictureKey key, Func<IO<(TextureLease Texture, PictureDifference Reach)>> render, Func<TextureLease, PictureDifference, IO<T>> read)
        => Used(key, () => render().Map(static made => new Rendered(made.Texture, Some(made.Reach))),
            picture => IO.lift(picture.Reach.ToFin(Fault.Of(RhinoReason.Missing, key))).Bind(reach => read(picture.Texture, reach)));

    internal IO<T> Kept<T>(RhinoDoc doc, KeptGeneration kept, KeptSize size, Func<GradedFrame, IO<T>> read)
        => use(Lease(size.Map(picture: _kept, print: _prints), kept, () => KeptFrames.Find(doc, kept, size)
                .Bind(frame => IO.lift(frame.ToFin(Fault.Of(FinishingReason.Missing, kept))))))
            .Bind(held => read(held.Value)).Bracket();

    private IO<Unit> Displaying(RhinoDoc doc)
        => Serialized(_displaying,
                from shown in Workspace.ViewOf(doc).Read
                let view = shown.Head
                let page = view.Bind(static held => held.ViewportComparison.Bind(static mode => mode.Comparison)
                    || held.Held<PictureTool.Strip>().Map(static strip => strip.Bands.Comparison))
                from prior in IO.lift(() => _active.Value.Map(static held => held.Value.Page))
                from changed in when(prior != page, (page.Match(
                    Some: next => Scopes.Replace(_active, Scopes.Acquired(
                        IO.lift(() => CancellationTokenSource.CreateLinkedTokenSource(Lifetime.Token)),
                        static source => IO.lift(source.Cancel).Ensuring(IO.lift(source.Dispose))).Map(source => (next, source.Token))).Map(unit),
                    None: () => Scopes.Clear(_active)) >> IO.lift(() => {
                        Drop(_pictures, key => key.Comparison.IsSome && key.Comparison != page);
                        Drop(_captures, key => key.Comparison.IsSome && key.Comparison != page);
                    })).Scoped(Some(Lifetime))).As()
                from freed in unless(view.Exists(static held => held.Loupe), IO.lift(() => Drop(_pictures, static key => key.Native))).As()
                select unit).Scoped(Some(Lifetime));

    internal IO<Workspace> Standing(Workspace workspace)
        => Displaying(workspace.Document) >> ((!workspace.Walking && !workspace.ShowsResults) ? IO.pure(workspace) :
            toSeq((workspace.ShowsResults ? workspace.Run.AvailablePrints : workspace.Run.Kept).Values).MapM(static kept =>
                KeptFrames.Metadata(kept, KeptSize.Picture).Map(held => held.Map(static metadata => metadata.Camera)
                        .Map(camera => (kept.Entry, (Source: kept, Camera: camera))))
                    | @catch(RhinoResults.NotCancelled,
                        static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<(Guid, (KeptGeneration Source, CameraView Camera))>.None)))
            .Map(found => workspace with { Picture = workspace.Picture with { Prints = toHashMap(found.Somes()) } }));

    internal HashMap<Guid, PictureDifference> Reaches(Guid source, long revision, EffectChain stack)
        => toHashMap(stack.Effects.Choose(effect => (effect.On
                ? Found(stack, effect.Id, source, revision)
                : stack.Applied(new EffectEdit.Replace(effect with { On = true })).ToOption().Bind(enabled => Found(enabled, effect.Id, source, revision)))
            .Map(reach => (effect.Id, reach))));

    private Option<PictureDifference> Found(EffectChain stack, Guid effect, Guid source, long revision)
        => _reaches.TryGet((source, revision, stack, effect), out PictureDifference? found) ? Some(found) : None;

    private static void Drop<TKey, T>(IScopedAsyncCache<TKey, T> cache, Func<TKey, bool> stale) where TKey : notnull where T : class, IDisposable
        => toSeq(cache.Keys).Filter(stale).Strict().Iter(key => ignore(cache.TryRemove(key)));

    public void Dispose()
        => ignore(when(Interlocked.Exchange(ref _disposed, 1) is 0,
            IO.lift(Lifetime.Source.Cancel).Ensuring(Scopes.Clear(_active))
                .Ensuring(IO.lift(() => ignore(_reading.Writer.TryComplete())))
                .Ensuring(IO.lift(() => ignore(_displaying.Writer.TryComplete())))
                .Ensuring(IO.lift(_pictures.Clear)).Ensuring(IO.lift(_kept.Clear)).Ensuring(IO.lift(_prints.Clear)).Ensuring(IO.lift(_captures.Clear))
                .Ensuring(IO.lift(_reaches.Clear)).Ensuring(_changes.Complete()).Ensuring(IO.lift(Lifetime.Dispose))).As().RunSafe());

    private IO<T> Used<T>(PictureKey key, Func<IO<Rendered>> create, Func<Rendered, IO<T>> read)
        => (from held in use(Lease(_pictures, key, create, key.Comparison))
            let picture = held.Value
            from first in IO.lift(picture.First)
            from trimmed in when(first, Trim(_pictures, picture.Texture)).As()
            from posted in picture.Reach.Filter(_ => first).Traverse(reach => key.Kind is PictureKind.Film { Analysis.IsNone: true } film
                ? IO.lift(() => ignore(_reaches.GetOrAdd((key.SourceId, key.SourceRevision, film.Stack, film.Effect), static (_, value) => value, reach)))
                    >> _changes.Post(unit)
                : unitIO).As()
            from result in read(picture)
            select result).Bracket();

    private static IO<Unit> Trim<TKey, T>(IScopedAsyncCache<TKey, T> cache, TextureLease texture) where TKey : notnull where T : class, IDisposable {
        IMTLDevice device = texture.Texture.Device;
        nuint allocated = device.CurrentAllocatedSize;
        ulong budget = device.RecommendedMaxWorkingSetSize;
        int count = cache.Count;
        return count > 0 && allocated > budget && budget is > 0 && texture.Texture.AllocatedSize is > 0 and var bytes
            && cache.Policy.Eviction is { HasValue: true, Value: { } eviction }
            ? IO.lift(() => eviction.Trim(int.Min(count, int.CreateSaturating((allocated - budget - 1) / bytes + 1))))
            : IO.pure(unit);
    }

    private IO<Lifetime<T>> Lease<TKey, T>(IScopedAsyncCache<TKey, T> cache, TKey key, Func<IO<T>> create, Option<ComparisonPage> page = default) where TKey : notnull where T : class, IDisposable
        => IO.liftVAsync(async caller => {
            Option<Owned<(ComparisonPage Page, CancellationToken Token)>> owner = page.Bind(requested => _active.Value.Filter(held => held.Value.Page == requested));
            CancellationToken ended = page.IsNone ? Lifetime.Token : owner.Map(static held => held.Value.Token).IfNone(static () => new CancellationToken(canceled: true));
            CancellationToken wanted = Joined((cache, key), ended);
            bool made = false;
            try {
                return await HeldAsync().ConfigureAwait(false);
            } finally {
                Left((cache, key));
            }

            async Task<Lifetime<T>> HeldAsync() {
                caller.Token.ThrowIfCancellationRequested();
                Ready();
                TaskCompletionSource<Lifetime<T>> result = new(TaskCreationOptions.RunContinuationsAsynchronously);
                await using ConfiguredAsyncDisposable cancelled = caller.Token.Register(() => result.TrySetCanceled(caller.Token)).ConfigureAwait(false);
                _ = LoadAsync();
                Lifetime<T> held;
                try {
                    held = await result.Task.ConfigureAwait(false);
                } catch (Exception left) when (!made && !caller.Token.IsCancellationRequested && !wanted.IsCancellationRequested && Error.New(left).IsCancellation) {
                    return await HeldAsync().ConfigureAwait(false);
                }

                try {
                    Ready();
                    return held;
                } catch {
                    held.Dispose();
                    _ = (Volatile.Read(ref _disposed) is not 0 || page.Exists(requested => !_active.Value.Exists(next => next.Value.Page == requested))) && cache.TryRemove(key);
                    throw;
                }

                async Task LoadAsync() {
                    try {
                        Lifetime<T> lease = await cache.ScopedGetOrAddAsync(key, MadeAsync).ConfigureAwait(false);
                        if (!result.TrySetResult(lease)) lease.Dispose();
                    } catch (Exception error) when (result.TrySetException(error) || result.Task.IsCanceled) {
                        _ = result.Task.IsCanceled && !Error.New(error).IsCancellation ? Session.Failed(error) : unit;
                    }
                }
            }

            async Task<Scoped<T>> MadeAsync(TKey _) {
                made = true;
                Ready();
                using EnvIO scope = EnvIO.New(token: wanted);
                T loaded = await create().RunAsync(scope).ConfigureAwait(false);
                try {
                    Ready();
                    return new Scoped<T>(loaded);
                } catch {
                    loaded.Dispose();
                    throw;
                }
            }

            void Ready() {
                ended.ThrowIfCancellationRequested();
                ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
                _ = guard<Error>(page.IsNone || _active.Value == owner, () => Errors.Cancelled).ToFin().ThrowIfFail();
            }
        });

    private CancellationToken Joined((object Cache, object Key) entry, CancellationToken ended) {
        lock (_gate) {
            if (!_wanted.TryGetValue(entry, out Demand? wanted)) _wanted.Add(entry, wanted = new(ended));
            ++wanted.Callers;
            return wanted.Token;
        }
    }

    private void Left((object Cache, object Key) entry) {
        Demand wanted;
        lock (_gate) {
            wanted = _wanted[entry];
            if (--wanted.Callers > 0) return;

            _ = _wanted.Remove(entry);
        }

        wanted.Dispose();
    }
}
