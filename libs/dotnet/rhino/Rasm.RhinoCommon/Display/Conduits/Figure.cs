using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.Presentation.Media;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public closed record TextSpot {
    public sealed record Screen(Point2d At, float Height) : TextSpot;
    public sealed record World(Point3d At, float Height) : TextSpot;
    public sealed record Lying(Plane Plane, double Height) : TextSpot;
}

public closed record ArrowHead {
    public sealed record Pixels(double Size) : ArrowHead;
    public sealed record OfLength(double Share) : ArrowHead;

    internal (double Screen, double Relative) Sizes
        => this switch {
            Pixels { Size: var size } => (size, 0d),
            OfLength { Share: var share } => (0d, share),
        };
}

public closed record Finish {
    public sealed record Material(DisplayMaterial Value) : Finish {
        public Option<Seq<int>> Faces { get; init; }
    }
    public sealed record Pattern(GrasshopperDisplayMaterial Value) : Finish;
    public sealed record Contours(Color Color, IsoDrawEffect Effect) : Finish;
    public sealed record Gradient(ColorGradient Value) : Finish {
        public Option<DisplayPen> Boundary { get; init; }
        public Color Background { get; init; }
    }
    public sealed record VertexColors : Finish;
}

public closed record ObjectOutline {
    public sealed record Silhouette(float Thickness = -1f, uint Pattern = uint.MaxValue) : ObjectOutline;
    public sealed record Technical(float Border, float Contour, float Crease) : ObjectOutline;

    internal (rhino_preview_kind Kind, rhino_preview_data Data) Row
        => this switch {
            Silhouette { Thickness: var thickness, Pattern: var pattern } => (rhino_preview_kind.silhouette,
                new() { silhouette = new() { thickness = thickness, pattern = pattern } }),
            Technical { Border: var border, Contour: var silhouette, Crease: var crease } => (rhino_preview_kind.technical_wires,
                new() { technical_wires = new() { border = border, silhouette = silhouette, crease = crease } }),
        };
}

