using System.Collections.Generic;
using System.Drawing;
using BitFaster.Caching;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FigureScene : IDisposable {
    private readonly Lock _gate = new();
    private Frame? _frame;
    private bool _closed;

    private sealed class Frame(Scoped<EnvIO> resources, BoundingBox bounds,
        FrozenDictionary<DisplayImage, Image> images, Func<DisplayPipeline, Fin<Unit>> paint) {
        private readonly Lock _gate = new();
        private (Guid View, Rectangle Area, Error Failure)? _last;

        internal Scoped<EnvIO> Resources { get; } = resources;
        internal BoundingBox Bounds { get; } = bounds;
        internal FrozenDictionary<DisplayImage, Image> Images { get; } = images;

        internal void Draw(DisplayPipeline pipeline) {
            (Guid, Rectangle, Error)? next = Try.lift(() => paint(pipeline)).Run().Match<(Guid, Rectangle, Error)?>(
                Succ: static _ => null,
                Fail: error => pipeline.Viewport is { } view ? (view.Id, view.Bounds, error) : (Guid.Empty, Rectangle.Empty, error));
            lock (_gate) {
                if (_last == next)
                    return;
                _last = next;
            }

            if (next is { } failure)
                _ = Session.Failed(failure.Item3, nameof(Figure.Drawn));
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
        static Seq<DisplayImage> Pictures(Seq<Figure> nodes) => nodes.Bind(static node => node switch {
            Figure.Picture picture => Seq(picture.Image),
            Figure.Placed placed => Pictures(placed.Figures),
            Figure.Held held => Pictures(held.Figures),
            Figure.Shaded or Figure.Wires or Figure.Points or Figure.Arrows or Figure.Annotation or Figure.Words or Figure.Dot or Figure.Panel
                or Figure.Sprites or Figure.Object or Figure.Block or Figure.Analyzed or Figure.Field or Figure.Outlined or Figure.Directions or Figure.Custom => Seq<DisplayImage>(),
        });
        IEqualityComparer<DisplayImage> identity = ReferenceEqualityComparer.Instance;
        IO<(DisplayImage Source, Image Image)> PrepareImage(DisplayImage source)
            => Scopes.Acquired(prior is not null && prior.Images.TryGetValue(source, out Image? kept)
                    ? IO.lift(kept.Retain)
                    : Retained(source.Loaded, static (draw, scope) => new Image(scope, draw)))
                .Map(image => (source, image));

        return Retained(
                from loaded in toSeq(Pictures(figures).AsEnumerable().Distinct(identity)).MapM(PrepareImage)
                let images = loaded.ToFrozenDictionary(static row => row.Source, static row => row.Image, identity)
                from draw in new FigureDrawing(source => IO.pure(images[source].Draw)).Compile(figures)
                select (Images: images, Draw: draw),
                (scene, resources) => new Frame(new Scoped<EnvIO>(resources), Figure.Joined(figures, Transform.Identity), scene.Images, scene.Draw))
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
            retired = Interlocked.Exchange(ref _frame, value: null);
        }

        retired?.Resources.Dispose();
    }
}
