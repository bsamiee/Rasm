using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshRequest(MeshType Type, ViewportInfo Viewport) {
    public RenderMeshProvider.Flags Flags { get; init; }
    public Option<PlugIn> Requester { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    public IO<RenderMeshes> Meshes(RhinoObject rhinoObject, Seq<InstanceObject> ancestry = default) => Awaited(rhinoObject.Document, Finished(rhinoObject, ancestry));

    public static Fin<Mesh[]> Tessellate(GeometryBase geometry, MeshType type, Option<MeshingParameters> meshing = default)
        => Try.lift(Fin<Mesh[]> () => {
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

            Fin<Mesh[]> One(Mesh? mesh) => Conversions.Required(mesh, subject: geometry.ObjectType).Map<Mesh[]>(static mesh => [mesh]);

            Fin<Mesh[]> Trimmed(Brep brep) => Optional(Mesh.CreateFromBrep(brep, parameters)).Filter(static parts => parts.Length > 0)
                .ToFin(Fault.Of(RhinoReason.Declined, brep.ObjectType));

            Fin<Mesh[]> Face(BrepFace face) {
                using Brep? trimmed = face.DuplicateFace(duplicateMeshes: false);
                return Conversions.Required(trimmed, subject: face.FaceIndex).Bind(Trimmed);
            }
        }).Run();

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
            from woken in (MainLoop.Idle + (Native.Available ? DocumentEvents.RenderMeshesChanged.In(doc).Signal() : HostEvent.Empty<Unit>())).Within(_ => IO.lift(turns.Set))
            from found in read.OnMainThread
                .Bind(found => found.IsSome ? IO.pure(found) : Session.Waited(token => turns.WaitAsync(token).ToUnit()).Map(_ => found))
                .RepeatUntil(static found => found.IsSome)
            from value in IO.lift(Conversions.Required(found))
            select value).Bracket();

    private IO<Option<RenderMeshes>> Finished(RhinoObject rhinoObject, Seq<InstanceObject> ancestry)
        => IO.lift(() => {
            RenderMeshProvider.Flags flags = Flags;
            RenderMeshes? meshes = rhinoObject.RenderMeshes(Type, Viewport, [.. ancestry], ref flags, Requester.ValueUnsafe(), Display.ValueUnsafe());
            return (flags & (RenderMeshProvider.Flags.Canceled | RenderMeshProvider.Flags.Incomplete)) is RenderMeshProvider.Flags.None
                ? Conversions.Required(meshes, subject: rhinoObject.Id).Map(Some)
                : Discarded(meshes, flags.HasFlag(RenderMeshProvider.Flags.Canceled));

            static Fin<Option<RenderMeshes>> Discarded(RenderMeshes? meshes, bool canceled) {
                meshes?.Dispose();
                return canceled ? Errors.Cancelled : Option<RenderMeshes>.None;
            }
        });
}

public sealed record MeshProvider(
    string Name,
    Guid Id,
    Func<MeshRequest, RhinoDoc, Guid, IO<Option<UInt128>>> Key,
    Func<MeshRequest, RhinoDoc, Guid, Seq<InstanceObject>, Seq<Instance>, IO<IO<Seq<Instance>>>> Build) {
    public int Capacity { get; init; } = 1_024;
    public IO<Seq<Guid>> Ids { get; init; } = IO.pure(Seq<Guid>());
    public Option<Func<RhinoDoc, Seq<Guid>, IO<Option<RenderMeshProviderProgress>>>> Progress { get; init; }
    public Option<Func<RhinoDoc, Guid, string, IO<Option<object>>>> Parameter { get; init; }
    public Option<Func<RhinoDoc, Guid, string, object, IO<Unit>>> Parametrized { get; init; }

    public IO<Unit> Register
        => from plugIn in IO.lift(Session.PlugIn)
           from host in use(() => new ProviderHost(this))
           from registered in Calls.Accepted(() => RenderMeshProvider.RegisterProvider(host, plugIn))
           select unit;
}

