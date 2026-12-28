using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ControlEditor {
    private const int Texels = 512;
    private const int Alone = 4;
    private const double Strong = 4d;

    private static readonly ColorScale s_marked = new ColorScale.Continuous(Scale.Free.Within(1d, Strong), new ColorRamp.Smooth([
        new RampStop(Marked(0.25d), Fraction.MinValue), new RampStop(Marked(0.7d), Fraction.MaxValue),
    ]) { Under = Marked(0d) });

    internal static Group<StudioState> Controls { get; } = new() {
        Shown = static state => state.Finish.IsSome,
        Content = static (snapshot, words) => (from state in snapshot.Targets.Head
                                               where state.Finish.IsSome
                                               select MaterialEditor.Of(MaterialGrouping.Subject, state.Measured.Measures)
                                                   .Under(StudioState.Designed).Content(snapshot, words)).IfNone([]),
    };

    private static Unicolour Marked(double alpha) => new(ColourSpace.Oklch, 0.72d, 0.19d, 200d, alpha);

    // --- [WALL]

    internal static Widget Model(WidgetState<StudioState> state) {
        (StudioState studio, Option<Key> hovered) = (state.Value, state.Hovered.Filter(_ => !state.Held));
        (Seq<SelectedSurface> formed, Seq<SelectedSurface> shared) = studio.Selected.Partition(static row => row.IsFormed);
        return (from finish in studio.Finish
                where !studio.Selected.IsEmpty && !studio.Bench.Original && (state.Session.Shows(StudioTools.Edit) || state.Session.Shows(StudioTools.Graph)) && DesignMaterial.Forming.IsSucc
                let place = hovered.Bind(key => Place(finish.Design, key))
                select (shared.IsEmpty ? Widget.Empty : Widget.Deferred((nameof(Probe), finish.Formed), Probe(studio.Document, finish), probe =>
                        Widget.Deferred((shared.Map(static row => (row.Target, row.Revision)).Strict(), finish.MappingChannel, finish.Projected(finish.Formed)), Laid(studio, finish, shared.Strict()),
                            meshes => Acting(studio, finish, place, probe, meshes, repeats: true), requiredForPresentation: false), requiredForPresentation: false))
                    + Monoid.combine(formed.Take(Alone).Map(wall => Widget.Deferred((nameof(ObjectForming), wall.Target, wall.Revision, finish.Formed), Own(studio, finish, wall),
                        own => Acting(studio, finish, place, own.Probe, [own.Mesh], repeats: false), requiredForPresentation: false)).Strict())).IfNone(Widget.Empty);
    }

    private static Widget Acting(StudioState studio, MaterialFinish finish, Option<string> place, InfluenceProbe probe, Seq<Mesh> meshes, bool repeats)
        => place.Map(at => Widget.Deferred((finish.Design, at), Shown(studio.Document, meshes, repeats, DesignMaterial.Resolve(finish.Design, Some(studio.Document)).Bind(design => probe.Rest(design, at))
            | @catch(RhinoResults.NotCancelled, static _ => IO.pure(Option<MaterialInfluence>.None))), requiredForPresentation: false)).IfNone(Widget.Empty);

    private static IO<(InfluenceProbe Probe, Mesh Mesh)> Own(StudioState studio, MaterialFinish finish, SelectedSurface wall)
        => from reached in new MaterialTarget.Surfaces(wall.Target).Reached(studio.Document)
           from surface in IO.lift(reached.Head.ToFin(Fault.Of(RhinoReason.Missing, wall.Target)))
           from forming in Building.Forming(studio.Document)
           from own in forming.Influence(studio.Document, surface, finish, Texels)
           select own;

    private static Option<string> Place(MaterialDesign design, Key hovered) {
        Seq<Key> segments = new Key.Path([hovered]).Segments;
        return segments.Zip(segments.Tail).Rev().Choose(pair => pair is (Key.Named { Name: var step }, Key.Named { Name: var path })
            && design.Step(step).Exists(held => held.Lanes(path).IsSome) ? Some($"{step}.{path}") : None).Head;
    }

    private static IO<Seq<Mesh>> Laid(StudioState studio, MaterialFinish finish, Seq<SelectedSurface> walls)
        => new MaterialTarget.Surfaces(walls.Map(static row => row.Target).Strict()).Reached(studio.Document).Bind(reached => reached.MapM(surface =>
            finish.Repeated(studio.Document, [surface]) | @catch(static error => error.HasReason(RhinoReason.Missing), static _ => IO.pure(Seq<Mesh>())))).Map(static meshes => meshes.Flatten().Strict());

    private static IO<InfluenceProbe> Probe(RhinoDoc doc, MaterialFinish finish)
        => (from design in DesignMaterial.Resolve(finish.Design, Some(doc))
            from forming in IO.lift(static () => DesignMaterial.Forming)
            from library in forming.Library(design)
            from extent in IO.lift(PixelExtent.Validated(Texels, Texels))
            from program in use(library.Compile(design))
            from raster in use(program.Raster(finish.Tile(extent)))
            from probe in use(() => new InfluenceProbe(raster))
            select probe).OffMainThread;

    private static IO<Widget> Shown(RhinoDoc doc, Seq<Mesh> meshes, bool repeats, IO<Option<MaterialInfluence>> found)
        => from held in found
           from acts in held.Traverse(influence => use(() => influence)).As()
           from marked in acts.Filter(static influence => !influence.IsEmpty).Traverse(influence =>
               from drawn in new MeasuredTexture(influence.Values(), s_marked) { Placement = Some<Action<SimulatedTexture>>(laid => laid.Repeating = repeats) }.On(meshes.Map(static GeometryBase (mesh) => mesh))
               from shown in new ViewConduit(doc) { Graphics = Atom(Seq<Graphic>(new Graphic.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, [drawn]))) }.Enable()
               select unit).As()
           select Widget.Empty;
}
