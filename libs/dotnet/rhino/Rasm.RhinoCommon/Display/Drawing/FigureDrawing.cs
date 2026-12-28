using System.Drawing;
using Rasm.RhinoCommon.Documents.Objects;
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
                Point2d at => Paint(pipeline => pipeline.Draw2dText(
                    words.Text, words.Color, at, words.Align.Across, words.Align.Down, (float)words.Height, words.Face,
                    words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
                Point3d at => Paint(pipeline => pipeline.Draw2dText(
                    words.Text, words.Color, at, words.Align.Across, words.Align.Down, (float)words.Height, words.Face,
                    words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
                Plane plane when words.Style.Underlined || words.Strikethrough || !words.Kerning => Unsupported(plane),
                Plane plane => Paint(pipeline => pipeline.Draw3dText(
                    words.Text, words.Color, plane, words.Height, words.Face, words.Style.Bold, words.Style.Italic, words.Align.Across, words.Align.Down)),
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
            Figure.Outlined outline => Preview(None, None, new() {
                document = Conversions.Unset(Conversions.Serial(outline.Subject.Document)), id = outline.Subject.Id,
            }, outline.Color, outline.Outline.Row),
            Figure.Directions directions => Paint(pipeline => pipeline.DrawSurfaceDirectionIndicators(directions.Value)),
            Figure.Held held => Compile(held.Figures).Map(held.State.Around),
            Figure.Custom custom => IO.pure(custom.Draw),
        };

    // --- [FACES]

    private static IO<Seq<Mesh>> Meshes(GeometryBase piece, Option<MeshingParameters> meshing)
        => piece is Mesh mesh ? IO.pure(Seq(mesh))
            : Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(piece, MeshType.Analysis, meshing).Map(static parts => toSeq(parts))));

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Shade(Figure.Shaded shaded)
        => shaded.Finish switch {
            DisplayMaterial material => Batch(shaded.Geometry, piece => piece is Mesh mesh && !shaded.Faces.IsEmpty
                ? IO.lift(shaded.Faces.Traverse(face => Conversions.Within(face.Index, mesh.Faces.Count)).As()).Bind(_ => {
                    int[] faces = [.. shaded.Faces.Map(static face => face.Index)];
                    return Paint(pipeline => pipeline.DrawMeshShaded(mesh, material, faces));
                })
                : piece.DuplicateFaces(shaded.Faces).Bind(part => Material(part, material))),
            GrasshopperDisplayMaterial pattern => shaded.Geometry.MapM(piece => piece.DuplicateFaces(shaded.Faces).Bind(part => Meshes(part, shaded.Meshing)))
                .Map(static parts => parts.Flatten().Strict())
                .Map<Func<DisplayPipeline, Fin<Unit>>>(meshes => pipeline => pipeline.DrawPattern(meshes, pattern)),
            Finish.Gradient fill => Batch(shaded.Geometry, piece => piece.DuplicateFaces(shaded.Faces).Bind(part => Gradient(part, fill))),
            Finish.VertexColors => Batch(shaded.Geometry, piece => piece.DuplicateFaces(shaded.Faces).Bind(static part => part is Mesh mesh
                ? Paint(pipeline => pipeline.DrawMeshFalseColors(mesh)) : Unsupported(part.GetType()))),
            Finish.Analysis analysis => Batch(shaded.Geometry, piece => piece.DuplicateFaces(shaded.Faces).Bind(part => Analyze(part, analysis, shaded.Meshing))),
        };

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Material(GeometryBase piece, DisplayMaterial material)
        => piece switch {
            Mesh mesh => Paint(pipeline => pipeline.DrawMeshShaded(mesh, material)),
            Brep brep => Paint(pipeline => pipeline.DrawBrepShaded(brep, material)),
            SubD subd => Paint(pipeline => pipeline.DrawSubDShaded(subd, material)),
            Surface => Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(piece))).Bind(brep => Paint(pipeline => pipeline.DrawBrepShaded(brep, material))),
            Hatch hatch => Paint(pipeline => pipeline.DrawHatch(hatch, material.Diffuse, material.Diffuse)),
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
        (double pixels, double share) = arrows.HeadPerLength ? (0d, arrows.HeadSize) : (arrows.HeadSize, 0d);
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

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Analyze(GeometryBase piece, Finish.Analysis analysis, Option<MeshingParameters> meshing) {
        IO<Func<DisplayPipeline, Fin<Unit>>> PaintMeshes(Action<DisplayPipeline, Mesh> draw)
            => Meshes(piece, meshing).Bind(meshes => Paint(pipeline => {
                foreach (Mesh part in meshes.AsSpan())
                    draw(pipeline, part);
            }));

        return analysis.Value.Preview(
            environment: settings => piece is Brep brep && meshing.IsNone
                ? Paint(pipeline => pipeline.DrawEmapPreview(brep, analysis.Color, settings))
                : PaintMeshes((pipeline, mesh) => pipeline.DrawEmapPreview(mesh, analysis.Color, settings)),
            contours: effect => PaintMeshes((pipeline, mesh) => pipeline.DrawMeshShaded(mesh, analysis.Color, effect)),
            native: row => Preview(Some(piece), meshing.Map(Native.Meshing), default, analysis.Color, row));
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
