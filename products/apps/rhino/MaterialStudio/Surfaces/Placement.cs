using MaterialStudio.Delivery;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Placement {
    internal static Seq<Group<StudioState>> Groups { get; } = [
        DesignMaterial.Mapping.Under(StudioTools.Finished),
        new Group<StudioState>(
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Shape) with {
                Domain = static _ => new Domain<TextureMappingType>.Offered([TextureMappingType.None, TextureMappingType.BoxMapping,
                    TextureMappingType.PlaneMapping, TextureMappingType.SurfaceParameters, TextureMappingType.OcsMapping]),
            }) with {
                Name = "Mapping",
                Face = static (_, shape) => new Item<TextureMappingType>(shape switch {
                    TextureMappingType.None => "As it is",
                    TextureMappingType.BoxMapping => "Box",
                    TextureMappingType.PlaneMapping => "Planar",
                    TextureMappingType.SurfaceParameters => "Surface",
                    TextureMappingType.OcsMapping => "OCS",
                    _ => StateShape.Worded(shape.ToString()),
                }),
                Shown = static state => state.HasMaps,
                Help = "Box and planar mapping start at the point you pick. A face takes its own channel.",
            },
            Row.Of(static (StudioState state) => state.Bench.SizesAtPick) with {
                Name = "Size with a second point",
                Shown = static state => state.HasMaps && new MaterialPlacement(state.Bench.Shape).IsMeasured,
            },
            Row.Run<StudioState>("Pick a Face", static state => Picked(state, face: true)),
            Row.Run<StudioState>("Pick an Object", static state => Picked(state, face: false))) { Name = "Place by picking" },
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.ReplacesFaces) with {
                Name = "Replace per-face materials",
                Help = "When whole objects take the material, clear the materials set on their faces.",
            },
            Row.Run<StudioState>("Current Layer", static state => Layers.Table.Current(state.Document).Bind(layer =>
                state.Assign(new MaterialTarget.ByLayer(new ComponentRef<Layer>.ById(layer.Id))))) with {
                Help = "Objects that take their material from the layer follow.",
            },
            Row.Run<StudioState>("Ground Plane", static state => state.Assign(new MaterialTarget.Ground())),
            Row.Run<StudioState>("Displace Object Mesh", static state => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                .Map(finish => MaterialBake.Of(finish, MaterialDetail.Resting, Some(state.Document))
                    .Bind(bake => bake.Displace(state.Document, finish, state.Selected.Map(static row => row.Target.Object).Distinct().Strict())))) with {
                Shown = static state => state.Finish.Exists(static finish => !finish.Displacement) && !state.Selected.IsEmpty
                    && state.Selected.ForAll(static row => !row.Target.Face.IsSet),
                Help = "Apply the height map to whole objects, in every display mode.",
            },
            Row.Run<StudioState>("Assign a Baked Copy", MaterialFiles.BakedCopy) with {
                Shown = static state => state.Finish.IsSome && !state.Selected.IsEmpty,
                Help = "A Physically Based material that keeps its source design.",
            },
            Row.Run<StudioState>("Texture Mapping in Rhino", static state => new HostPanel(Rhino.UI.PanelIds.ObjectProperties).Show(state.Document)) with {
                Shown = static state => !state.Selected.IsEmpty,
            }) { Name = "Elsewhere" },
    ];

    // --- [HANDLES]

    internal static Widget Model(WidgetState<StudioState> state)
        => (from session in state.Session
            where !session.Hidden && session.Panel != PanelState.Closed && session.Tool == StudioTools.Place
            let studio = state.Value
            where !studio.Bench.Original && studio.Finish.Exists(static finish => !finish.IsMapped)
            from surface in studio.Selected.Head
            from frame in surface.Target.Frame(state.Document)
            let width = state.Of(StudioTools.Finished.Lift(DesignMaterial.RepeatWidth.Member))
            let turn = state.Of(StudioTools.Finished.Lift(DesignMaterial.Rotation.Member))
            let reach = Handles.Reach(width, turn, frame)
            let across = ScalarPoint.Polar(frame, width, turn)
            let up = (Scalar)turn + double.Pi / 2d
            let tile = new WidgetPart(new Primitive.Path(frame.Origin, across, across.Around(frame, width, up), ScalarPoint.Polar(frame, width, up)) {
                Closed = true,
            }) { Role = WidgetRole.Guide }
            select reach.Gripped(grip => grip with { Readout = Readout.Of($"{width}  ·  {turn}"), Tooltip = DesignMaterial.RepeatWidth.Help })
                + tile).IfNone(Widget.Empty);

    extension(MaterialPlacement placement) {
        private Widget Outline(DocumentUnits units)
            => placement.Width.Filter(_ => placement.IsMeasured).Map(length => (Length: length, Width: Quantities.As(length, units.Length), placement.Frame)).Map(row => new Widget(
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d), row.Frame.PointAt(row.Width, row.Width), row.Frame.PointAt(0d, row.Width)) {
                    Closed = true,
                }) { Role = WidgetRole.Guide },
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d)) {
                    End = DimensionStyle.ArrowType.OpenArrow,
                }) { Role = WidgetRole.Axis },
                new WidgetPart(new Primitive.Label(units.Format(row.Length), row.Frame.PointAt(row.Width / 2d, 0d)) {
                    Places = LabelPlace.Beside,
                }) { Role = WidgetRole.Readout })).IfNone(Widget.Empty);
    }

    // --- [PICKING]

    internal static IO<Unit> Sampled(StudioState state) => MainLoop.Turn >> Prompt.Of("Pick a surface whose material you want", new PointRequest()
        .OnFaces(hit => hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber), picked => IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
        .Bind(hit => new SurfaceTarget(hit.Object.Id, hit.Face).Material(state.Document))
        .Bind(material => StudioState.Picked(state.Document, material))).Ask(state.Document);

    private static IO<Unit> Picked(StudioState state, bool face) {
        TextureMappingType shape = (state.HasMaps, state.Bench.Shape, face) switch {
            (false, _, _) => TextureMappingType.None,
            (_, TextureMappingType.OcsMapping, true) => TextureMappingType.BoxMapping,
            _ => state.Bench.Shape,
        };
        bool Accept(FaceHit hit) => SurfaceTarget.Accepts(hit.Object) && hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber
            && (!face || SurfaceTarget.IsFace(hit.Face)) && (shape is TextureMappingType.None || (hit.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None);

        MaterialTarget On(FaceHit hit) => new MaterialTarget.Surfaces(new SurfaceTarget(hit.Object.Id, face ? hit.Face : ComponentIndex.Unset)) {
            Faces = state.Bench.ReplacesFaces ? RenderMaterial.AssignToSubFaceChoices.Remove : RenderMaterial.AssignToSubFaceChoices.Keep,
        };

        MaterialPlacement At(FaceHit hit) => new(shape) {
            Frame = hit.Plane.IfNone(hit.Frame),
            Width = state.Appearance.Bind(static held => held.Repeat)
                || Some(Quantities.From(hit.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.Length, state.Units.Length)),
        };

        IO<Unit> Show(Option<(MaterialTarget Target, MaterialPlacement Placement)> at) => state.Bring(bench => bench with { Pointed = at });

        return (from turn in MainLoop.Turn
                from picked in Prompt.Of(face ? "Pick a face for the material" : "Pick an object for the material", new PointRequest {
                    Handlers = [PointHandler.MouseMove(move => Show(move.Face.Filter(Accept).Map(hit => (On(hit), At(hit)))))],
                }.OnFaces(Accept).Previewed(move => move.Face.Filter(Accept).Map(hit => At(hit).Outline(state.Units)).IfNone(Widget.Empty))).Ask(state.Document)
                from hit in IO.lift(() => picked.Face.Filter(Accept).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                from placement in Sized(state, At(hit), next => Show(Some((On(hit), next))))
                from placed in state.Assign(On(hit), Some(placement))
                select unit).Ensuring(Show(None)).OnMainThread;
    }

    private static IO<MaterialPlacement> Sized(StudioState state, MaterialPlacement start, Func<MaterialPlacement, IO<Unit>> show) {
        Option<MaterialPlacement> To(Point3d point) => start.Spanning(point, state.Units.Length, state.Units.Tolerances.Absolute);
        return (state.Bench.SizesAtPick && start.IsMeasured) switch {
            true => Prompt.Of("Pick the far end of one repeat, or press Enter for the current size", new PointRequest {
                Base = Some(start.Frame.Origin),
                Default = start.Width.Map(width => start.Frame.PointAt(Quantities.As(width, state.Units.Length), 0d)),
                Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(start.Frame)), ProjectsSnaps = true },
                Handlers = [PointHandler.MouseMove(move => To(move.At).Map(show).IfNone(unitIO))],
            }.Previewed(move => To(move.At).Map(placement => placement.Outline(state.Units)).IfNone(Widget.Empty)), pick => IO.lift(() => To(pick.Point).ToFin(Fault.Of(RhinoReason.OutOfRange, pick.Point)))).Ask(state.Document),
            false => IO.pure(start),
        };
    }
}
