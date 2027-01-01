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
    private sealed class Demand(CancellationToken ended) : Lazy<CancellationTokenSource>(() => CancellationTokenSource.CreateLinkedTokenSource(ended)), IDisposable {
        public void Dispose() {
            if (IsValueCreated)
                using (Value) Value.Cancel();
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

    private static readonly ConditionalWeakTable<RhinoDoc, Lazy<PictureCache>> s_documents = [];

    private readonly IScopedAsyncCache<PictureKey, Rendered> _pictures = Cached<PictureKey, Rendered>(Capacity);
    private readonly IScopedAsyncCache<CaptureKey, TextureLease> _captures = Cached<CaptureKey, TextureLease>(Capacity);
    private readonly IScopedAsyncCache<KeptGeneration, GradedFrame> _kept = Cached<KeptGeneration, GradedFrame>(24);
    private readonly IScopedAsyncCache<KeptGeneration, GradedFrame> _prints = Cached<KeptGeneration, GradedFrame>(OutputProof.Comparison.Most);
    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly Ref<(EffectChain Stored, EffectChain Drawn)> _grades = Ref((EffectChain.Empty, EffectChain.Empty));

    private readonly ICache<(Guid Source, long Revision, EffectChain Stack, Guid Effect), PictureDifference> _reaches =
        new ConcurrentLruBuilder<(Guid, long, EffectChain, Guid), PictureDifference>().WithCapacity(Capacity).Build();

    private readonly Ref<Option<Owned<ComparisonPage>>> _active = Ref(Option<Owned<ComparisonPage>>.None);

    private readonly Atom<Option<(DocumentStamp Scene, CameraView Camera)>> _compared = Atom(Option<(DocumentStamp Scene, CameraView Camera)>.None);
    private readonly Channel<Unit> _displaying = Channel.CreateBounded<Unit>(1);
    private readonly SingletonCache<(object Cache, object Key, CancellationToken Ended), Demand> _wanted = new();
    private int _disposed;

    internal EnvIO Lifetime { get; } = EnvIO.New(token: Session.Current.Map(static session => session.Scope.Token).IfFail(CancellationToken.None));

    public static PictureCache Of(RhinoDoc doc) => s_documents.GetOrCreateValue(doc).Value;

    public Source<Unit> Changed => _changes.Source;
    internal IO<Unit> Arrived => _changes.Post(unit);

    internal IO<EffectChain> Shown(EffectChain stored) => atomicIO(() => _grades.Swap(held => held.Stored == stored ? held : (stored, stored)).Drawn);

    internal IO<Unit> Drew(EffectChain stack)
        => _grades.Exchange(held => (held.Stored, stack)).Bind(prior => when(prior.Drawn != stack, Arrived).As()).Uninterrupted;

    // --- [ENTRIES]

    public IO<TextureLease> GetOrRender(PictureKey key, Func<IO<TextureLease>> render)
        => Used(key, () => render().Map(static texture => new Rendered(texture, None)),
            static picture => IO.lift(() => picture.Texture.Retain().ToFin(Errors.Cancelled)));

    internal IO<TextureLease> GetOrCapture(CaptureKey key, Func<IO<TextureLease>> capture)
        => Using(_captures, key, () => (
                from wanted in IO.lift(() => guard<Error>(key.Comparison.IsNone || _compared.Value.ForAll(now => now.Scene == key.Scene && key.Capture.Cameras.ForAll(camera => Stands(now.Camera, camera))),
                    () => Errors.Cancelled).ToFin())
                from texture in use(capture())
                from dropped in IO.lift(() => Drop(_captures, old => old.Comparison == key.Comparison && old.Capture.Mode == key.Capture.Mode
                    && (old.Scene != key.Scene || (key.Comparison.IsSome && !old.Capture.Cameras.Zip(key.Capture.Cameras).ForAll(static pair => Stands(pair.First, pair.Second)))
                        || old.Appearance.Exists(stale => key.Appearance.Exists(stale.Precedes)))))
                from trimmed in Trim(_captures, texture)
                select texture).BracketFail().Uninterrupted.OnMainThread,
            static texture => IO.lift(() => texture.Retain().ToFin(Errors.Cancelled)), key.Comparison);

    internal IO<T> Film<T>(PictureKey key, Func<IO<(TextureLease Texture, PictureDifference Reach)>> render, Func<TextureLease, PictureDifference, IO<T>> read)
        => Used(key, () => render().Map(static made => new Rendered(made.Texture, Some(made.Reach))),
            picture => IO.lift(picture.Reach.ToFin(Fault.Of(RhinoReason.Missing, key))).Bind(reach => read(picture.Texture, reach)));

    internal IO<T> Kept<T>(RhinoDoc doc, KeptGeneration kept, KeptSize size, Func<GradedFrame, IO<T>> read)
        => Using(size.Map(picture: _kept, print: _prints), kept, () => KeptFrames.Find(doc, kept, size)
            .Bind(frame => IO.lift(frame.ToFin(Fault.Of(FinishingReason.Missing, kept)))), read);

    internal HashMap<Guid, PictureDifference> Reaches(Guid source, long revision, EffectChain stack)
        => toHashMap(stack.Effects.Choose(effect => (effect.On
                ? Found(stack, effect.Id, source, revision)
                : stack.Applied(new EffectEdit.Replace(effect with { On = true })).ToOption().Bind(enabled => Found(enabled, effect.Id, source, revision)))
            .Map(reach => (effect.Id, reach))));

    private static IScopedAsyncCache<TKey, T> Cached<TKey, T>(int capacity) where TKey : notnull where T : class, IDisposable
        => new ConcurrentLruBuilder<TKey, T>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private static bool Stands(CameraView left, CameraView right) => (left.Frame, left.Target, left.Lens) == (right.Frame, right.Target, right.Lens);

    private Option<PictureDifference> Found(EffectChain stack, Guid effect, Guid source, long revision)
        => _reaches.TryGet((source, revision, stack, effect), out PictureDifference? found) ? Some(found) : None;

    private static void Drop<TKey, T>(IScopedAsyncCache<TKey, T> cache, Func<TKey, bool> stale) where TKey : notnull where T : class, IDisposable
        => toSeq(cache.Keys).Filter(stale).Strict().Iter(key => ignore(cache.TryRemove(key)));

    private IO<T> Used<T>(PictureKey key, Func<IO<Rendered>> create, Func<Rendered, IO<T>> read) {
        return Using(_pictures, key, create, picture => IO.lift(picture.First)
            .Bind(first => first ? Published(picture) : unitIO).Uninterrupted.Bind(_ => read(picture)), key.Comparison);

        IO<Unit> Published(Rendered picture)
            => from dropped in when(key.Native, IO.lift(() => Drop(_pictures, old => old.Native &&
                   (old.SourceId, old.SourceRevision, old.Kind) != (key.SourceId, key.SourceRevision, key.Kind)))).As()
               from trimmed in Trim(_pictures, picture.Texture)
               from posted in picture.Reach.Traverse(reach => key.Kind is PictureKind.Film { Analysis.IsNone: true } film
                   ? IO.lift(() => ignore(_reaches.GetOrAdd((key.SourceId, key.SourceRevision, film.Stack, film.Effect), static (_, value) => value, reach))) >> Arrived
                   : unitIO).As()
               select unit;
    }

    private static IO<Unit> Trim<TKey, T>(IScopedAsyncCache<TKey, T> cache, TextureLease texture) where TKey : notnull where T : class, IDisposable {
        IMTLDevice device = texture.Texture.Device;
        nuint allocated = device.CurrentAllocatedSize;
        return device.RecommendedMaxWorkingSetSize is > 0 and var budget && allocated > budget
            && cache.Count is > 0 and var count && texture.Texture.AllocatedSize is > 0 and var bytes
            && cache.Policy.Eviction is { HasValue: true, Value: { } eviction }
            ? IO.lift(() => eviction.Trim(int.Min(count, int.CreateSaturating((allocated - budget - 1) / bytes + 1))))
            : unitIO;
    }

    // --- [LIFECYCLE]

    internal static IO<Unit> Closing => Scopes.Released(static () => {
        toSeq(s_documents).Iter(static row => Close(row.Value));
        s_documents.Clear();
    }) >> DocumentEvents.Closing.WithHeadless().Marks().Within(static serial => IO.lift(() =>
        toSeq(s_documents).Filter(row => row.Key.RuntimeSerialNumber == serial).Iter(static row => Close(row.Value))));

    private static void Close(Lazy<PictureCache> cache) {
        if (cache.IsValueCreated) cache.Value.Dispose();
    }

    internal IO<Unit> Follow(Option<(DocumentStamp Scene, CameraView Camera)> compared) => _compared.SwapIO(_ => compared).Map(unit);

    internal IO<Workspace> Standing(Workspace workspace)
        => Displaying(workspace.Document) >> ((!workspace.Walking && !workspace.ShowsResults) ? IO.pure(workspace) :
            toSeq((workspace.ShowsResults ? workspace.Run.AvailablePrints : workspace.Run.Kept).Values).MapM(static kept =>
                KeptFrames.Metadata(kept, KeptSize.Picture).Map(held => held.Map(static metadata => metadata.Camera)
                        .Map(camera => (kept.Entry, (Source: kept, Camera: camera))))
                    | @catch(RhinoResults.NotCancelled,
                        static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<(Guid, (KeptGeneration Source, CameraView Camera))>.None)))
            .Map(found => workspace with { Picture = workspace.Picture with { Prints = toHashMap(found.Somes()) } }));

    private IO<Unit> Displaying(RhinoDoc doc)
        => Scopes.Serialized(_displaying,
               (from shown in Workspace.ViewOf(doc).Read
                let view = shown.Head
                let page = view.Bind(static held => held.ViewportComparison.Bind(static mode => mode.Comparison)
                    || held.Held<PictureTool.Strip>().Map(static strip => strip.Bands.Comparison))
                from prior in IO.lift(() => _active.Value.Map(static held => held.Value))
                from changed in when(prior != page, (page.Match(
                    Some: next => Scopes.Replace(_active, IO.pure(next)).Map(unit),
                    None: () => Scopes.Clear(_active)) >> IO.lift(() => {
                        Drop(_pictures, key => key.Comparison.IsSome && key.Comparison != page);
                        Drop(_captures, key => key.Comparison.IsSome && key.Comparison != page);
                    })).Scoped(Some(Lifetime))).As()
                from freed in unless(view.Exists(static held => held.Loupe), IO.lift(() => Drop(_pictures, static key => key.Native))).As()
                select unit).Bracket()).Scoped(Some(Lifetime));

    private IO<TResult> Using<TKey, T, TResult>(IScopedAsyncCache<TKey, T> cache, TKey key, Func<IO<T>> create, Func<T, IO<TResult>> read,
        Option<ComparisonPage> page = default) where TKey : notnull where T : class, IDisposable
        => IO.liftVAsync(async caller => {
            Option<Owned<ComparisonPage>> owner = page.Bind(requested => _active.Value.Filter(held => held.Value == requested));
            CancellationToken ended = page.IsNone ? Lifetime.Token : owner.Map(static held => held.Scope.Token).IfNone(static () => new CancellationToken(canceled: true));
            if (cache.ScopedTryGet(key, out Lifetime<T>? cached)) return Received(cached, ended);
            using Lifetime<Demand> demand = _wanted.Acquire((cache, key, ended), static entry => new Demand(entry.Ended));
            CancellationToken wanted = demand.Value.Value.Token;
            bool made = false;
            return await HeldAsync().ConfigureAwait(false);

            async Task<Lifetime<T>> HeldAsync() {
                caller.Token.ThrowIfCancellationRequested();
                Ready(wanted);
                TaskCompletionSource<Lifetime<T>> result = new(TaskCreationOptions.RunContinuationsAsynchronously);
                await using ConfiguredAsyncDisposable cancelled = caller.Token.Register(() => result.TrySetCanceled(caller.Token)).ConfigureAwait(false);
                _ = LoadAsync();
                Lifetime<T> held;
                try {
                    held = await result.Task.ConfigureAwait(false);
                } catch (Exception left) when (!made && !caller.Token.IsCancellationRequested && !wanted.IsCancellationRequested && Error.New(left).IsCancellation) {
                    return await HeldAsync().ConfigureAwait(false);
                }

                return Received(held, wanted);

                async Task LoadAsync() {
                    try {
                        Lifetime<T> lease = await cache.ScopedGetOrAddAsync(key, MadeAsync).ConfigureAwait(false);
                        if (!result.TrySetResult(lease)) lease.Dispose();
                    } catch (Exception error) when (result.TrySetException(error) || result.Task.IsCanceled) {
                        _ = result.Task.IsCanceled && !Error.New(error).IsCancellation ? Session.Failed(error) : unit;
                    }
                }
            }

            Lifetime<T> Received(Lifetime<T> held, CancellationToken token) {
                try {
                    caller.Token.ThrowIfCancellationRequested();
                    Ready(token);
                    return held;
                } catch {
                    held.Dispose();
                    _ = (Volatile.Read(ref _disposed) is not 0 || page.Exists(requested => !_active.Value.Exists(next => next.Value == requested))) && cache.TryRemove(key);
                    throw;
                }
            }

            async Task<Scoped<T>> MadeAsync(TKey _) {
                made = true;
                Ready(wanted);
                using EnvIO scope = EnvIO.New(token: wanted);
                T loaded = await create().RunAsync(scope).ConfigureAwait(false);
                try {
                    Ready(wanted);
                    return new Scoped<T>(loaded);
                } catch {
                    loaded.Dispose();
                    throw;
                }
            }

            void Ready(CancellationToken token) {
                token.ThrowIfCancellationRequested();
                ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
                _ = guard<Error>(page.IsNone || _active.Value == owner, () => Errors.Cancelled).ToFin().ThrowIfFail();
            }
        }).Using(held => read(held.Value), static held => IO.lift(held.Dispose));

    // --- [CLEANUP]

    public void Dispose()
        => ignore(when(Interlocked.Exchange(ref _disposed, 1) is 0, Seq(
            IO.lift(Lifetime.Source.Cancel), Scopes.Clear(_active), IO.lift(() => ignore(_displaying.Writer.TryComplete())),
            IO.lift(_pictures.Clear), IO.lift(_kept.Clear), IO.lift(_prints.Clear), IO.lift(_captures.Clear), IO.lift(_reaches.Clear),
            _changes.Complete(), IO.lift(Lifetime.Dispose)).RunEvery()).As().RunSafe().IfFail(static error => Session.Failed(error)));
}
