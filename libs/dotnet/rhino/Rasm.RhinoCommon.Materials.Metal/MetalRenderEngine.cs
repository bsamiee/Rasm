using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Metal;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The model of one run as a scene. A row that changes changes its own shapes, and a camera that moves changes nothing of it")]
internal sealed class ModelScene {
    [Description("A mesh of the model with its places on every mapping channel and the frame its object was given")]
    private sealed record Shape(Mesh Mesh, bool Solid, MeshIntersectionCache Cache, Point3d Middle, MeshBody Body, HashMap<int, MeshBody> Channels, Option<Transform> Frame);

    [Description("What covers a surface, and the faces where a plane cuts through it. A design is coarse until nothing has changed for some frames")]
    private sealed record Cover(SceneMaterial Shown, SceneMaterial Section) {
        internal Option<SceneMaterial> Finer { get; init; }
        internal Option<(int Channel, Transform Repeat)> Lies { get; init; }
    }

    private sealed record Lying(Guid Mesh, int Channel, Transform Repeat, Transform Frame);

    private sealed record Part(MeshBody Body, Point3d At);

    [Description("What Rhino has stated up to its last batch, ahead of what the passes hold")]
    private sealed record Stated(float Gamma, HashMap<uint, uint> Worn, Option<uint> Floor, HashMap<RenderSettings.EnvironmentUsage, SceneEnvironment> Environments) {
        internal HashSet<SceneEnvironment> Skies => toHashSet(Environments.Values);
        internal HashSet<uint> Materials => toHashSet(toSeq(Worn.Values) + Floor.ToSeq());
    }

    private sealed record Model(float Gamma, MaterialScene Scene) {
        internal HashMap<uint, SceneInstance> Instances { get; init; }
        internal HashMap<uint, Transform> Dragged { get; init; }
        internal HashMap<Guid, SceneClip> Clips { get; init; }
        internal HashMap<uint, Cover> Covers { get; init; }
        internal HashMap<Lying, MeshBody> Laid { get; init; }
        internal HashMap<uint, (Option<Lying> Lying, Seq<SceneShape> Shapes)> Standing { get; init; }
        internal Option<SceneGround> Ground { get; init; }

        [Description("Whether the camera of the last pass saw the ground")]
        internal bool Grounded { get; init; }
        internal HashMap<Guid, Func<float, SceneLamp>> Lamps { get; init; }
        internal Option<Func<float, SceneLamp>> Sun { get; init; }
        internal HashMap<RenderSettings.EnvironmentUsage, SceneEnvironment> Environments { get; init; }
        internal HashMap<SceneEnvironment, SceneSurroundings> Around { get; init; }
        internal bool Skylit { get; init; }
        internal bool Backdrop { get; init; }
        internal (Color4f Top, Color4f Bottom) Behind { get; init; } = (Color4f.Black, Color4f.Black);
    }

    private const int Rest = 8;
    private const uint Coarse = 512u;
    private const uint Mean = 16u;
    private const float White = 100f;

    private static SceneSurroundings Dark => SceneSurroundings.Backdrop.Even(Vector3.Zero);

    private readonly EngineStart _start;
    private readonly MetalMaterials _library;
    private readonly LanguageExt.Ref<Option<Owned<(int Count, SceneRenderer Scenes)>>> _renderer = Ref(Option<Owned<(int Count, SceneRenderer Scenes)>>.None);
    private readonly SceneSampling _sampling;
    private readonly EnvIO _run;
    private readonly Tolerances _tolerances;
    private readonly double _meters;
    private readonly Point3d _origin;
    private readonly LanguageExt.Ref<HashMap<Guid, Owned<Shape>>> _shapes = Ref(HashMap<Guid, Owned<Shape>>());
    private readonly LanguageExt.Ref<HashMap<SceneEnvironment, Owned<Func<SceneSurroundings>>>> _skies = Ref(HashMap<SceneEnvironment, Owned<Func<SceneSurroundings>>>());
    private readonly LanguageExt.Ref<HashMap<uint, Owned<Cover>>> _read = Ref(HashMap<uint, Owned<Cover>>());
    private readonly Func<(double Altitude, Option<Transform> Laid), MeshBody> _levels;
    private readonly Atom<Stated> _stated;
    private readonly Atom<Model> _model;
    private float[] _pixels = [];

    private ModelScene(EngineStart start, MetalMaterials library, SceneSampling sampling, EnvIO run, Tolerances tolerances, float gamma) {
        (_start, _library, _sampling, _run, _tolerances) = (start, library, sampling, run, tolerances);
        (_meters, _origin) = (Quantities.From(1d, start.Document.ModelUnits).Meters.ToDouble(), start.Camera.Target);
        _levels = memoUnsafe<(double Altitude, Option<Transform> Laid), MeshBody>(Level);
        _stated = Atom(new Stated(gamma, [], None, []));
        _model = Atom(new Model(gamma, new MaterialScene { Light = new SceneLighting(Dark), Origin = Some(Metric(_origin)) }));
    }

    internal static IO<RenderWork> Open(EngineStart start, SceneSampling sampling)
        => from library in MetalMaterials.Default
           from able in IO.lift(() => Fault.Unless(library.Scenes.Supported, RhinoReason.Unsupported, nameof(MetalMaterials.Device)))
           from run in IO.env
           from tolerances in Tolerances.Read(start.Document)
           from gamma in Lights.PreProcessGamma(start.Document)
           let model = new ModelScene(start, library, sampling, run, tolerances, gamma)
           from reading in start.Scene.Reads(model.Read)
           select new RenderWork(model.Drawn);

    private (double X, double Y, double Z) Metric(Point3d at) => (at.X * _meters, at.Y * _meters, at.Z * _meters);

