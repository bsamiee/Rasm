using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshRequest(MeshType Type, ViewportInfo Viewport) {
    public RenderMeshProvider.Flags Flags { get; init; }
    public Option<PlugIn> Requester { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    public IO<RenderMeshes> Meshes(RhinoObject rhinoObject, Seq<InstanceObject> ancestry = default)
        => Awaited(rhinoObject.Document, IO.lift(() => {
            RenderMeshProvider.Flags flags = Flags;
            RenderMeshes? meshes = rhinoObject.RenderMeshes(Type, Viewport, [.. ancestry], ref flags, Requester.ValueUnsafe(), Display.ValueUnsafe());
            return (flags & (RenderMeshProvider.Flags.Canceled | RenderMeshProvider.Flags.Incomplete)) is RenderMeshProvider.Flags.None
                ? Conversions.Required(meshes, subject: rhinoObject.Id).Map(Some)
                : Discarded(meshes, flags.HasFlag(RenderMeshProvider.Flags.Canceled));

            static Fin<Option<RenderMeshes>> Discarded(RenderMeshes? meshes, bool canceled) {
                meshes?.Dispose();
                return canceled ? Errors.Cancelled : Option<RenderMeshes>.None;
            }
        }));

    public static IO<Seq<Point3d>> TriangleCorners(GeometryBase geometry, MeshType type, Option<MeshingParameters> meshing = default)
        => Tessellate(geometry, type, meshing).Map(static meshes => meshes.Bind(static mesh => mesh.TriangleCorners).Strict()).Bracket();

    public static IO<Seq<Mesh>> Tessellate(GeometryBase geometry, MeshType type, Option<MeshingParameters> meshing = default)
        => Scopes.Acquired(IO.lift(Fin<Seq<Mesh>> () => {
            using MeshingParameters? fallback = (meshing.IsNone, geometry, type) switch {
                (true, Brep or Surface, MeshType.Analysis) => MeshingParameters.DefaultAnalysisMesh,
                (true, Brep or Surface, _) => MeshingParameters.Default,
                _ => null,
            };
            MeshingParameters? parameters = meshing.ValueUnsafe() ?? fallback;
            return geometry switch {
                Mesh mesh => One(mesh.DuplicateMesh()),
                Brep brep => Trimmed(brep),
                BrepFace face => Face(face),
                SubD subd => One(meshing.Match(
                    Some: active => {
                        using SubDDisplayParameters display = active.SubDDisplayParameters();
                        return display.MeshLocation switch {
                            SubDComponentLocation.ControlNet => Mesh.CreateFromSubDControlNetWithTextureCoordinates(subd),
                            _ => Mesh.CreateFromSubD(subd, checked((int)display.DisplayDensity(subd))),
                        };
                    },
                    None: () => Mesh.CreateFromSubD(subd))),
                Extrusion extrusion when meshing.IsNone && extrusion.GetMesh(type) is { } existing => One(existing.DuplicateMesh()),
                Extrusion extrusion => One(Mesh.CreateFromExtrusion(extrusion, parameters)),
                Surface surface => One(Mesh.CreateFromSurface(surface, parameters)),
                _ => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
            };

            Fin<Seq<Mesh>> One(Mesh? mesh) => Conversions.Required(mesh, subject: geometry.ObjectType).Map(static made => Seq(made));

            Fin<Seq<Mesh>> Trimmed(Brep brep) => Optional(Mesh.CreateFromBrep(brep, parameters)).Filter(static parts => parts.Length > 0).Map(static parts => toSeq(parts))
                .ToFin(Fault.Of(RhinoReason.Declined, brep.ObjectType));

            Fin<Seq<Mesh>> Face(BrepFace face) {
                using Brep? trimmed = face.DuplicateFace(duplicateMeshes: false);
                return Conversions.Required(trimmed, subject: face.FaceIndex).Bind(Trimmed);
            }
        }));

    public static IO<Unit> Ready(RhinoDoc doc, Seq<Guid> objects, Option<IProgress<double>> progress = default)
        => Awaited(doc,
            from rows in IO.lift(() => toSeq(RenderMeshProvider.ProgressForAll(doc, objects.IsEmpty ? null : [.. objects])))
            let target = rows.Sum(static row => row.Target)
            from reported in IO.lift(() => progress.Iter(report => report.Report(target switch {
                > 0d => rows.Sum(static row => row.Amount) / target,
                _ => 1d,
            })))
            select Conversions.Present(rows.ForAll(static row => row.IsComplete), unit));

    private static IO<T> Awaited<T>(RhinoDoc doc, IO<Option<T>> read)
        => (from turns in IO.lift(static () => new AsyncAutoResetEvent())
            from woken in (MainLoop.Idle + (DocumentEvents.RenderMeshesChanged.In(doc).Signal() | HostEvent.Empty<Unit>())).Within(_ => IO.lift(turns.Set))
            from found in read.OnMainThread
                .Bind(found => found.IsSome ? IO.pure(found) : Session.Waited(token => turns.WaitAsync(token).ToUnit()).Map(_ => found))
                .RepeatUntil(static found => found.IsSome)
            from value in IO.lift(Conversions.Required(found))
            select value).Bracket();
}
