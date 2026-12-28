using System.Collections.Generic;
using System.Drawing;
using BitFaster.Caching;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FigureScene : IDisposable {
    private sealed class Frame(Scoped<EnvIO> resources, Seq<Figure> figures,
        FrozenDictionary<DisplayImage, Image> images, FrozenDictionary<FigureStage, Painting> stages) {
        private readonly BoundingBox _still = Figure.Joined(figures.Filter(static figure => !figure.ReadsBounds), Transform.Identity);
        private readonly Seq<Figure> _moving = figures.Filter(static figure => figure.ReadsBounds).Strict();

        internal Scoped<EnvIO> Resources { get; } = resources;
        internal BoundingBox Bounds => BoundingBox.Union(_still, Figure.Joined(_moving, Transform.Identity));
        internal FrozenDictionary<DisplayImage, Image> Images { get; } = images;
        internal FrozenDictionary<FigureStage, Painting> Stages { get; } = stages;
    }

    private sealed class Painting(Func<DisplayPipeline, Fin<Unit>> paint) {
        private readonly Lock _gate = new();
        private (Guid View, Rectangle Area, Error Failure)? _last;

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

    private readonly Lock _gate = new();
    private Frame? _frame;
    private bool _closed;

    internal static IO<FigureScene> Open(Seq<Figure> figures)
        => from scene in Scopes.Acquired(IO.lift(static () => new FigureScene()), static held => IO.lift(held.Dispose).OnMainThread)
           from prepared in scene.Update(figures)
           select scene;

    internal BoundingBox Bounds => Volatile.Read(ref _frame)?.Bounds ?? BoundingBox.Empty;

    internal bool Draws => Volatile.Read(ref _frame) is { Stages.Count: > 0 };

    internal void Draw(DisplayPipeline pipeline, params ReadOnlySpan<FigureStage> stages) {
        (Frame? frame, Lifetime<EnvIO>? lifetime) = Read();
        using (lifetime)
            foreach (FigureStage stage in stages)
                frame?.Stages.GetValueOrDefault(stage)?.Draw(pipeline);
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
            Figure.Held held => Pictures(held.Figures),
            _ => Seq<DisplayImage>(),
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
                let drawing = new FigureDrawing(source => IO.pure(images[source].Draw))
                from stages in toSeq(figures.Bind(static figure => figure.Staged(FigureStage.AfterObjects)).GroupBy(static row => row.Stage))
                    .MapM(stage => drawing.Compile(toSeq(stage).Map(static row => row.Figure).Strict()).Map(paint => (stage.Key, Painting: new Painting(paint))))
                select (Images: images, Stages: stages.ToFrozenDictionary(static row => row.Key, static row => row.Painting)),
                (scene, resources) => new Frame(new Scoped<EnvIO>(resources), figures, scene.Images, scene.Stages))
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