    private Vector3 Near(Point3d at) => new((float)((at.X - _origin.X) * _meters), (float)((at.Y - _origin.Y) * _meters), (float)((at.Z - _origin.Z) * _meters));

    private Option<Shape> Held(Guid mesh) => _shapes.Value.Find(mesh).Map(static owned => owned.Value);

    [Description("One refused material, mesh or sky leaves the rest of the view as it is, and the log says why")]
    private static IO<T> Else<T>(IO<T> work, Func<T> otherwise, string subject)
        => work | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error, subject).Return(otherwise())));

    // --- [PASSES]

    private IO<Option<double>> Drawn(RenderPass pass)
        => (from model in Changed(_model.Value, pass)
            from kept in _model.SwapIO(_ => model)
            from pixels in IO.lift(() => _pixels = _pixels.Length == 4 * pass.Area.Width * pass.Area.Height ? _pixels : new float[4 * pass.Area.Width * pass.Area.Height])
            from samples in model.Scene.Shapes.IsEmpty ? IO.lift(() => fun(() => pixels.AsSpan().Clear())()).Map(_ => Opaque(pixels, pass.Area.Size, model).Return(_sampling.Samples)) : Gathered(model, pass, pixels)
            from written in _start.Frame.Write(RenderWindow.StandardChannels.RGBA, pass.Area, new ReadOnlyMemory2D<float>(pixels, pass.Area.Height, 4 * pass.Area.Width))
            select Some(toSeq(model.Covers.Values).Exists(static cover => cover.Finer.IsSome) ? 0d : double.Min(1d, (double)samples / _sampling.Samples))).Bracket();

    private IO<uint> Gathered(Model model, RenderPass pass, float[] pixels) {
        SceneLighting light = model.Scene.Light;
        int limit = (int)ShadingTypes.shading_most_lamps - (light.Surroundings is SceneSurroundings.Panorama ? 1 : 0);
        Seq<SceneLamp[]> more = toSeq(light.Lamps.Skip(limit).Chunk(limit)).Strict();
        Option<SceneShape> shadow = model.Ground.Filter(floor => model.Grounded && floor.IsShadowOnly)
            .Map(floor => new SceneShape(new SceneForm.Mesh(_levels((floor.Altitude, None))), Plain().Shown));
        int subjects = (shadow.IsSome ? 3 : 1) * (more.IsEmpty ? 1 : more.Count + 2);
        return from camera in IO.lift((pass.Camera with {
            Frame = pass.Camera.Frame with { Origin = pass.Camera.Frame.Origin - (Vector3d)_origin },
            Target = pass.Camera.Target - (Vector3d)_origin,
        }).Imaging)
               from extent in IO.lift(PixelExtent.Validated(pass.Area.Width, pass.Area.Height))
               from renderer in _renderer.Value.Map(static held => held.Value).Filter(held => held.Count == subjects).Match(Some: IO.pure,
                   None: () => Scopes.Replace(_renderer, use(() => new SceneRenderer(_library, subjects)).Map(scenes => (Count: subjects, Scenes: scenes))).Scoped(Some(_run)))
               let scene = model.Scene with { Cameras = [camera], Light = light with { Lamps = light.Lamps.Take(limit).Strict() } }
               from samples in Lit(renderer.Scenes, scene, extent, pixels, 0)
               from caught in shadow.Match(None: () => IO.lift(() => Opaque(pixels, pass.Area.Size, model).Return(samples)), Some: floor =>
                   from bare in use(() => MemoryOwner<float>.Allocate(pixels.Length))
                   from cast in use(() => MemoryOwner<float>.Allocate(pixels.Length))
                   from clear in Lit(renderer.Scenes, scene with { Shapes = [floor] }, extent, bare.Memory, 1)
                   from blocked in Lit(renderer.Scenes, scene with { Shapes = scene.Shapes.Add(floor) }, extent, cast.Memory, 2)
                   from shaded in IO.lift(() => Opaque(pixels, pass.Area.Size, model, bare.Span, cast.Span))
                   select uint.Min(clear, blocked))
               select uint.Min(samples, caught);

        IO<uint> Lit(SceneRenderer scenes, MaterialScene scene, PixelExtent extent, Memory<float> target, int part) {
            SceneLighting dark = light with { Lamps = [], Surroundings = Dark, Reflection = None, Background = None };
            return from first in Draw(scene.Light, target, 0)
                   from other in more.IsEmpty ? IO.pure(first) : (
                       from buffer in use(() => MemoryOwner<float>.Allocate(target.Length))
                       from unlit in Draw(dark, buffer.Memory, 1)
                       from once in IO.lift(() => Added(target.Span, buffer.Span, -more.Count))
                       from rest in more.Map(static (lamps, at) => (lamps, at)).MapM(row =>
                           from samples in Draw(dark with { Lamps = toSeq(row.lamps).Strict() }, buffer.Memory, row.at + 2)
                           from added in IO.lift(() => Added(target.Span, buffer.Span, 1))
                           select samples)
                       select rest.Fold(unlit, uint.Min)).Bracket()
                   select uint.Min(first, other);

            IO<uint> Draw(SceneLighting rig, Memory<float> destination, int batch)
                => (from drawn in scenes.Follow((part, batch), scene with { Light = rig }, extent, sampling: _sampling, steps: 1)
                    from frame in use(IO.lift(drawn.ToFin(Errors.Cancelled)))
                    from copied in frame.CopyTo(destination)
                    select frame.Samples).Bracket();
        }
    }

    [Description("Each further set of lamps adds its light alone. The first already holds the sky, coverage and what the surfaces give off")]
    private static Unit Added(Span<float> target, ReadOnlySpan<float> light, int weight) {
        Span<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(target);
        ReadOnlySpan<Vector4> extra = MemoryMarshal.Cast<float, Vector4>(light);
        for (int i = 0; i < pixels.Length; i++)
            pixels[i] += new Vector4(weight * extra[i].AsVector3(), 0f);
        return unit;
    }

    [Description("Only the light the model takes from the ground darkens the background, where both ground and background show")]
    private static Unit Opaque(float[] pixels, Size size, Model model, ReadOnlySpan<float> bare = default, ReadOnlySpan<float> cast = default) {
        Span2D<Vector4> rows = MemoryMarshal.Cast<float, Vector4>(pixels.AsSpan()).AsSpan2D(size.Height, size.Width);
        ReadOnlySpan<Vector4> open = MemoryMarshal.Cast<float, Vector4>(bare);
        ReadOnlySpan<Vector4> held = MemoryMarshal.Cast<float, Vector4>(cast);
        bool sky = model.Backdrop && !model.Scene.Shapes.IsEmpty;
        Vector3 top = sky ? default : Linear(model.Behind.Top, model.Gamma);
        Vector3 bottom = sky ? default : Linear(model.Behind.Bottom, model.Gamma);
        for (int row = 0; row < size.Height; row++) {
            Vector3 background = Vector3.Lerp(top, bottom, (row + 0.5f) / size.Height);
            Span<Vector4> line = rows.GetRowSpan(row);
            for (int x = 0; x < line.Length; x++) {
                int index = (row * size.Width) + x;
                float behind = 1f - line[x].W;
                Vector3 light = line[x].AsVector3() + (behind * background);
                Vector3 lost = open.IsEmpty ? Vector3.Zero : Loss(open[index], held[index]);
                line[x] = new Vector4(light * (Vector3.One - (behind * lost)), 1f);
            }
        }
        return unit;

        static Vector3 Loss(Vector4 lit, Vector4 shade) => lit.W * Vector3.Clamp(
            (lit.AsVector3() - shade.AsVector3()) / Vector3.Max(lit.AsVector3(), new Vector3(float.Epsilon)), Vector3.Zero, Vector3.One);
    }

    // --- [READING]

    [Description("Reads the materials, the environments and the gamma that changes bring, and answers what hands them to the pass that takes the changes")]
    private IO<IO<Unit>> Read(SceneChanges changes) {
        (Stated held, bool every) = (_stated.Value, changes.Workflow.IsSome);
        Stated stated = held with {
            Worn = changes.Materials.AsIterable().Fold(Edited(held.Worn, changes.Instances, static found => Some(found.MaterialId)), static (rows, row) => rows.TrySetItem(row.Key, row.Value)),
            Floor = changes.Ground.Map(static ground => ground.MaterialId).IfNone(held.Floor),
            Environments = Edited(held.Environments, changes.Environments, static sky => Some(sky)),
        };
        return !every && stated == held ? IO.pure(unitIO)
            : from gamma in every ? Lights.PreProcessGamma(_start.Document) : IO.pure(held.Gamma)
              let known = every ? [] : held.Materials
              let materials = stated.Materials
              from covers in toSeq(materials).Filter(id => !known.Contains(id)).Strict().MapM(id =>
                  Scopes.Owned(Else(Covered(id), Plain, nameof(RenderMaterial))).Scoped(Some(_run)).Map(cover => (id, cover)))
              let skies = stated.Skies
              let preceding = held.Skies
              from lent in toSeq(skies).Filter(sky => every || !preceding.Contains(sky)).Strict().MapM(sky =>
                  Scopes.Owned(Else(Lit(sky, gamma), static () => static () => Dark, nameof(RenderEnvironment))).Scoped(Some(_run)).Map(light => (sky, light)))
              from kept in _stated.SwapIO(_ => stated with { Gamma = gamma })
              select from prior in _read.Exchange(rows => rows.Filter((id, _) => materials.Contains(id)).AddOrUpdateRange(covers))
                     from dropped in toSeq(prior.AsIterable()).Filter(row => !materials.Contains(row.Key) || every).Strict().IterM(static row => row.Value.Release)
                     from replaced in _skies.Exchange(rows => rows.Filter((sky, _) => skies.Contains(sky)).AddOrUpdateRange(lent))
                     from released in toSeq(replaced.AsIterable()).Filter(row => every || !skies.Contains(row.Key)).Strict().IterM(static row => row.Value.Release)
                     select unit;
    }

    private IO<Func<SceneSurroundings>> Lit(SceneEnvironment sky, float gamma)
        => from content in _start.Scene.Content(sky.Id)
           from environment in IO.lift(content.Environment.ToFin(Fault.Of(RhinoReason.Missing, sky.Id)))
           from light in MaterialPainter.Around(environment, gamma)
           select light;

    // --- [CHANGES]

    private IO<Model> Changed(Model held, RenderPass pass) {
        SceneChanges changes = pass.Changes;
        Option<uint> settling = pass.Number < Rest ? None : toSeq(held.Covers.AsIterable()).Find(static row => row.Value.Finer.IsSome).Map(static row => row.Key);
        bool relights = changes.Workflow.IsSome || changes.Settings.IsSome || changes.Skylight.IsSome || changes.Sun.IsSome
            || !changes.Environments.IsEmpty || !changes.Lights.IsEmpty || !changes.DynamicLights.IsEmpty;
        bool grounded = (changes.Ground | held.Ground).Exists(ground => (ground with { IsShadowOnly = false }).Shows(pass.Camera.Frame.Origin, pass.Camera.Frame.ZAxis, pass.Camera.Lens is CameraLens.Parallel));
        bool reshapes = grounded != held.Grounded || changes.Workflow.IsSome || changes.Ground.IsSome || settling.IsSome || !changes.Meshes.IsEmpty || !changes.Instances.IsEmpty
            || !changes.Materials.IsEmpty || !changes.Transforms.IsEmpty || !changes.ClippingPlanes.IsEmpty;
        return !relights && !reshapes ? IO.pure(held)
            : from lit in relights ? Relit(changes.Workflow.IsSome ? held with { Gamma = _stated.Value.Gamma } : held, changes) : IO.pure(held)
              from shaped in reshapes ? Reshaped(lit with { Grounded = grounded }, changes, settling) : IO.pure(lit)
              select shaped;
    }

    private static HashMap<TKey, TValue> Edited<TKey, T, TValue>(HashMap<TKey, TValue> held, HashMap<TKey, Option<T>> changes, Func<T, Option<TValue>> kept)
        => changes.AsIterable().Fold(held, (rows, row) => row.Value.Bind(kept).Match(Some: value => rows.AddOrUpdate(row.Key, value), None: () => rows.Remove(row.Key)));

    private IO<Model> Reshaped(Model held, SceneChanges changes, Option<uint> settling) {
        bool every = changes.Workflow.IsSome || !changes.ClippingPlanes.IsEmpty;
        Option<SceneGround> ground = changes.Ground | held.Ground;
        HashMap<Guid, SceneClip> clips = Edited(held.Clips, changes.ClippingPlanes, static clip => Some(clip with { Attributes = None }));
        HashMap<uint, Transform> dragged = held.Dragged.RemoveRange(changes.Instances.Keys).AddOrUpdateRange(changes.Transforms.AsIterable());
        HashMap<uint, SceneInstance> instances = changes.Materials.AsIterable().Fold(
            Edited(held.Instances, changes.Instances, static found => Some(found with { Attributes = None, Ancestry = [] })),
            static (rows, row) => rows.TrySetItem(row.Key, found => found with { MaterialId = row.Value }));
        HashSet<uint> worn = toHashSet(toSeq(instances.Values).Map(static found => found.MaterialId) + ground.Bind(static floor => floor.MaterialId).ToSeq());
        HashMap<uint, Cover> known = _read.Value.Map((id, owned) => held.Covers.Find(id)
            .Filter(cover => ReferenceEquals(cover, owned.Value) || owned.Value.Finer.Exists(finer => ReferenceEquals(cover.Shown, finer))).IfNone(owned.Value));
        return from meshed in changes.Meshes.AsIterable().IterM(row => row.Value.Match(
                   Some: mesh => Scopes.Replace(_shapes, row.Key, Shaped(mesh)).Map(static _ => unit), None: () => Scopes.Clear(_shapes, row.Key))).Scoped(Some(_run))
               let covers = settling.Fold(toHashMap(toSeq(worn).Map(id => (id, known.Find(id).IfNone(Plain)))), static (rows, id) => rows.TrySetItem(id, static cover => cover with { Shown = cover.Finer.IfNone(cover.Shown), Finer = None }))
               let apart = clips.IsEmpty ? HashMap<(Seq<Guid> Path, Guid Member), Seq<(uint Id, Shape Shape)>>() : Apart(instances)
               let sawn = clips.IsEmpty ? HashSet<(Seq<Guid> Path, Guid Member)>()
                   : toHashSet((toSeq(held.Instances.AsIterable()) + toSeq(instances.AsIterable())).Filter(row => Altered(row.Key, row.Value)).Map(static row => row.Value.Whole))
               let touched = toSeq(instances.AsIterable()).Filter(row => every || settling == Some(row.Value.MaterialId) || Altered(row.Key, row.Value) || sawn.Contains(row.Value.Whole))
                   .Map(row => (Id: row.Key, Instance: row.Value, Lying: Lies(row.Value, covers[row.Value.MaterialId]))).Strict()
               let standing = held.Laid.Filter((at, _) => !changes.Meshes.ContainsKey(at.Mesh))
               from fresh in touched.Choose(static row => row.Lying).Distinct().Filter(at => !standing.ContainsKey(at)).Strict()
                   .MapM(System.Environment.ProcessorCount, at => Else(Laid(at).Map(body => Some((at, body))), static () => Option<(Lying, MeshBody)>.None, nameof(TexturePlacement)))
               let laid = standing.AddOrUpdateRange(fresh.Somes())
               from stood in touched.MapM(System.Environment.ProcessorCount, row => Else(
                   Stood(row.Id, row.Instance, dragged.Find(row.Id).IfNone(row.Instance.Transform), row.Lying.Bind(laid.Find), covers[row.Instance.MaterialId],
                       toSeq(clips.Values).Filter(clip => clip.Clips(row.Instance)).Strict(), apart.Find(row.Instance.Whole)),
                   static () => [], nameof(SceneInstance)).Map(shapes => (row.Id, (row.Lying, shapes))))
               let all = held.Standing.Filter((id, _) => instances.ContainsKey(id)).AddOrUpdateRange(stood)
               let used = toHashSet(toSeq(all.Values).Choose(static row => row.Lying))
               select held with {
                   Instances = instances,
                   Dragged = dragged,
                   Clips = clips,
                   Covers = covers,
                   Ground = ground,
                   Standing = all,
                   Laid = laid.Filter((at, _) => used.Contains(at)),
                   Scene = held.Scene with { Shapes = (toSeq(all.Values).Bind(static row => row.Shapes) + ground.Filter(floor => held.Grounded && !floor.IsShadowOnly).Map(floor => Floor(floor, covers)).ToSeq()).Strict() },
               };

        bool Altered(uint id, SceneInstance instance)
            => changes.Instances.ContainsKey(id) || changes.Materials.ContainsKey(id) || changes.Transforms.ContainsKey(id) || changes.Meshes.ContainsKey(instance.MeshId);
    }

    [Description("The open meshes of each object, which close a cut together")]
    private HashMap<(Seq<Guid> Path, Guid Member), Seq<(uint Id, Shape Shape)>> Apart(HashMap<uint, SceneInstance> instances)
        => toHashMap(toSeq(instances.AsIterable()).Choose(row => Held(row.Value.MeshId).Filter(static shape => !shape.Solid).Map(shape => (row.Value.Whole, Part: (Id: row.Key, Shape: shape))))
            .GroupBy(static row => row.Whole, static row => row.Part).Select(static parts => (parts.Key, toSeq(parts).Strict())));

    // --- [SHAPES]

    private IO<Shape> Shaped(SceneMesh lent)
        => from mesh in Scopes.Acquired(Calls.Copied(lent.Mesh, static copy => _ = copy.Normals.Count == copy.Vertices.Count || copy.Normals.ComputeNormals()))
           from cache in use(static () => new MeshIntersectionCache())
           from channels in lent.Mappings.Filter(static row => row.Channel != ObjectAttributes.OCSMappingChannelId).MapM(row => Placed(mesh, row).Map(body => (row.Channel, body)))
           select new Shape(mesh, mesh.IsClosed, cache, mesh.GetBoundingBox(accurate: false).Center, SurfaceMeasurement.Body(mesh, Transform.Identity, _meters), toHashMap(channels), TexturePlacement.Frame(lent.Mappings));

    private IO<MeshBody> Placed(Mesh mesh, TexturePlacement placement)
        => Scopes.Acquired(Calls.Copied(mesh, copy => copy.SetTextureCoordinates(placement.Mapping, placement.Local.IfNone(Transform.Identity), lazy: false, seamCheck: true)))
            .Map(copy => SurfaceMeasurement.Body(copy, Transform.Identity, _meters)).Bracket();

    [Description("How a design lies on an instance. One without a channel keeps the place it had in the box of the model while a person drags the object")]
    private Option<Lying> Lies(SceneInstance instance, Cover cover)
        => from lies in cover.Lies
           from shape in Held(instance.MeshId)
           select new Lying(instance.MeshId, lies.Channel, lies.Repeat, lies.Channel > 0 ? Transform.Identity : shape.Frame.IfNone(instance.Transform));

    private IO<MeshBody> Laid(Lying at)
        => from shape in IO.lift(Held(at.Mesh).ToFin(Fault.Of(RhinoReason.Missing, at.Mesh)))
           from body in at.Channel > 0 ? IO.pure(shape.Channels.Find(at.Channel).IfNone(shape.Body)) : TexturePlacement.Boxed(at.Frame).Bind(box => Placed(shape.Mesh, box)).Bracket()
           select body with {
               Coordinates = body.Coordinates with {
                   Values = MemoryMarshal.ToEnumerable(body.Coordinates.Values).Select(place => Repeated(at.Repeat, new Point3d(place.X, place.Y, 0d))).ToArray(),
               },
           };

    private static Vector2 Repeated(Transform repeat, Point3d at) => (repeat * at) switch { var place => new((float)place.X, (float)place.Y) };

    private IO<Seq<SceneShape>> Stood(uint id, SceneInstance instance, Transform placement, Option<MeshBody> laid, Cover cover, Seq<SceneClip> clips, Option<Seq<(uint Id, Shape Shape)>> apart)
        => Held(instance.MeshId).Filter(static shape => shape.Mesh.Faces.Count > 0).Match(None: static () => IO.pure(Seq<SceneShape>()), Some: shape => {
            return from split in IO.lift(SurfaceMeasurement.Split(placement))
                   from turn in IO.lift(Conversions.Turn(split.Turn))
                   let stretch = MemoryMarshal.Cast<float, Matrix4x4>(split.Stretch.ToFloatArray(rowDominant: false))[0]
                   from faces in clips.Map(static (clip, index) => (Clip: clip, Index: index)).MapM(row => Closed(id, apart.Filter(_ => !shape.Solid).IfNone(Seq((Id: id, Shape: shape))), placement, row.Clip).Map(caps => (row.Index, Parts: clips
                       .Filter(other => !ReferenceEquals(other, row.Clip)).Fold(caps.Map(cap => Set(cap.Body, cap.Middle, stretch)).Strict(), Cut))))
                   select (Shown(clips.Fold(Seq(Set(laid.IfNone(shape.Body), shape.Middle, stretch)), Cut), cover.Shown, 0, turn)
                       + faces.Bind(row => Shown(row.Parts, cover.Section, row.Index + 1, turn))).Strict();

            Part Set(MeshBody body, Point3d middle, Matrix4x4 stretch) {
                Point3d at = placement * middle;
                return new(body with { Frame = stretch * body.Frame, Origin = Metric(at) }, at);
            }

            Seq<Part> Cut(Seq<Part> parts, SceneClip clip) {
                Vector3 normal = Within(clip.Plane.ZAxis, placement);
                return parts.Bind(part => {
                    float height = (float)((part.At - clip.Plane.Origin) * clip.Plane.ZAxis);
                    return (part.Body.Behind(new(normal, height)).ToSeq() + clip.Depth.Bind(depth => part.Body.Behind(new(-normal, (float)depth - height))).ToSeq()).Map(body => part with { Body = body });
                }).Strict();
            }

            Seq<SceneShape> Shown(Seq<Part> parts, SceneMaterial material, int cut, Rhino.Geometry.Quaternion turn)
                => parts.Map(part => new SceneShape(new SceneForm.Mesh(part.Body), material) {
                    Object = id, Cut = uint.Min((uint)cut, 15u), Turn = new((float)turn.B, (float)turn.C, (float)turn.D, (float)turn.A),
                });
        });

    [Description("A direction across a plane of the model, in the coordinates of a mesh that stands there")]
    private static Vector3 Within(Vector3d normal, Transform placement) => new(
        (float)((normal.X * placement.M00) + (normal.Y * placement.M10) + (normal.Z * placement.M20)),
        (float)((normal.X * placement.M01) + (normal.Y * placement.M11) + (normal.Z * placement.M21)),
        (float)((normal.X * placement.M02) + (normal.Y * placement.M12) + (normal.Z * placement.M22)));

    private Seq<Polyline> Sawn(Shape shape, Rhino.Geometry.Plane cut) {
        lock (shape.Cache)
            return Conversions.Rows(Intersection.MeshPlane(shape.Mesh, shape.Cache, cut, _tolerances.MeshIntersection)).Strict();
    }

    [Description("The faces that close a solid where a plane cuts it, and where the cut ends if it has a depth. Of a solid in parts, the one with the longest cut has them. What is no solid stays open")]
    private IO<Seq<(MeshBody Body, Point3d Middle)>> Closed(uint id, Seq<(uint Id, Shape Shape)> parts, Transform placement, SceneClip clip)
        => (from back in IO.lift(Fin<Transform> () => placement.TryGetInverse(out Transform inverse) ? inverse : Fault.Of(RhinoReason.Invalid, placement))
            let normal = Within(clip.Plane.ZAxis, placement)
            let ends = Seq((At: clip.Plane.Origin, Out: normal)) + clip.Depth.Map(depth => (At: clip.Plane.Origin + (depth * clip.Plane.ZAxis), Out: -normal)).ToSeq()
            from closed in ends.MapM(end =>
                from lines in Scopes.Acquired(IO.lift(() => {
                    Rhino.Geometry.Plane cut = new(back * end.At, back * (end.At + clip.Plane.XAxis), back * (end.At + clip.Plane.YAxis));
                    Seq<(uint Id, Seq<Polyline> Lines)> sawn = parts.Map(part => (part.Id, Sawn(part.Shape, cut))).Strict();
                    return (sawn.MaxBy(static row => row.Lines.Sum(static line => line.Length)).Id == id ? sawn.Bind(static row => row.Lines) : []).Map<Curve>(static line => line.ToPolylineCurve()).Strict();
                }))
                let open = lines.Filter(static line => !line.IsClosed).Strict()
                from joined in open.IsEmpty ? IO.pure(Seq<Curve>()) : Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(open, _tolerances.Absolute), minimum: 0))
                let loops = (lines + joined).Filter(static line => line.IsClosed).Strict()
                from faces in loops.IsEmpty ? IO.pure(Seq<Brep>()) : Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, _tolerances.Absolute) ?? [], minimum: 0))
                from meshes in faces.MapM(static face => Scopes.Acquired(Calls.Many(() => Mesh.CreateFromBrep(face, MeshingParameters.FastRenderMesh) ?? [], minimum: 0)))
                from facing in meshes.Flatten().Filter(static mesh => mesh.Faces.Count > 0 && (mesh.Normals.Count > 0 || mesh.Normals.ComputeNormals())).MapM(mesh => IO.lift(() => {
                    Vector3f toward = mesh.Normals[0];
                    bool turned = Vector3.Dot(new Vector3(toward.X, toward.Y, toward.Z), end.Out) < 0f;
                    ignore(turned ? fun(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true))() : unit);
                    return (SurfaceMeasurement.Body(mesh, Transform.Identity, _meters) with { Coordinates = default }, mesh.GetBoundingBox(accurate: false).Center);
                }))
                select facing)
            select closed.Flatten().Strict()).Bracket();

    private SceneShape Floor(SceneGround ground, HashMap<uint, Cover> covers)
        => ground.MaterialId.Bind(covers.Find).IfNone(Plain) switch {
            var cover => new(new SceneForm.Mesh(_levels((ground.Altitude, cover.Lies.Map(lies => lies.Repeat * ground.Laid)))), cover.Shown),
        };

    [Description("The ground as far as a person sees it. A whole number of repeats is left out of its places, which are single numbers")]
    private MeshBody Level((double Altitude, Option<Transform> Laid) ground) {
        const float Reach = 1000f;
        (Point3d middle, MeshBody level) = (new(_origin.X, _origin.Y, ground.Altitude), SurfaceMeasurement.Level(Reach));
        return level with {
            Origin = Metric(middle),
            Coordinates = ground.Laid.Map(laid => {
                Point3d start = laid * middle;
                Transform repeat = Transform.Translation(-double.Floor(start.X), -double.Floor(start.Y), 0d) * laid;
                return new CornerValues<Vector2>(MemoryMarshal.ToEnumerable(level.Positions).Select(corner => Repeated(repeat, middle + (new Vector3d(corner.X, corner.Y, 0d) / _meters))).ToArray(), level.Triangles);
            }).IfNone(default(CornerValues<Vector2>)),
        };
    }

    // --- [MATERIALS]

    private static Cover Plain() => Even(MaterialValues.Of(material_texel.Unformed));

    [Description("Rhino glows by shares of white, and a scene by candela")]
    private static Cover Even(MaterialValues values) {
        SceneMaterial.Even even = new(values.With(MaterialProperty.Emission, lane: 3, White * values.Texel.Values(MaterialProperty.Emission).W));
        return new(even, even);
    }

    private IO<Cover> Covered(uint id)
        => _start.Scene.Content(id).Bind(content => content.Material.Match(
            None: static () => IO.pure(Plain()),
            Some: material => ObjectForming.Saved(material).Bind(saved => saved.Match(
                Some: own => IO.lift(own.Maps.Stored).Bind(maps => Baked(maps, own.Channel)),
                None: () => IO.lift(() => MaterialFinish.Of(material)).Bind(finish => finish.Match(Some: Formed, None: () => ObjectForming.Even(_start.Document, material).Map(Even)))))));

    [Description("A wall's own maps in their unwrapped channel. The scene measures the coat heights of the mesh from the same rows it shades")]
    private IO<Cover> Baked(MaterialMaps maps, int channel) {
        ulong mask = toSeq(maps.Planes).Fold(0ul, static (bits, plane) => bits | plane.Property.Rows);
        SceneMaterial.Even shared = new(maps.Values);
        return mask is 0 ? IO.pure(new Cover(shared, shared))
            : from device in IO.lift(_library.Device.ToFin(Fault.Of(RhinoReason.Missing, nameof(IMTLDevice))))
              from texture in use(IO.lift(() => Rows(device)))
              from filled in IO.lift(() => Filled(texture, maps, mask)).OffMainThread
              let baked = new SceneMaterial.Baked(texture, mask, maps.Values) { Extent = maps.Pitch.Map(pitch => (pitch * maps.Extent.Width, pitch * maps.Extent.Height)) }
              select new Cover(baked, shared) { Lies = Some((channel, Transform.Identity)) };

        Fin<IMTLTexture> Rows(IMTLDevice device) {
            using MTLTextureDescriptor descriptor = new() {
                TextureType = MTLTextureType.k2DArray, PixelFormat = MTLPixelFormat.RGBA32Float, ArrayLength = (nuint)BitOperations.PopCount(mask),
                Width = (nuint)maps.Extent.Width, Height = (nuint)maps.Extent.Height, StorageMode = MTLStorageMode.Shared, Usage = MTLTextureUsage.ShaderRead,
            };
            return Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(RhinoReason.Failed, maps.Extent));
        }
    }

    private static unsafe Unit Filled(IMTLTexture texture, MaterialMaps maps, ulong mask) {
        material_texel shared = maps.Values.Texel;
        ReadOnlySpan<Vector4> values = MemoryMarshal.Cast<material_texel, Vector4>(MemoryMarshal.CreateReadOnlySpan(in shared, 1));
        int width = maps.Extent.Width;
        int height = maps.Extent.Height;
        using SpanOwner<Vector4> layer = SpanOwner<Vector4>.Allocate(width * height);
        nuint stride = (nuint)width * (nuint)sizeof(Vector4);
        for (ulong left = mask; left != 0; left &= left - 1) {
            int row = BitOperations.TrailingZeroCount(left);
            layer.Span.Fill(values[row]);
            foreach (PropertyPlane plane in maps.Planes) {
                int start = (int)plane.Property - (row * 4);
                for (int lane = int.Max(0, -start); lane < int.Min(plane.Property.Lanes, 4 - start); lane++) {
                    ReadOnlySpan2D<float> source = plane.Lane(lane).Span;
                    Span2D<Vector4> target = layer.Span.AsSpan2D(height, width);
                    for (int y = 0; y < height; y++) {
                        ReadOnlySpan<float> line = source.GetRowSpan(y);
                        Span<Vector4> pixels = target.GetRowSpan(y);
                        for (int x = 0; x < width; x++)
                            pixels[x][start + lane] = line[x];
                    }
                }
            }
            fixed (Vector4* first = layer.Span)
                texture.ReplaceRegion(MTLRegion.Create3D(0, 0, 0, width, height, 1), 0, (nuint)BitOperations.PopCount(mask ^ left), (nint)first, stride, stride * (nuint)height);
        }
        return unit;
    }

    private IO<Cover> Formed(MaterialFinish finish)
        => from design in DesignMaterial.Resolve(finish.Design, _start.Document)
           from repeat in IO.lift(() => finish.Projected(finish.Formed).Local(_start.Document))
           let whole = new SceneMaterial.Formed(design) { Extent = Some((finish.Formed, finish.Formed)), Texels = Some((uint)finish.Texels) }
           let waits = finish.Texels > Coarse && _start.Target is RenderTarget.Viewport { ForCapture: false }
           select new Cover(waits ? whole with { Texels = Some(Coarse) } : whole, whole with { Texels = Some(Mean) }) {
               Finer = Conversions.Present(waits, (SceneMaterial)whole), Lies = Some((finish.MappingChannel, repeat)),
           };

    // --- [LIGHT]

    private IO<Model> Relit(Model held, SceneChanges changes) {
        HashMap<RenderSettings.EnvironmentUsage, SceneEnvironment> environments = Edited(held.Environments, changes.Environments, static sky => Some(sky));
        bool skylit = changes.Skylight.Map(static sky => sky.Enabled).IfNone(held.Skylit);
        bool backdrop = changes.Settings.Map(static settings => settings.BackgroundStyle is BackgroundStyle.Environment).IfNone(held.Backdrop);
        HashMap<Guid, Func<float, SceneLamp>> lamps = Edited(Edited(held.Lamps, changes.Lights, row => Lamp(row.Light)), changes.DynamicLights.Map(static light => Some(light)), Lamp);
        Option<Func<float, SceneLamp>> sun = changes.Sun.Match(Some: Lamp, None: () => held.Sun);
        HashSet<SceneEnvironment> skies = toHashSet(environments.Values);
        return from pending in _skies.Exchange(static _ => [])
               from fresh in toSeq(pending.AsIterable()).MapM(row => Else(IO.lift(row.Value.Value), static () => Dark, nameof(RenderEnvironment))
                   .Ensuring(row.Value.Release).Map(light => (row.Key, light)))
               let around = held.Around.Filter((sky, _) => skies.Contains(sky)).AddOrUpdateRange(fresh)
               let seen = environments.Map(sky => around.Find(sky).IfNone(Dark))
               select held with {
                   Around = around,
                   Environments = environments,
                   Skylit = skylit,
                   Backdrop = backdrop,
                   Lamps = lamps,
                   Sun = sun,
                   Behind = changes.Settings.Map(static settings => settings.BackgroundStyle switch {
                       BackgroundStyle.Gradient => (new Color4f(settings.BackgroundColorTop), new Color4f(settings.BackgroundColorBottom)),
                       BackgroundStyle.SolidColor => (new Color4f(settings.BackgroundColorTop), new Color4f(settings.BackgroundColorTop)),
                       _ => (Color4f.Black, Color4f.Black),
                   }).IfNone(held.Behind),
                   Scene = held.Scene with {
                       Light = new SceneLighting(skylit ? seen.Find(RenderSettings.EnvironmentUsage.Skylighting).IfNone(Dark) : Dark, (sun.ToSeq() + toSeq(lamps.Values)).Map(lamp => lamp(held.Gamma)).Strict()) {
                           Reflection = seen.Find(RenderSettings.EnvironmentUsage.Reflection),
                           Background = backdrop ? seen.Find(RenderSettings.EnvironmentUsage.Background) : Some(Dark),
                           Unit = Some(UnitsNet.Length.FromMeters(1)), White = UnitsNet.Luminance.FromCandelasPerSquareMeter(White),
                       },
                   },
               };
    }

    [Description("A light as Raytraced weighs one of its kind: what falls on a surface that faces it a meter away, or for a tube what it gives off. Its light falls off with the square of the distance, whatever the light states")]
    private Option<Func<float, SceneLamp>> Lamp(Light light) {
        const float Facing = 3.2f;
        const float Panel = 4.3f;
        const float Tube = 10f;
        const float Least = 0.005f;
        (Color4f color, float intensity) = (new Color4f(light.Diffuse), (float)light.Intensity);
        (Vector3 at, float radius) = (Near(light.Location), (float)(light.Radius * _meters));
        Vector3 along = new((float)(light.Direction.X * _meters), (float)(light.Direction.Y * _meters), (float)(light.Direction.Z * _meters));
        Vector3 toward = Vector3.Normalize(along);
        (UnitsNet.Angle sun, UnitsNet.Angle ball) = (UnitsNet.Angle.FromDegrees(light.Radius / 2d), UnitsNet.Angle.FromRadians(double.Asin(double.Min(radius, 1d))));
        (Vector3 across, Vector3 up) = (Half(light.Width), Half(light.Length));
        Option<Func<Vector3, SceneLamp>> made = light switch { { IsSunLight: true } or { IsDirectionalLight: true } => Of(shone => EffectLamp.Facing(new Vector4(-toward, 0f), Facing * shone, sun)),
            { IsPointLight: true } => Of(shone => EffectLamp.Facing(new Vector4(at, 1f), Facing * shone, ball)),
            { IsSpotLight: true } => Spot(light.SpotAngleRadians, light.HotSpot),
            { IsRectangularLight: true } => Of(shone => new EffectLamp.Face(at + across + up, across, Vector3.Dot(Vector3.Cross(across, up), toward) < 0f ? -up : up, Panel / (4f * Vector3.Cross(across, up).Length()) * shone)),
            { IsLinearLight: true } => Of(shone => new EffectLamp.Tube(at, at + along, UnitsNet.Length.FromMeters(float.Max(across.Length(), Least)), Tube * shone)),
            _ => None,
        };
        return made.Filter(_ => light.IsEnabled && intensity > 0f).Map(lamp => (Func<float, SceneLamp>)(gamma => lamp(intensity * Linear(color, gamma))));

        Vector3 Half(Vector3d side) => new((float)(side.X * _meters / 2d), (float)(side.Y * _meters / 2d), (float)(side.Z * _meters / 2d));

        static Option<Func<Vector3, SceneLamp>> Of(Func<Vector3, EffectLamp> lamp) => Some<Func<Vector3, SceneLamp>>(shone => lamp(shone));

        Option<Func<Vector3, SceneLamp>> Spot(double angle, double hot) {
            float face = float.Max(radius, Least);
            return Of(shone => EffectLamp.Aimed(at, at + toward, new Vector2(2f * face), Facing / (float.Pi * face * face) * shone) with {
                Round = true,
                Beam = Some(UnitsNet.Angle.FromRadians(2d * angle)),
                Blend = (float)(1d - hot),
            });
        }
    }

    private static Vector3 Linear(Color4f color, float gamma) => Color4f.ApplyGamma(color, gamma) switch { var light => new(light.R, light.G, light.B) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRenderEngine {
    [Description("""
        A renderer for a display mode, which names it by its id. It shows each design as it forms, a wall with its own maps and relief where it rises, and other materials as even surfaces, under the sun, the sky and the lamps of the model, and gathers light while nothing changes.
        Rhino chooses the environment for skylight, reflections and the background independently. Clipping planes leave solids closed, also those in parts that wear different materials
        """)]
    public static RenderEngine Of(LocalizeStringPair caption, TimeProvider clock, Guid id, SceneSampling? sampling = null)
        => new(caption, clock, start => ModelScene.Open(start, sampling ?? SceneSampling.Moving)) { Viewport = new ViewportMode(id) };
}