file sealed class ProviderHost(MeshProvider provider) : RenderMeshProvider {
    public override string Name => LocalText.Of(provider.Name).Local;

    public override Guid ProviderId => provider.Id;

    public override List<Guid> NonObjectIds => [.. Session.Run(provider.Ids).IfFail(Seq<Guid>())];

    // --- [MESHES]

    private readonly ICache<UInt128, Task<Fin<Seq<Instance>>>> _builds = new ConcurrentLruBuilder<UInt128, Task<Fin<Seq<Instance>>>>().WithCapacity(provider.Capacity).Build();
    private readonly ICache<(uint Document, Guid Object), Seq<Instance>> _finished = new ConcurrentLruBuilder<(uint, Guid), Seq<Instance>>().WithCapacity(provider.Capacity).Build();

    public override bool HasCustomRenderMeshes(MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, ref Flags flags, PlugIn plugin, DisplayPipelineAttributes attrs)
        => Session.Run(provider.Key(new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) }, doc, objectId)).Map(static key => key.IsSome).IfFail(alternative: true);

    public override RenderMeshes? RenderMeshes(
        MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, List<InstanceObject> ancestry, ref Flags flags, RenderMeshes previousPrimitives, PlugIn plugin, DisplayPipelineAttributes attrs) {
        MeshRequest request = new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) };
        (Option<RenderMeshes> Meshes, Flags Flags) answer = Session.Run(
            from key in provider.Key(request, doc, objectId)
            from built in key.Traverse(held => Built(request, doc, objectId, Conversions.Rows(ancestry), previousPrimitives, held)).As()
            select built.IfNone((None, request.Flags))).IfFail((None, request.Flags | Flags.Canceled));
        flags = answer.Flags;
        return answer.Meshes.ValueUnsafe();
    }

    private IO<(Option<RenderMeshes> Meshes, Flags Flags)> Built(MeshRequest request, RhinoDoc doc, Guid id, Seq<InstanceObject> ancestry, RenderMeshes previous, UInt128 key) {
        (uint Document, Guid Object) place = (doc.RuntimeSerialNumber, id);
        Seq<Instance> given = toSeq(previous).Strict();
        UInt128 hash = ContentKeys.Of("defined-mesh", stream => stream.Integer(place.Document).Id(id).Id(ProviderId).Integer(previous.Hash).Integer(key));
        IO<Seq<Instance>> Kept(IO<Seq<Instance>> make) => make.Map(static made => made.Strict()).Bind(made => IO.lift(() => { _finished.AddOrUpdate(place, made); return made; }));
        IO<Task<Fin<Seq<Instance>>>> building = _builds.TryGet(hash, out Task<Fin<Seq<Instance>>>? found) ? IO.pure(found) :
            from make in provider.Build(request, doc, id, ancestry, given)
            from started in request.Display.IsNone
                ? Kept(make).Map(static made => Task.FromResult(Fin.Succ(made)))
                : IO.lift(() => Session.StartAsync(Kept(make).Ensuring(MainLoop.Post(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(place.Document)?.Views.Redraw())))))
            from stored in IO.lift(() => _builds.AddOrUpdate(hash, started))
            select started;
        return building.Bind(held => held switch {
            { IsCompletedSuccessfully: false } => Answered(_finished.TryGet(place, out Seq<Instance> earlier) ? earlier : given, previous.Hash, Flags.Incomplete),
            { Result: var result } => result.Match(Succ: made => Answered(made, uint.CreateTruncating(hash), Flags.None), Fail: _ => IO.pure((Option<RenderMeshes>.None, request.Flags | Flags.Canceled))),
        });

        IO<(Option<RenderMeshes>, Flags)> Answered(Seq<Instance> instances, uint stated, Flags added)
            => Scopes.Transfer(() => new RenderMeshes(doc, id, ProviderId, stated, (uint)(request.Flags | added)), made => IO.lift(() => instances.Iter(made.AddInstance)).Map(_ => made))
                .Map(made => (Some(made), request.Flags | added));
    }

    // --- [PARAMETERS]

    public override RenderMeshProviderProgress? Progress(RhinoDoc doc, Guid[] optional_objectIds)
        => Session.Run(
            from found in provider.Progress.Map(progress => progress(doc, Conversions.Rows(optional_objectIds))).IfNone(IO.pure(Option<RenderMeshProviderProgress>.None))
            from stamped in IO.lift(() => found.Iter(progress => (progress.Text, progress.ProviderId) = (LocalText.Of(progress.Text).Local, ProviderId)))
            select found).IfFail(Option<RenderMeshProviderProgress>.None).ValueUnsafe();

    public override object? GetParameter(RhinoDoc doc, Guid objectId, string parameterName)
        => Session.Run(provider.Parameter.Map(parameter => parameter(doc, objectId, parameterName)).IfNone(IO.pure(Option<object>.None))).IfFail(Option<object>.None).ValueUnsafe();

    public override void SetParameter(RhinoDoc doc, Guid objectId, string parameterName, object value)
        => ignore(Session.Run(provider.Parametrized
            .Map(parametrized => parametrized(doc, objectId, parameterName, value))
            .IfNone(() => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (provider.Id, objectId, parameterName))))));
}
