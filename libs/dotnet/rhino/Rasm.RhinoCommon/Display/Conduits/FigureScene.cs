using System.Collections.Generic;
using System.Drawing;
using BitFaster.Caching;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Conduits;

internal sealed class FigureScene : IDisposable {
    private readonly Lock _gate = new();
    private Frame? _frame;
    private bool _closed;

    private sealed record Frame(Scoped<EnvIO> Resources, BoundingBox Bounds,
        FrozenDictionary<DisplayImage, Image> Images, Func<DisplayPipeline, Fin<Unit>> Paint) {
        private readonly Lock _gate = new();
        private (Guid View, Rectangle Area, Error Failure)? _last;

        internal void Draw(DisplayPipeline pipeline) {
            Fin<Unit> result = Try.lift(() => Paint(pipeline)).Run();
            lock (_gate) {
                _last = result.Match<(Guid, Rectangle, Error)?>(
                    Succ: static _ => null,
                    Fail: error => {
                        RhinoViewport viewport = pipeline.Viewport;
                        (Guid, Rectangle, Error) next = (viewport.Id, viewport.Bounds, error);
                        return _last == next ? next : Session.Failed(error, nameof(Figure.Drawn)).Return(next);
                    });
            }
        }
    }

    private sealed class Image(EnvIO resources, Func<DisplayPipeline, Rectangle, Fin<Unit>> draw) : IDisposable {
        private int _references = 1;

        internal Func<DisplayPipeline, Rectangle, Fin<Unit>> Draw { get; } = draw;

        internal Image Retain() {
            Interlocked.Increment(ref _references);
            return this;
        }

        public void Dispose() {
            if (Interlocked.Decrement(ref _references) is 0)
                resources.Dispose();
        }
    }

    // --- [SCENES]

    internal BoundingBox Bounds => Volatile.Read(ref _frame)?.Bounds ?? BoundingBox.Empty;

    internal void Draw(DisplayPipeline pipeline) {
        (Frame? frame, Lifetime<EnvIO>? lifetime) = Read();
        using (lifetime)
            frame?.Draw(pipeline);
    }

    internal IO<Unit> Update(Seq<Figure> figures)
        => IO.lift(Read).Using(held => Prepare(figures, held.Frame), static held => IO.lift(() => held.Lifetime?.Dispose())).Uninterrupted.OnMainThread;

    private (Frame? Frame, Lifetime<EnvIO>? Lifetime) Read() {
        lock (_gate)
            return (_frame, _frame?.Resources.CreateLifetime());
    }

    private IO<Unit> Prepare(Seq<Figure> figures, Frame? prior) {
        Dictionary<DisplayImage, Image> images = new(ReferenceEqualityComparer.Instance);
        IO<Func<DisplayPipeline, Rectangle, Fin<Unit>>> Picture(DisplayImage source)
            => images.TryGetValue(source, out Image? ready) ? IO.pure(ready.Draw)
                : Scopes.Acquired(prior is not null && prior.Images.TryGetValue(source, out Image? kept)
                        ? IO.lift(kept.Retain)
                        : Retained(source.Loaded, static (draw, scope) => new Image(scope, draw)))
                    .Map(image => {
                        images.Add(source, image);
                        return image.Draw;
                    });

        return Retained(new FigureDrawing(Picture).Compile(figures), (draw, resources) =>
                new Frame(new Scoped<EnvIO>(resources), Figure.Joined(figures, Transform.Identity), images.ToFrozenDictionary<DisplayImage, Image>(ReferenceEqualityComparer.Instance), draw))
            .Bind(next => IO.lift(() => {
                Frame? retired;
                lock (_gate)
                    retired = _closed || !ReferenceEquals(prior, _frame) ? next : Interlocked.Exchange(ref _frame, next);
                retired?.Resources.Dispose();
            }));
    }

    private static IO<TOut> Retained<T, TOut>(IO<T> acquire, Func<T, EnvIO, TOut> retain)
        => IO.lift(static () => EnvIO.New(token: CancellationToken.None))
            .Transferring(scope => acquire.Scoped(Some(scope)).Map(value => retain(value, scope)), static scope => IO.lift(scope.Dispose));

    public void Dispose() {
        Frame? retired;
        lock (_gate) {
            _closed = true;
            retired = Interlocked.Exchange(ref _frame, null);
        }
        retired?.Resources.Dispose();
    }
}
