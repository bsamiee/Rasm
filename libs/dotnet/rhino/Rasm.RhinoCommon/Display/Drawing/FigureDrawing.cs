using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FigureDrawing(Func<DisplayImage, IO<Func<DisplayPipeline, Rectangle, Fin<Unit>>>> picture) {

    // --- [COMMANDS]

    internal IO<Func<DisplayPipeline, Fin<Unit>>> Compile(Seq<Figure> figures) => Batch(figures, Compile);

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Batch<T>(Seq<T> items, Func<T, IO<Func<DisplayPipeline, Fin<Unit>>>> compile)
        => items.MapM(compile).Map(static Func<DisplayPipeline, Fin<Unit>> (draws) => {
            ImmutableArray<Func<DisplayPipeline, Fin<Unit>>> commands = [.. draws];
            return commands.Length is 1 ? commands[0] : pipeline => {
                Seq<Error> failures = [];
                foreach (Func<DisplayPipeline, Fin<Unit>> draw in commands) {
                    Fin<Unit> outcome = Try.lift(() => draw(pipeline)).Run();
                    if (outcome.IsFail)
                        failures = failures.Add((Error)outcome);
                }

                return failures.IsEmpty ? unit : Error.Many(failures);
            };
        });

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Paint(Action<DisplayPipeline> draw)
        => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(pipeline => {
            draw(pipeline);
            return unit;
        });

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Unsupported(object subject) => IO.fail<Func<DisplayPipeline, Fin<Unit>>>(Fault.Of(RhinoReason.Unsupported, subject));

    private IO<Func<DisplayPipeline, Fin<Unit>>> Compile(Figure figure)
        => figure switch {
            Figure.Shaded shaded => Shade(shaded),
            Figure.Wires wires => Wire(wires),
            Figure.Points { At.IsEmpty: true } or Figure.Arrows { Along.IsEmpty: true } or Figure.Sprites { Places.IsEmpty: true } => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(static _ => unit),
            Figure.Points points => Scopes.Acquired(Calls.Of(() => DisplayPointSet.Create(points.At.Map(static point => new DisplayPoint(point)))))
                .Bind(set => Paint(pipeline => pipeline.DrawPoints(set, points.Mark, points.Overrides))),
            Figure.Arrows arrows => Arrows(arrows),
            Figure.Annotation label => label.Parent.Match(
                Some: parent => Paint(pipeline => pipeline.DrawAnnotation(label.Text, parent, label.Color)),
                None: () => Paint(pipeline => pipeline.DrawAnnotation(label.Text, label.Color))),
            Figure.Words words => words.At switch {
                TextSpot.Screen screen => Paint(pipeline => pipeline.Draw2dText(
                    words.Text, words.Color, screen.At, words.Align.Across, words.Align.Down, screen.Height, words.Face,
                    words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
                TextSpot.World world => Paint(pipeline => pipeline.Draw2dText(
                    words.Text, words.Color, world.At, words.Align.Across, words.Align.Down, world.Height, words.Face,
                    words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
                TextSpot.Lying when words.Style.Underlined || words.Strikethrough || !words.Kerning => Unsupported(typeof(TextSpot.Lying)),
                TextSpot.Lying lying => Paint(pipeline => pipeline.Draw3dText(
                    words.Text, words.Color, lying.Plane, lying.Height, words.Face, words.Style.Bold, words.Style.Italic, words.Align.Across, words.Align.Down)),
            },
            Figure.Dot dot => Paint(pipeline => pipeline.DrawDot(dot.Value, dot.Fill, dot.Text, dot.Border)),
            Figure.Panel panel => Paint(pipeline => pipeline.DrawRoundedRectangle(
                new PointF(panel.Area.X + panel.Area.Width / 2f, panel.Area.Y + panel.Area.Height / 2f), panel.Area.Width, panel.Area.Height,
                panel.Radius.TopLeft, panel.Radius.TopRight, panel.Radius.BottomRight, panel.Radius.BottomLeft, panel.Edge, panel.Border, panel.Fill)),
            Figure.Picture image => picture(image.Image).Map<Func<DisplayPipeline, Fin<Unit>>>(draw => pipeline => draw(pipeline, image.Destination(pipeline))),
            Figure.Sprites sprites => Sprites(sprites),
            Figure.Object obj => Paint(pipeline => pipeline.DrawObject(obj.Value)),
            Figure.Block block => block.Material.Match(
                Some: material => Paint(pipeline => pipeline.DrawInstanceDefinitionShaded(block.Value, material)),
                None: () => Paint(pipeline => pipeline.DrawInstanceDefinition(block.Value))),
            Figure.Analyzed analyzed => Analyze(analyzed),
            Figure.Field field => Scopes.Acquired(IO.lift(() => field.Cache.Match(
                    Some: cache => cache.Acquire(field.Prepared, field.Palette), None: () => field.Prepared.Paint(field.Palette))))
                .Bind(lease => Paint(pipeline => {
                    foreach (Mesh mesh in lease.Meshes)
                        pipeline.DrawMeshFalseColors(mesh);
                })),
            Figure.Outlined outline => Preview(None, None, new() {
                document = Conversions.Unset(Conversions.Serial(outline.Subject.Document)), id = outline.Subject.Id,
            }, outline.Color, outline.Outline.Row),
            Figure.Directions directions => Paint(pipeline => pipeline.DrawSurfaceDirectionIndicators(directions.Value)),
            Figure.Placed placed => Compile(placed.Figures).Map(draw => DrawState.Within([new DrawState.Model(placed.Motion)], draw)),
            Figure.Held held => Compile(held.Figures).Map(draw => DrawState.Within(held.States, draw)),
            Figure.Custom custom => Paint(custom.Draw),
        };

    // --- [FACES]

    private static IO<Seq<Mesh>> Meshes(GeometryBase piece, Option<MeshingParameters> meshing)
        => piece is Mesh mesh ? IO.pure(Seq(mesh))
            : Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(piece, MeshType.Analysis, meshing).Map(static parts => toSeq(parts))));

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Shade(Figure.Shaded shaded)
        => shaded.Finish switch {
            Finish.Material material => Batch(shaded.Geometry, piece => Material(piece, material)),
            Finish.Pattern pattern => shaded.Geometry.MapM(static piece => Meshes(piece, None))
                .Map(parts => Shade(parts.Flatten().Strict(), pattern.Value)),
            Finish.Gradient fill => Batch(shaded.Geometry, piece => Gradient(piece, fill)),
            Finish.VertexColors => Batch(shaded.Geometry, static piece => piece is Mesh mesh
                ? Paint(pipeline => pipeline.DrawMeshFalseColors(mesh)) : Unsupported(piece.GetType())),
        };

    internal static Func<DisplayPipeline, Fin<Unit>> Shade(Seq<Mesh> meshes, GrasshopperDisplayMaterial material, Option<Color> fill = default) {
        Color diffuse = fill.IfNone(material.Diffuse);
        GrasshopperDisplayMaterial shaded = diffuse.ToArgb() == material.Diffuse.ToArgb() ? material : new GrasshopperDisplayMaterial(diffuse) {
            Striping = material.Striping,
            StripeWidth = material.StripeWidth,
            StripeContrast = material.StripeContrast,
            Stippling = material.Stippling,
            StipplingAmount = material.StipplingAmount,
            Desaturation = material.Desaturation,
            ShadeFalseColor = material.ShadeFalseColor,
        };
        return diffuse.A is 0 ? static _ => unit
            : DrawState.Within(diffuse.A < byte.MaxValue ? [new DrawState.Writing(Enabled: false)] : [], pipeline => {
                pipeline.DrawMeshesShaded(meshes, shaded);
                return unit;
            });
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Material(GeometryBase piece, Finish.Material material)
        => piece switch {
            Mesh mesh => material.Faces.Match(
                Some: indices => IO.lift(indices.Traverse(index => Conversions.Within(index, mesh.Faces.Count)).As()).Bind(_ => {
                    int[] faces = [.. indices];
                    return faces.Length is 0 ? IO.pure<Func<DisplayPipeline, Fin<Unit>>>(static _ => unit)
                        : Paint(pipeline => pipeline.DrawMeshShaded(mesh, material.Value, faces));
                }),
                None: () => Paint(pipeline => pipeline.DrawMeshShaded(mesh, material.Value))),
            _ when material.Faces.IsSome => Unsupported(piece.GetType()),
            Brep brep => Paint(pipeline => pipeline.DrawBrepShaded(brep, material.Value)),
            SubD subd => Paint(pipeline => pipeline.DrawSubDShaded(subd, material.Value)),
            Surface => Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(piece))).Bind(brep => Paint(pipeline => pipeline.DrawBrepShaded(brep, material.Value))),
            Hatch hatch => Paint(pipeline => pipeline.DrawHatch(hatch, material.Value.Diffuse, material.Value.Diffuse)),
            _ => Unsupported(piece.GetType()),
        };

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Gradient(GeometryBase piece, Finish.Gradient fill) {
        (ColorStop[] stops, Point3d start, Point3d end, bool linear, float repeat) = Ramp(fill.Value);
        return piece switch {
            Hatch hatch => fill.Boundary.Match(
                Some: pen => Paint(pipeline => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, pen, fill.Background)),
                None: () => Paint(pipeline => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, 0f, Color.Empty))),
            Mesh mesh => Paint(pipeline => pipeline.DrawGradientMesh(mesh, stops, start, end, linear, repeat)),
            _ => Unsupported(piece.GetType()),
        };
    }

    private static (ColorStop[], Point3d, Point3d, bool, float) Ramp(ColorGradient gradient)
        => (gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, gradient.GradientType is GradientType.Linear or GradientType.LinearDisabled, (float)gradient.Repeat);

    // --- [STROKES]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Wire(Figure.Wires wires) {
        DisplayPen pen = wires.Pen;
        return wires.Gradient.Match(
            Some: gradient => IO.lift(wires.Geometry.Traverse(static piece => piece is LineCurve line
                    ? Fin.Succ(line.Line) : Fault.Of(RhinoReason.Unsupported, piece.GetType())).As())
                .Bind(lines => {
                    Line[] baked = [.. lines];
                    (ColorStop[] stops, Point3d start, Point3d end, bool linear, float repeat) = Ramp(gradient);
                    return Paint(pipeline => pipeline.DrawGradientLines(baked, pen.Thickness, stops, start, end, linear, repeat));
                }),
            None: () => Batch(wires.Geometry, piece => piece switch {
                Curve curve => Paint(pipeline => pipeline.DrawCurve(curve, pen)),
                Brep brep => Paint(pipeline => pipeline.DrawBrepWires(brep, pen.Color, wires.WireDensity)),
                Extrusion extrusion => Paint(pipeline => pipeline.DrawExtrusionWires(extrusion, pen.Color, wires.WireDensity)),
                ClippingPlaneSurface clipping => Paint(pipeline => pipeline.DrawClippingPlaneWires(clipping, pen.Color)),
                Surface surface => Paint(pipeline => pipeline.DrawSurface(surface, pen.Color, wires.WireDensity)),
                Mesh mesh => Paint(pipeline => pipeline.DrawMeshWires(mesh, pen.Color, (int)MathF.Round(pen.Thickness, MidpointRounding.ToEven))),
                SubD subd => wires.Interior.Match(
                    Some: pens => Paint(pipeline => pipeline.DrawSubDWires(subd, pen, pens.Smooth, pens.Crease, pens.Nonmanifold)),
                    None: () => Paint(pipeline => pipeline.DrawSubDWires(subd, pen.Color, pen.Thickness))),
                PointCloud cloud => Paint(pipeline => pipeline.DrawPointCloud(cloud, pen.Thickness, pen.Color)),
                Hatch hatch => Paint(pipeline => pipeline.DrawHatch(hatch, pen.Color, pen, Color.Empty)),
                Light light => Paint(pipeline => pipeline.DrawLight(light, pen.Color)),
                Rhino.Geometry.Point point => Paint(pipeline => pipeline.DrawPoint(point.Location, pen.Color)),
                _ => Unsupported(piece.GetType()),
            }));
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Arrows(Figure.Arrows arrows) {
        Line[] lines = [.. arrows.Along];
        (double pixels, double share) = arrows.Head.Sizes;
        return Paint(pipeline => {
            pipeline.DrawLines(lines, arrows.Pen);
            foreach (Line line in lines)
                pipeline.DrawArrowHead(line.To, line.Direction, arrows.Pen.Color, pixels, share * line.Length);
        });
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Sprites(Figure.Sprites sprites) {
        DisplayBitmapDrawList list = new();
        list.SetPoints(sprites.Places.Map(static place => place.At), sprites.Places.Map(static place => place.Tint));
        return Paint(pipeline => pipeline.DrawSprites(sprites.Image, list, sprites.Size, sprites.Translation, sprites.InWorld));
    }

    // --- [ANALYSIS]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Analyze(Figure.Analyzed analyzed) {
        IO<Func<DisplayPipeline, Fin<Unit>>> PaintMeshes(GeometryBase piece, Action<DisplayPipeline, Mesh> draw)
            => Meshes(piece, analyzed.Meshing).Bind(meshes => Paint(pipeline => {
                foreach (Mesh part in meshes.AsSpan())
                    draw(pipeline, part);
            }));

        return analyzed.Analysis.Preview(
            environment: settings => Batch(analyzed.Geometry, piece => piece is Brep brep && analyzed.Meshing.IsNone
                ? Paint(pipeline => pipeline.DrawEmapPreview(brep, analyzed.Color, settings))
                : PaintMeshes(piece, (pipeline, mesh) => pipeline.DrawEmapPreview(mesh, analyzed.Color, settings))),
            contours: effect => Batch(analyzed.Geometry, piece =>
                PaintMeshes(piece, (pipeline, mesh) => pipeline.DrawMeshShaded(mesh, analyzed.Color, effect))),
            native: row => {
                Option<rhino_mesh_parameters> parameters = analyzed.Meshing.Map(Native.Meshing);
                return Batch(analyzed.Geometry, piece => Preview(Some(piece), parameters, default, analyzed.Color, row));
            });
    }

    private static unsafe IO<Func<DisplayPipeline, Fin<Unit>>> Preview(Option<GeometryBase> geometry, Option<rhino_mesh_parameters> meshing,
        rhino_object owner, Color color, (rhino_preview_kind Kind, rhino_preview_data Data) row)
        => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(pipeline => Native.Value<Unit>(row.Kind, _ => Native.Sent(meshing, fields => {
            rhino_preview preview = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero),
                mesh_parameters = fields,
                @object = owner,
                color = Native.Argb(color),
                kind = row.Kind,
                data = row.Data,
            };
            return HostNative.rhino_preview_draw((void*)Interop.NativeNonConstPointer(pipeline), &preview);
        }), [pipeline, .. geometry.ToSeq()]));
}