public closed record Figure {
    public sealed record Shaded(Seq<GeometryBase> Geometry, Finish Finish) : Figure;
    public sealed record Wires(Seq<GeometryBase> Geometry, DisplayPen Pen) : Figure {
        public Option<(DisplayPen Smooth, DisplayPen Crease, DisplayPen Nonmanifold)> Interior { get; init; }
        public int WireDensity { get; init; } = 1;
        public Option<ColorGradient> Gradient { get; init; }
    }
    public sealed record Points(Seq<Point3d> At, DisplayPointAttributes Mark) : Figure {
        public DisplayPointAttributes Overrides { get; init; } = new();
    }
    public sealed record Arrows(Seq<Line> Along, DisplayPen Pen, ArrowHead Head) : Figure;
    public sealed record Annotation(AnnotationBase Text, Color Color, Option<RhinoObject> Parent = default) : Figure;
    public sealed record Words(string Text, TextSpot At, Color Color) : Figure {
        public bool Strikethrough { get; init; }
        public bool Kerning { get; init; } = true;
        public string Face { get; init; } = "";
        public (bool Bold, bool Italic, bool Underlined) Style { get; init; }
        public (TextHorizontalAlignment Across, TextVerticalAlignment Down) Align { get; init; }
    }
    public sealed record Dot(TextDot Value, Color Fill, Color Text, Color Border) : Figure;
    public sealed record Panel(RectangleF Area, Corners Radius, Color Fill, float Border, Color Edge) : Figure;
    public sealed record Picture(DisplayImage Image, Func<DisplayPipeline, Rectangle> Destination) : Figure;
    public sealed record Sprites(DisplayBitmap Image, Seq<(Point3d At, Color Tint)> Places, float Size, bool InWorld) : Figure {
        public Vector3d Translation { get; init; }
    }
    public sealed record Object(RhinoObject Value) : Figure;
    public sealed record Block(InstanceDefinition Value, Option<DisplayMaterial> Material = default) : Figure;
    public sealed record Analyzed(Seq<GeometryBase> Geometry, SurfaceAnalysis Analysis, Color Color) : Figure {
        public Option<MeshingParameters> Meshing { get; init; }
    }
    public sealed record Field(AnalysisPrepared Prepared, AnalysisPalette Palette) : Figure {
        public Option<AnalysisMeshCache> Cache { get; init; }
    }
    public sealed record Outlined(RhinoObject Subject, ObjectOutline Outline, Color Color) : Figure;
    public sealed record Directions(SurfaceDirectionIndicators Value) : Figure;
    public sealed record Placed(Transform Motion, Seq<Figure> Figures) : Figure;
    public sealed record Held(Seq<DrawState> States, Seq<Figure> Figures) : Figure;
    public sealed record Custom(BoundingBox Area, Action<DisplayPipeline> Draw) : Figure;

    // --- [BOUNDS]

    public BoundingBox Bounds
        => this switch {
            Shaded { Geometry: var geometry } => Spanned(geometry),
            Wires { Geometry: var geometry } => Spanned(geometry),
            Analyzed { Geometry: var geometry } => Spanned(geometry),
            Field { Prepared: var prepared } => prepared.Bounds,
            Points { At: var at } => new BoundingBox(at),
            Arrows { Along: var along } => new BoundingBox(along.Bind(static line => Seq(line.From, line.To))),
            Annotation { Text: var text } => text.GetBoundingBox(accurate: false),
            Words { At: TextSpot.World { At: var at } } => new BoundingBox(at, at),
            Words { At: TextSpot.Lying { Plane.Origin: var origin } } => new BoundingBox(origin, origin),
            Words { At: TextSpot.Screen } => BoundingBox.Empty,
            Dot { Value: var dot } => dot.GetBoundingBox(accurate: false),
            Panel or Picture or Directions => BoundingBox.Empty,
            Sprites sprites => new BoundingBox(sprites.Places.Map(place => place.At + sprites.Translation)),
            Object { Value: var found } => found.Geometry.GetBoundingBox(accurate: false),
            Outlined { Subject: var found } => found.Geometry.GetBoundingBox(accurate: false),
            Block { Value: var block } => Spanned(toSeq(block.GetObjects()).Map(static member => member.Geometry)),
            Placed placed => Transformed(Joined(placed.Figures), placed.Motion),
            Held held => toSeq(held.States.OfType<DrawState.Model>()).FoldBack(Joined(held.Figures), static (box, model) => Transformed(box, model.Motion)),
            Custom { Area: var area } => area,
        };

    private static BoundingBox Transformed(BoundingBox box, Transform motion) => box.IsValid && box.Transform(motion) ? box : BoundingBox.Empty;

    private static BoundingBox Spanned(Seq<GeometryBase> geometry) => geometry.Fold(BoundingBox.Empty, static (box, piece) => BoundingBox.Union(box, piece.GetBoundingBox(accurate: false)));

    private static BoundingBox Joined(Seq<Figure> figures) => figures.Fold(BoundingBox.Empty, static (box, figure) => BoundingBox.Union(box, figure.Bounds));

    // --- [RESOURCES]

    public static IO<(Func<BoundingBox> Bounds, Action<DisplayPipeline> Draw)> Drawn(Atom<Seq<Figure>> shown)
        => Scopes.Owned(
            from scope in IO.env
            from refused in atomIO(HashMap<Guid, Rectangle>())
            from slot in Scopes.Acquired(IO.lift(static () => new SceneSlot()), static current => Synced(current, []))
            from synced in Synced(slot, shown.Value)
            from tracked in HostEvent.Of(shown).Within(figures => Synced(slot, figures).Scoped(Some(scope)))
            select (Bounds: fun(() => slot.Current.Bounds), Draw: act((DisplayPipeline pipeline) => {
                RhinoViewport view = pipeline.Viewport;
                (Guid viewport, Rectangle area) = (view.Id, view.Bounds);
                Fin<Unit> drawn = slot.Draw(pipeline);
                Fin<Unit> reported = drawn switch {
                    Fin<Unit>.Succ => Fin.Succ(refused.Swap(known => known.Remove(viewport))).Map(static _ => unit),
                    _ when refused.Value.Find(viewport) == Some(area) => unit,
                    _ => Fin.Succ(refused.Swap(known => known.AddOrUpdate(viewport, area))).Bind(_ => drawn),
                };
                _ = reported.IfFail(static error => Session.Failed(error, nameof(Drawn)));
            })))
            .Map(static owned => owned.Value);

    private sealed class RetainedImage(Owned<rhino_handle> owned) {
        private int _refs = 1;

        public rhino_handle Handle { get; } = owned.Value;

        public RetainedImage Retain() {
            Interlocked.Increment(ref _refs);
            return this;
        }

        public Option<IO<Unit>> Release() => Interlocked.Decrement(ref _refs) is 0 ? Some(owned.Release) : None;
    }

    private sealed class Scene(
        BoundingBox bounds,
        Func<DisplayPipeline, Fin<Unit>> draw,
        ImmutableDictionary<DisplayImage, RetainedImage> images,
        ImmutableArray<IDisposable> owned,
        ImmutableArray<RetainedImage> retained) {
        private readonly Lock _gate = new();
        private int _users = 1;
        private bool _retired;

        public Scene() : this(
            BoundingBox.Empty,
            static _ => unit,
            ImmutableDictionary.Create<DisplayImage, RetainedImage>(ReferenceEqualityComparer.Instance),
            [],
            []) { }

        public ImmutableDictionary<DisplayImage, RetainedImage> Images { get; } = images;
        public BoundingBox Bounds { get; } = bounds;
        public Func<DisplayPipeline, Fin<Unit>> Draw { get; } = draw;

        public bool TryEnter() {
            lock (_gate) {
                if (_retired || _users <= 0)
                    return false;
                _users++;
                return true;
            }
        }

        public void Exit() {
            bool dispose;
            lock (_gate) {
                _users--;
                dispose = _retired && _users is 0;
            }

            if (dispose) {
                Seq<IO<Unit>> releases = DisposeOwned();
                if (!releases.IsEmpty)
                    ignore(Session.StartAsync(Calls.Each(releases).Map(unit).OnMainThread, nameof(Scene)));
            }
        }

        public Seq<IO<Unit>> Retire() {
            bool dispose;
            lock (_gate) {
                if (_retired)
                    return [];
                _retired = true;
                _users--;
                dispose = _users is 0;
            }

            return dispose ? DisposeOwned() : [];
        }

        private Seq<IO<Unit>> DisposeOwned() {
            foreach (IDisposable item in owned)
                item.Dispose();
            return toSeq(retained).Choose(static image => image.Release()).Strict();
        }
    }

    private sealed class SceneSlot {
        private Scene _current = new();

        public Scene Current => Volatile.Read(ref _current);

        public Scene Swap(Scene next) => Interlocked.Exchange(ref _current, next);

        public Fin<Unit> Draw(DisplayPipeline pipeline) {
            while (true) {
                Scene active = Volatile.Read(ref _current);
                if (!active.TryEnter())
                    continue;
                try {
                    return Try.lift(Fin<Unit> () => active.Draw(pipeline)).Run();
                } finally {
                    active.Exit();
                }
            }
        }
    }

    private static IO<Unit> Synced(SceneSlot slot, Seq<Figure> figures)
        => (from held in IO.lift(() => slot.Current.Images)
            let wanted = figures.Bind(static figure => figure.Images).ToImmutableHashSet<DisplayImage>(ReferenceEqualityComparer.Instance)
            from added in toSeq(wanted.Where(image => !held.ContainsKey(image)))
                .MapM(static image => Scopes.Owned(image.Added).Map(handle => KeyValuePair.Create(image, new RetainedImage(handle))))
                .BracketFail()
            from next in IO.lift(() => {
                ImmutableDictionary<DisplayImage, RetainedImage>.Builder builder = ImmutableDictionary.CreateBuilder<DisplayImage, RetainedImage>(ReferenceEqualityComparer.Instance);
                foreach (DisplayImage image in wanted)
                    if (held.TryGetValue(image, out RetainedImage? existing))
                        builder[image] = existing.Retain();
                foreach (KeyValuePair<DisplayImage, RetainedImage> pair in added)
                    builder[pair.Key] = pair.Value;
                ImmutableDictionary<DisplayImage, RetainedImage> images = builder.ToImmutable();
                ImmutableArray<RetainedImage> retained = [.. images.Values];
                List<IDisposable> owned = [];
                bool committed = false;
                try {
                    Func<DisplayPipeline, Fin<Unit>> draw = Compiled(
                        figures,
                        image => images.TryGetValue(image, out RetainedImage? entry) ? entry.Handle : Fault.Of(RhinoReason.Unavailable, image.GetType()),
                        owned);
                    Scene built = new(Joined(figures), draw, images, [.. owned], retained);
                    committed = true;
                    return built;
                } finally {
                    if (!committed) {
                        foreach (IDisposable item in owned)
                            item.Dispose();
                        foreach (RetainedImage image in retained)
                            image.Release().Iter(static release => ignore(Session.StartAsync(release.OnMainThread, nameof(Scene))));
                    }
                }
            })
            from prior in IO.lift(() => slot.Swap(next))
            from released in IO.lift(prior.Retire).Bind(static releases => Calls.Each(releases))
            select unit).OnMainThread.Uninterrupted;

    private Seq<DisplayImage> Images
        => this switch {
            Picture { Image: var image } => [image],
            Placed { Figures: var figures } => figures.Bind(static figure => figure.Images),
            Held { Figures: var figures } => figures.Bind(static figure => figure.Images),
            Shaded or Wires or Points or Arrows or Annotation or Words or Dot or Panel or Sprites or Object or Block or Analyzed or Field or Outlined or Directions or Custom => [],
        };

    // --- [DRAWING]

    private static Func<DisplayPipeline, Fin<Unit>> Compiled(Seq<Figure> figures, Func<DisplayImage, Fin<rhino_handle>> handle, ICollection<IDisposable> owned) {
        Func<DisplayPipeline, Fin<Unit>>[] draws = [.. figures.Map(figure => figure.Compile(handle, owned))];
        return draws.Length is 0
            ? static _ => unit
            : pipeline => RunAll(draws, pipeline);
    }

    private static Func<DisplayPipeline, Fin<Unit>> CompilePieces(Seq<GeometryBase> geometry, Func<GeometryBase, Func<DisplayPipeline, Fin<Unit>>> compile) {
        if (geometry.IsEmpty)
            return static _ => unit;
        Func<DisplayPipeline, Fin<Unit>>[] draws = [.. geometry.Map(compile)];
        return pipeline => RunAll(draws, pipeline);
    }

    private static Fin<Unit> RunAll(Func<DisplayPipeline, Fin<Unit>>[] draws, DisplayPipeline pipeline) {
        for (int index = 0; index < draws.Length; index++) {
            Fin<Unit> step = draws[index](pipeline);
            if (step.IsFail)
                return step;
        }

        return unit;
    }

    private Func<DisplayPipeline, Fin<Unit>> Compile(Func<DisplayImage, Fin<rhino_handle>> handle, ICollection<IDisposable> owned) {
        static Func<DisplayPipeline, Fin<Unit>> CompiledGradientHatch(Hatch hatch, ColorGradient gradient, Option<DisplayPen> boundary, Color background) {
            ColorStop[] stops = gradient.GetColorStops();
            Point3d start = gradient.StartPoint;
            Point3d end = gradient.EndPoint;
            bool linear = Linear(gradient);
            float repeat = (float)gradient.Repeat;
            return boundary.Match<Func<DisplayPipeline, Fin<Unit>>>(
                Some: pen => pipeline => Drew(() => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, pen, background)),
                None: () => pipeline => Drew(() => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, 0f, Color.Empty)));
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledGradientMesh(Mesh mesh, ColorGradient gradient) {
            ColorStop[] stops = gradient.GetColorStops();
            Point3d start = gradient.StartPoint;
            Point3d end = gradient.EndPoint;
            bool linear = Linear(gradient);
            float repeat = (float)gradient.Repeat;
            return pipeline => Drew(() => pipeline.DrawGradientMesh(mesh, stops, start, end, linear, repeat));
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledPanel(RectangleF area, Corners radius, Color fill, float border, Color edge) {
            PointF center = new(area.X + area.Width / 2f, area.Y + area.Height / 2f);
            return pipeline => Drew(() => pipeline.DrawRoundedRectangle(
                center, area.Width, area.Height, radius.TopLeft, radius.TopRight, radius.BottomRight, radius.BottomLeft, edge, border, fill));
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledOutlined(RhinoObject found, (rhino_preview_kind Kind, rhino_preview_data Data) preview, Color color) {
            rhino_object owner = new() { document = Conversions.Unset(Conversions.Serial(found.Document)), id = found.Id };
            return pipeline => Previewed(pipeline, None, None, owner, color, preview);
        }

        static Func<DisplayPipeline, Fin<Unit>> ShadedPiece(GeometryBase piece, Finish finish, ICollection<IDisposable> resources)
            => (piece, finish) switch {
                (Mesh mesh, Finish.Material material) => material.Faces.Match<Func<DisplayPipeline, Fin<Unit>>>(
                    Some: indices => indices.Traverse(index => Conversions.Within(index, mesh.Faces.Count)).As().Match<Func<DisplayPipeline, Fin<Unit>>>(
                        Succ: _ => {
                            int[] faces = [.. indices];
                            return faces.Length is 0 ? static _ => unit : pipeline => Drew(() => pipeline.DrawMeshShaded(mesh, material.Value, faces));
                        },
                        Fail: error => _ => error),
                    None: () => pipeline => Drew(() => pipeline.DrawMeshShaded(mesh, material.Value))),
                (_, Finish.Material { Faces.IsSome: true }) => _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                (Brep brep, Finish.Material { Value: var material }) => pipeline => Drew(() => pipeline.DrawBrepShaded(brep, material)),
                (SubD subd, Finish.Material { Value: var material }) => pipeline => Drew(() => pipeline.DrawSubDShaded(subd, material)),
                (Surface, Finish.Material { Value: var material }) => Optional(Brep.TryConvertBrep(piece)).Match<Func<DisplayPipeline, Fin<Unit>>>(
                    Some: converted => {
                        resources.Add(converted);
                        return pipeline => Drew(() => pipeline.DrawBrepShaded(converted, material));
                    },
                    None: () => _ => Fault.Of(RhinoReason.Declined, piece.GetType())),
                (Hatch hatch, Finish.Material { Value.Diffuse: var diffuse }) => pipeline => Drew(() => pipeline.DrawHatch(hatch, diffuse, diffuse)),
                (Hatch hatch, Finish.Gradient { Value: var gradient } fill) => CompiledGradientHatch(hatch, gradient, fill.Boundary, fill.Background),
                (Mesh mesh, Finish.Gradient { Value: var gradient }) => CompiledGradientMesh(mesh, gradient),
                (Mesh mesh, Finish.Pattern { Value: var material }) => pipeline => Drew(() => pipeline.DrawMeshShaded(mesh, material)),
                (Mesh mesh, Finish.Contours { Color: var color, Effect: var effect }) =>
                    Fault.Unless(effect.UsedBandColorCount is >= 0 and <= SurfaceAnalysis.MaximumIsoBandColors, RhinoReason.OutOfRange, effect.UsedBandColorCount)
                        .Match<Func<DisplayPipeline, Fin<Unit>>>(
                            Succ: _ => pipeline => Drew(() => pipeline.DrawMeshShaded(mesh, color, effect)),
                            Fail: error => _ => error),
                (Mesh mesh, Finish.VertexColors) => pipeline => Drew(() => pipeline.DrawMeshFalseColors(mesh)),
                (_, Finish.Material or Finish.Pattern or Finish.Contours or Finish.Gradient or Finish.VertexColors)
                    => _ => Fault.Of(RhinoReason.Unsupported, (Geometry: piece.GetType(), Finish: finish.GetType())),
            };

        static Func<DisplayPipeline, Fin<Unit>> WirePiece(GeometryBase piece, Wires wires) {
            DisplayPen pen = wires.Pen;
            int meshThickness = (int)MathF.Round(pen.Thickness, MidpointRounding.ToEven);
            return piece switch {
                Curve curve => pipeline => Drew(() => pipeline.DrawCurve(curve, pen)),
                Brep brep => pipeline => Drew(() => pipeline.DrawBrepWires(brep, pen.Color, wires.WireDensity)),
                Extrusion extrusion => pipeline => Drew(() => pipeline.DrawExtrusionWires(extrusion, pen.Color, wires.WireDensity)),
                ClippingPlaneSurface clipping => pipeline => Drew(() => pipeline.DrawClippingPlaneWires(clipping, pen.Color)),
                Surface surface => pipeline => Drew(() => pipeline.DrawSurface(surface, pen.Color, wires.WireDensity)),
                Mesh mesh => pipeline => Drew(() => pipeline.DrawMeshWires(mesh, pen.Color, meshThickness)),
                SubD subd => wires.Interior.Match<Func<DisplayPipeline, Fin<Unit>>>(
                    Some: pens => pipeline => Drew(() => pipeline.DrawSubDWires(subd, pen, pens.Smooth, pens.Crease, pens.Nonmanifold)),
                    None: () => pipeline => Drew(() => pipeline.DrawSubDWires(subd, pen.Color, pen.Thickness))),
                PointCloud cloud => pipeline => Drew(() => pipeline.DrawPointCloud(cloud, pen.Thickness, pen.Color)),
                Hatch hatch => pipeline => Drew(() => pipeline.DrawHatch(hatch, pen.Color, pen, Color.Empty)),
                Light light => pipeline => Drew(() => pipeline.DrawLight(light, pen.Color)),
                Rhino.Geometry.Point point => pipeline => Drew(() => pipeline.DrawPoint(point.Location, pen.Color)),
                _ => _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
            };
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledWires(Wires wires)
            => wires.Geometry.IsEmpty
                ? static _ => unit
                : wires.Gradient.Match(
                    Some: gradient => wires.Geometry
                        .Traverse(static piece => piece switch {
                            LineCurve line => Fin.Succ(line.Line),
                            _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                        })
                        .As()
                        .Match<Func<DisplayPipeline, Fin<Unit>>>(
                            Succ: lines => {
                                Line[] baked = [.. lines];
                                ColorStop[] stops = gradient.GetColorStops();
                                Point3d start = gradient.StartPoint;
                                Point3d end = gradient.EndPoint;
                                bool linear = Linear(gradient);
                                float repeat = (float)gradient.Repeat;
                                float thickness = wires.Pen.Thickness;
                                return pipeline => Drew(() => pipeline.DrawGradientLines(baked, thickness, stops, start, end, linear, repeat));
                            },
                            Fail: error => _ => error),
                    None: () => CompilePieces(wires.Geometry, piece => WirePiece(piece, wires)));

        static Func<DisplayPipeline, Fin<Unit>> CompiledPoints(Seq<Point3d> at, DisplayPointAttributes mark, DisplayPointAttributes overrides, ICollection<IDisposable> resources) {
            DisplayPointSet? prepared = null;
            try {
                prepared = at.IsEmpty ? null : DisplayPointSet.Create(at.Map(static point => new DisplayPoint(point)));
                if (prepared is not { } set)
                    return static _ => unit;
                resources.Add(set);
                prepared = null;
                return pipeline => Drew(() => pipeline.DrawPoints(set, mark, overrides));
            } finally {
                prepared?.Dispose();
            }
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledArrows(Arrows arrows) {
            Line[] lines = [.. arrows.Along];
            if (lines.Length is 0)
                return static _ => unit;
            (double pixels, double share) = arrows.Head.Sizes;
            (Point3d Tip, Vector3d Direction, double WorldSize)[] heads = [.. arrows.Along.Map(line => (line.To, line.Direction, share * line.Length))];
            DisplayPen pen = arrows.Pen;
            Color color = pen.Color;
            return pipeline => Drew(() => {
                pipeline.DrawLines(lines, pen);
                for (int index = 0; index < heads.Length; index++)
                    pipeline.DrawArrowHead(heads[index].Tip, heads[index].Direction, color, pixels, heads[index].WorldSize);
            });
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledSprites(Sprites sprites) {
            if (sprites.Places.IsEmpty)
                return static _ => unit;
            DisplayBitmapDrawList list = new();
            list.SetPoints(sprites.Places.Map(static place => place.At), sprites.Places.Map(static place => place.Tint));
            return pipeline => Drew(() => pipeline.DrawSprites(sprites.Image, list, sprites.Size, sprites.Translation, sprites.InWorld));
        }

        static Func<DisplayPipeline, Fin<Unit>> CompiledAnalyzed(Analyzed analyzed, ICollection<IDisposable> resources)
            => analyzed.Geometry.IsEmpty
                ? static _ => unit
                : analyzed.Analysis.Validate().Match<Func<DisplayPipeline, Fin<Unit>>>(
                    Succ: _ => analyzed.Analysis switch {
                        SurfaceAnalysis.EnvironmentMap { Settings: var settings } => CompilePieces(analyzed.Geometry, piece => piece switch {
                            Brep brep => pipeline => Drew(() => pipeline.DrawEmapPreview(brep, analyzed.Color, settings)),
                            Mesh mesh => pipeline => Drew(() => pipeline.DrawEmapPreview(mesh, analyzed.Color, settings)),
                            _ => _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                        }),
                        SurfaceAnalysis.IsoContours { Effect: var effect } => CompilePieces(analyzed.Geometry, piece => piece switch {
                            Mesh mesh => pipeline => Drew(() => pipeline.DrawMeshShaded(mesh, analyzed.Color, effect)),
                            _ => AnalysisMeshOps.Tessellate(piece, analyzed.Meshing).Match<Func<DisplayPipeline, Fin<Unit>>>(
                                Succ: meshes => {
                                    foreach (Mesh mesh in meshes)
                                        resources.Add(mesh);
                                    return pipeline => Drew(() => {
                                        for (int index = 0; index < meshes.Length; index++)
                                            pipeline.DrawMeshShaded(meshes[index], analyzed.Color, effect);
                                    });
                                },
                                Fail: error => _ => error),
                        }),
                        SurfaceAnalysis.Zebra or SurfaceAnalysis.Curvature or SurfaceAnalysis.DraftAngle => analyzed.Analysis.NativeRow.Match<Func<DisplayPipeline, Fin<Unit>>>(
                            Some: preview => {
                                Option<rhino_mesh_parameters> meshParams = analyzed.Meshing.Map(Native.Meshing);
                                return CompilePieces(analyzed.Geometry, piece => pipeline => Previewed(pipeline, Some(piece), meshParams, default, analyzed.Color, preview));
                            },
                            None: () => _ => Fault.Of(RhinoReason.Unsupported, analyzed.Analysis.GetType())),
                    },
                    Fail: error => _ => error);

        return this switch {
            Shaded { Geometry: var geometry, Finish: var finish } => CompilePieces(geometry, piece => ShadedPiece(piece, finish, owned)),
            Wires wires => CompiledWires(wires),
            Points { At: var at, Mark: var mark, Overrides: var overrides } => CompiledPoints(at, mark, overrides, owned),
            Arrows arrows => CompiledArrows(arrows),
            Annotation label => label.Parent.Match<Func<DisplayPipeline, Fin<Unit>>>(
                Some: parent => pipeline => Drew(() => pipeline.DrawAnnotation(label.Text, parent, label.Color)),
                None: () => pipeline => Drew(() => pipeline.DrawAnnotation(label.Text, label.Color))),
            Words { At: TextSpot.Screen { At: var at, Height: var height } } words => pipeline => Drew(() => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, height, words.Face,
                words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
            Words { At: TextSpot.World { At: var at, Height: var height } } words => pipeline => Drew(() => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, height, words.Face,
                words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
            Words { At: TextSpot.Lying, Style.Underlined: true } or Words { At: TextSpot.Lying, Strikethrough: true } or Words { At: TextSpot.Lying, Kerning: false }
                => static _ => Fault.Of(RhinoReason.Unsupported, typeof(TextSpot.Lying)),
            Words { At: TextSpot.Lying { Plane: var plane, Height: var height } } words => pipeline => Drew(() => pipeline.Draw3dText(
                words.Text, words.Color, plane, height, words.Face, words.Style.Bold, words.Style.Italic, words.Align.Across, words.Align.Down)),
            Dot { Value: var dot, Fill: var fill, Text: var text, Border: var border } => pipeline => Drew(() => pipeline.DrawDot(dot, fill, text, border)),
            Panel { Area: var area, Radius: var radius, Fill: var fill, Border: var border, Edge: var edge } => CompiledPanel(area, radius, fill, border, edge),
            Picture picture => handle(picture.Image).Match<Func<DisplayPipeline, Fin<Unit>>>(
                Succ: drawing => pipeline => picture.Image.Draw(pipeline, drawing, picture.Destination(pipeline)),
                Fail: error => _ => error),
            Sprites sprites => CompiledSprites(sprites),
            Object { Value: var found } => pipeline => Drew(() => pipeline.DrawObject(found)),
            Block { Value: var block, Material: var material } => material.Match<Func<DisplayPipeline, Fin<Unit>>>(
                Some: shaded => pipeline => Drew(() => pipeline.DrawInstanceDefinitionShaded(block, shaded)),
                None: () => pipeline => Drew(() => pipeline.DrawInstanceDefinition(block))),
            Analyzed analyzed => CompiledAnalyzed(analyzed, owned),
            Field field => field.Cache.Match(
                    Some: cache => cache.Acquire(field.Prepared, field.Palette),
                    None: () => field.Prepared.Paint(field.Palette))
                .Match<Func<DisplayPipeline, Fin<Unit>>>(
                    Succ: lease => {
                        owned.Add(lease);
                        ImmutableArray<Mesh> meshes = lease.Meshes;
                        return pipeline => Drew(() => {
                            for (int index = 0; index < meshes.Length; index++)
                                pipeline.DrawMeshFalseColors(meshes[index]);
                        });
                    },
                    Fail: error => _ => error),
            Outlined { Subject: var found, Outline.Row: var preview, Color: var color } => CompiledOutlined(found, preview, color),
            Directions { Value: var indicators } => pipeline => Drew(() => pipeline.DrawSurfaceDirectionIndicators(indicators)),
            Placed placed => DrawState.Within([new DrawState.Model(placed.Motion)], Compiled(placed.Figures, handle, owned)),
            Held held => DrawState.Within(held.States, Compiled(held.Figures, handle, owned)),
            Custom { Draw: var draw } => pipeline => Drew(() => draw(pipeline)),
        };
    }

    private static unsafe Fin<Unit> Previewed(
        DisplayPipeline pipeline, Option<GeometryBase> geometry, Option<rhino_mesh_parameters> meshing, rhino_object owner, Color color,
        (rhino_preview_kind Kind, rhino_preview_data Data) row)
        => Native.Value<Unit>(row.Kind, _ => Native.Sent(meshing, fields => {
            rhino_preview preview = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero),
                mesh_parameters = fields,
                @object = owner,
                color = Native.Argb(color),
                kind = row.Kind,
                data = row.Data,
            };
            return HostNative.rhino_preview_draw((void*)Interop.NativeNonConstPointer(pipeline), &preview);
        }), [pipeline, .. geometry.ToSeq()]);

    private static bool Linear(ColorGradient gradient) => gradient.GradientType is GradientType.Linear or GradientType.LinearDisabled;

    private static Fin<Unit> Drew(Action draw) => Try.lift(draw).Run();
}
