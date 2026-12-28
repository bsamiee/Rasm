using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.SubDs;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("An end of a curve, a side of a surface, or whichever of them is nearest a point")]
public readonly union BoundarySide(CurveEnd, IsoStatus, Point3d);

[Description("How far a shape goes on: a length, which cuts back below 0, a point, the first of some shapes it meets, along a surface, or the parameters it covers afterwards")]
public readonly union ExtensionReach(double, Point3d, Seq<GeometryBase>, Surface, Interval, (Option<Interval> U, Option<Interval> V));

[Description("A direction, a path, a point where every line ends, or a move of the parts themselves")]
public readonly union ExtrusionPath(Vector3d, Curve, Point3d, Transform);

[Description("A control point by its number, or by both on a surface. A mesh and a SubD take a vertex as Rhino picks it too")]
public readonly union ControlPointIndex(int, (int U, int V), ComponentIndex);

[Description("What an edit made, with what Rhino tells of it")]
public sealed record EditShapes(params Seq<GeometryBase> Values) : Shapes<GeometryBase>(Values) {
    [Description("Parts the edit added, such as the walls of a thickened mesh")]
    public Seq<ComponentIndex> Added { get; init; }

    public Seq<ComponentIndex> Moved { get; init; }

    [Description("Where each part of the shape went, complete where Rhino names every one")]
    public Option<(bool Complete, Seq<(ComponentIndex Source, ComponentIndex Target)> Pairs)> Correspondence { get; init; }

    public Option<uint> Affected { get; init; }

    [Description("Rounded sheets of an offset that joined no solid")]
    public Seq<Brep> Blends { get; init; }

    public Seq<Brep> Walls { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Blends, .. Walls];
}

[Description("""
    A change to one shape of any kind. Parts are named by Rhino's component index, as a pick, a ray and a closest point answer it.
    An extrusion, a surface and a SubD are changed as the solid of the same shape where Rhino has no way of their own, and what Rhino cannot do for a kind is refused by the names of both
    """)]
public closed record GeometryEdit : ISingleOperation<GeometryBase, GeometryBase> {

    // --- [KINDS]

    internal virtual bool SelfContained => true;

    internal virtual Option<Step<Curve>> OnCurve(Conditions conditions) => None;

    internal virtual Option<Step<Surface>> OnSurface(Conditions conditions) => None;

    internal virtual Option<Step<Brep>> OnBrep(Conditions conditions) => None;

    internal virtual Option<Step<Mesh>> OnMesh(Conditions conditions) => None;

    internal virtual Option<Step<PointCloud>> OnCloud(Conditions conditions) => None;

    internal virtual Option<Func<SubDStage, IO<EditShapes>>> OnSubD => None;

    internal virtual IO<GeometryBase> Changed(Conditions conditions, GeometryBase subject)
        => (subject switch {
            Curve curve => OnCurve(conditions).Map(step => Applied(step, curve)),
            Mesh mesh => OnMesh(conditions).Map(step => Applied(step, mesh)),
            PointCloud cloud => OnCloud(conditions).Map(step => Applied(step, cloud)),
            Brep brep => OnBrep(conditions).Map(step => Applied(step, brep)) || OnSurface(conditions).Filter(_ => brep.IsSurface).Map(step => Sheeted(step, brep.Faces[0])),
            SubD subd => OnSubD.Map(edit => edit(new SubDStage(this, subd, conditions, Report: false)).Map(static made => made.Values[0])) || Lowered(conditions, subject),
            Extrusion { IsCappedAtBottom: false, IsCappedAtTop: false, ProfileCount: 1 } wall =>
                Lowered(conditions, subject) || OnSurface(conditions).Map(step => Through(Calls.Of<Surface>(wall.ToNurbsSurface), step).Map(static GeometryBase (made) => made)),
            Surface surface and not (Extrusion or BrepFace) => OnSurface(conditions).Map(step => Applied(step, surface)) || Lowered(conditions, subject),
            Surface => Lowered(conditions, subject),
            _ => None,
        }).IfNone(() => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, (this, subject.ObjectType))));

    private Option<IO<GeometryBase>> Lowered(Conditions conditions, GeometryBase subject)
        => OnBrep(conditions).Map(step => Through(new BrepConversion().Run(conditions, subject), step).Map(static GeometryBase (made) => made));

    private static IO<GeometryBase> Applied<T>(Step<T> step, T subject) where T : GeometryBase => step.Run(subject).Map(static GeometryBase (made) => made);

    private static IO<T> Through<T>(IO<T> lowered, Step<T> step) where T : GeometryBase
        => Scopes.Transfer(lowered, held => step.Run(held).Bind(made => ReferenceEquals(made, held) ? IO.pure(made) : IO.lift(held.Dispose).Map(_ => made)));

    private static IO<GeometryBase> Sheeted(Step<Surface> step, BrepFace face)
        => Scopes.Acquired(Through(Calls.Of(face.DuplicateSurface), step))
            .Bind(surface => Scopes.Transfer(Calls.Of(surface.ToBrep), made => when(face.OrientationIsReversed, IO.lift(made.Flip)).As().Map(GeometryBase (_) => made))).Bracket();

    // --- [RUNS]

    [Description("The edit as one step of a change to a document")]
    public Step<GeometryBase> Stepped(Conditions conditions) => new(subject => Changed(conditions, subject), this);

    internal virtual Seq<Step<GeometryBase>> Steps(Conditions conditions) => [Stepped(conditions)];

    internal virtual IO<Seq<Step<GeometryBase>>> Prepared(Conditions conditions) => IO.lift(() => Steps(conditions));

    public IO<GeometryBase> Run(Conditions conditions, GeometryBase subject)
        => from token in cancelToken
           from steps in IO.lift(() => Steps(conditions.Until(token)))
           from edited in SelfContained
               ? Operations.Abandonable(Seq(subject), held => Operations.Edited(held[0], steps),
                   owned: held => (EditStage.Geometry<GeometryBase>() with { Copy = IO.pure, Unchanged = static (_, _) => false }).Apply(held[0], steps))
               : Operations.Edited(subject, steps)
           select edited;

    [Description("Hands the shape on as the kind asked for, or refuses another one")]
    public IO<T> Run<T>(Conditions conditions, GeometryBase subject) where T : GeometryBase => Scopes.Transfer(Run(conditions, subject), made => IO.lift(Conversions.Cast<T>(made, this)));

    [Description("Prepares the edit once for every shape")]
    public virtual IO<Shapes<T>> Run<T>(Conditions conditions, Seq<T> subjects) where T : GeometryBase
        => Prepared(conditions).Bind(steps => Operations.Copies<GeometryBase>([.. subjects], [steps])).Bind(static made => made.Cast<T>()).Bracket();

    [Description("Answers what Rhino tells of the edit beside the shape: the parts it added, and where each other one went")]
    public IO<EditShapes> Tracked(Conditions conditions, GeometryBase subject) {
        return SelfContained ? Operations.Abandonable(Seq(subject), Reporting) : Operations.Detached(Seq(subject), Reporting);

        IO<EditShapes> Reporting(Seq<GeometryBase> held) => Reported(conditions, held[0]).IfNone(() => Run(conditions, held[0]).Map(static made => new EditShapes(made)));
    }

    internal virtual Option<IO<EditShapes>> Reported(Conditions conditions, GeometryBase subject)
        => subject is SubD subd
            ? OnSubD.Map(edit => EditStage.Geometry<SubD>().Apply(subd, copy => edit(new SubDStage(this, copy, conditions, Report: true))).Map(static outcome => outcome.Result))
            : None;

    // --- [STEPS]

    private protected Step<T> Modified<T>(Func<T, T?> change, Seq<GeometryBase> guides = default, [CallerArgumentExpression(nameof(change))] string expression = "") where T : GeometryBase
        => new(staged => Calls.OnGeometry(guides, Calls.Of(() => change(staged), expression))
            | @catch(static error => error.IsExceptional && !error.WasCancelled, error => IO.fail<T>(Fault.Of(RhinoReason.Declined, this, inner: error))), this);

    private protected Step<T> Refused<T>(RhinoReason reason) where T : GeometryBase => Step.Then<T>(_ => IO.fail<T>(Fault.Of(reason, this)));

    private protected static Step<Surface> OnNurbs(Func<NurbsSurface, IO<Unit>> change)
        => Step.Then<Surface>(surface => surface.Nurbs.Bind(nurbs => change(nurbs).Map(Surface (_) => nurbs)).BracketFail());

    private protected static Seq<SurfaceDirection> Along(Option<SurfaceDirection> stated) => stated.Match(static direction => Seq(direction), static () => toSeq(SurfaceDirection.Items));

    private protected static Fin<Seq<int>> Named(GeometryBase subject, ComponentIndexType kind, Seq<ComponentIndex> parts)
        => Calls.Each(parts, (part, at) => Fault.Unless(part.ComponentIndexType == kind, RhinoReason.Mismatched, (part, kind), at).Map(_ => part.Index)).Bind(held => subject.Within(kind, held));

    private static unsafe Step<T> Fitted<T, TSource>(Tolerances tolerances, rhino_fit_kind kind, Func<T, IO<TSource>> input) where T : GeometryBase where TSource : T
        => Step.Then<T>(staged => input(staged).Bind(source => IO.lift(() => {
            Fin<T> result = Native.Geometry<T>(kind, made => ModelingNative.rhino_fit_create(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(source), kind, tolerances.Absolute, (ON_Geometry**)made), source);
            return kind is rhino_fit_kind.straighten ? result.Found.Map(fit => fit.IfNone(staged)) : result;
        })).Bracket());

    // --- [WITHOUT_SETTINGS]

    [Description("Makes a curve a polyline and a surface a plane where the tolerance allows it")]
    public static GeometryEdit Linearize { get; } = new Plain(nameof(Linearize)) {
        Curves = Some(static (Conditions conditions) => Fitted<Curve, NurbsCurve>(conditions.Tolerances, rhino_fit_kind.polyline, static curve => curve.Nurbs)),
        Surfaces = Some(static (Conditions conditions) => Fitted<Surface, NurbsSurface>(conditions.Tolerances, rhino_fit_kind.linearize, static surface => surface.Nurbs)),
    };

    public static GeometryEdit Straighten { get; } = new Plain(nameof(Straighten)) {
        Surfaces = Some(static (Conditions conditions) => Fitted<Surface, Surface>(conditions.Tolerances, rhino_fit_kind.straighten, IO.pure)),
        Breps = Some(static (Conditions conditions) => Fitted<Brep, Brep>(conditions.Tolerances, rhino_fit_kind.straighten, IO.pure)),
    };

    private sealed record Plain(string Name) : GeometryEdit {
        internal Option<Func<Conditions, Step<Curve>>> Curves { get; init; }

        internal Option<Func<Conditions, Step<Surface>>> Surfaces { get; init; }

        internal Option<Func<Conditions, Step<Brep>>> Breps { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Curves.Map(steps => steps(conditions));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions) => Surfaces.Map(steps => steps(conditions));

        internal override Option<Step<Brep>> OnBrep(Conditions conditions) => Breps.Map(steps => steps(conditions));

        public override string ToString() => Name;
    }

    // --- [MENDING]

    [Description("Mends a shape that isn't valid, a mesh by drawing it again")]
    public sealed record Repair : GeometryEdit {
        public bool PreserveTexture { get; init; } = true;

        public bool PreserveColors { get; init; } = true;

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Step.Of<Curve>(curve => curve.Repair(conditions.Tolerances.Absolute));

        internal override Option<Step<Brep>> OnBrep(Conditions conditions) => Step.Of<Brep>(brep => brep.Repair(conditions.Tolerances.Absolute));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions) => Modified<Mesh>(mesh => Mesh.RebuildMesh(mesh, PreserveTexture, PreserveColors));
    }

    // --- [EXTENT]

    [Description("Extends a curve at an end or a surface at a side. Both ends or every open side go on where none is named")]
    public sealed record Extend(ExtensionReach To) : GeometryEdit {
        public Option<BoundarySide> At { get; init; }

        public CurveExtensionStyle Style { get; init; } = CurveExtensionStyle.Smooth;

        internal override bool SelfContained => To is not (Seq<GeometryBase> or Surface);

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => To switch {
                Interval { IsIncreasing: true } domain => Step.Then<Curve>(curve => Interval.FromUnion(curve.Domain, domain) is var reach && reach != curve.Domain
                    ? Scopes.Transfer(Calls.Of(() => curve.Extend(reach)), extended => (reach == domain ? unitIO : Calls.Accepted(() => extended.TrimInterval(domain))).Map(_ => extended))
                    : Calls.Accepted(() => curve.TrimInterval(domain)).Map(_ => curve)),
                Interval domain => Modified<Curve>(curve => curve.Trim(domain)),
                ValueTuple<Option<Interval>, Option<Interval>> => None,
                null => Refused<Curve>(RhinoReason.Missing),
                double or Point3d or Seq<GeometryBase> or Surface => Step.Then<Curve>(curve => IO.lift(() => Ended(curve)).Bind(end => Reached(end).Run(curve))),
            };

        private Step<Curve> Reached(CurveEnd end)
            => To switch {
                double length when length < 0d => Modified<Curve>(curve => curve.Trim(end, -length)),
                double length => Modified<Curve>(curve => curve.Extend(end, length, Style)),
                Point3d at => Modified<Curve>(curve => curve.Extend(end, Style, at)),
                Seq<GeometryBase> geometry => Modified<Curve>(curve => curve.Extend(end, Style, geometry), geometry),
                Surface surface => Modified<Curve>(curve => surface is BrepFace face ? curve.ExtendOnSurface(end, face) : curve.ExtendOnSurface(end, surface), [surface]),
                Interval or ValueTuple<Option<Interval>, Option<Interval>> or null => Refused<Curve>(RhinoReason.Unsupported),
            };

        private Fin<CurveEnd> Ended(Curve curve)
            => At.Match<Fin<CurveEnd>>(
                Some: side => side switch {
                    CurveEnd end => end,
                    Point3d near => near.DistanceTo(curve.PointAtStart) < near.DistanceTo(curve.PointAtEnd) ? CurveEnd.Start : CurveEnd.End,
                    IsoStatus or null => Fault.Of(RhinoReason.Mismatched, (side, curve.ObjectType)),
                },
                None: static () => CurveEnd.Both);

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => To switch {
                double length => Step.Then<Surface>(surface => IO.lift(() => Sides(surface)).Bind(sides => EditStage.InPlace<Surface>().Apply(surface,
                    sides.Map(side => Modified<Surface>(held => held.Extend(side, length, Style is CurveExtensionStyle.Smooth))).Strict()))),
                ValueTuple<Option<Interval>, Option<Interval>>(var u, var v) => Step.Then<Surface>(surface =>
                    from spans in IO.lift(() => Seq((Axis: 0, Kept: u.IfNone(surface.Domain(0))), (Axis: 1, Kept: v.IfNone(surface.Domain(1)))))
                    from reached in Calls.Accepted(() => spans.ForAll(span => surface.Domain(span.Axis).IncludesInterval(span.Kept)
                        || surface.Extend(span.Axis, Interval.FromUnion(surface.Domain(span.Axis), span.Kept))))
                    from kept in spans.ForAll(span => surface.Domain(span.Axis) == span.Kept) ? IO.pure(surface) : Calls.Of(() => surface.Trim(spans[0].Kept, spans[1].Kept))
                    select kept),
                Point3d or Seq<GeometryBase> or Surface or Interval or null => None,
            };

        private Fin<Seq<IsoStatus>> Sides(Surface surface)
            => At.Match<Fin<Seq<IsoStatus>>>(
                Some: side => side switch {
                    IsoStatus stated => Seq(stated),
                    Point3d near => surface.Parameter(near).Map(at => (U: surface.Domain(0).NormalizedParameterAt(at.X), V: surface.Domain(1).NormalizedParameterAt(at.Y)))
                        .Map(static at => Seq(Seq((Side: IsoStatus.West, Away: at.U), (Side: IsoStatus.East, Away: 1d - at.U), (Side: IsoStatus.South, Away: at.V), (Side: IsoStatus.North, Away: 1d - at.V))
                            .MinBy(static row => row.Away).Side)),
                    CurveEnd or null => Fault.Of(RhinoReason.Mismatched, (side, surface.ObjectType)),
                },
                None: () => Seq((Axis: 0, Side: IsoStatus.West), (Axis: 0, Side: IsoStatus.East), (Axis: 1, Side: IsoStatus.South), (Axis: 1, Side: IsoStatus.North))
                    .Filter(row => !surface.IsClosed(row.Axis)).Map(static row => row.Side).Strict());
    }

    [Description("""
        Moves a shape along its own normal, as a sheet or as the solid between both places. A flat curve moves inside its plane, and CurveOffset takes any other.
        Tracked answers every sheet, and the walls of a mesh
        """)]
    public sealed record Offset(double Distance) : GeometryEdit {
        [Description("The one face of a solid that moves, in place of all")]
        public Option<ComponentIndex> Face { get; init; }

        public bool Solid { get; init; }

        public bool BothSides { get; init; }

        [Description("Lets the faces of a solid go on until they meet")]
        public bool Extends { get; init; } = true;

        public bool Shrinks { get; init; }

        [Description("Keeps the control points of the one face, without a tolerance")]
        public bool Loose { get; init; }

        [Description("Direction a mesh moves in, in place of its normals")]
        public Option<Vector3d> Direction { get; init; }

        [Description("Distances of a surface that differ, at its corners and inside")]
        public Seq<(GeometryAddress At, double Distance)> Varied { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => Solid || BothSides || Direction.IsSome ? None : Step.Then<Curve>(curve => curve.TryGetPlane(out Plane plane, conditions.Tolerances.Absolute)
                ? new CurveOffset.InPlane(plane, Distance).With(conditions, curve, static made => made.Only)
                : IO.fail<Curve>(Fault.Of(RhinoReason.Unsupported, (this, nameof(Curve.IsPlanar)))));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => (Solid || BothSides || Face.IsSome || Direction.IsSome, Varied.IsEmpty) switch {
                (true, _) => None,
                (_, true) => Modified<Surface>(surface => surface.Offset(Distance, conditions.Tolerances.Absolute)),
                _ => Step.Then<Surface>(surface =>
                    from places in IO.lift(() => Calls.Each(Varied, (row, index) => surface.Parameter(row.At, index).Map(at => (At: at, row.Distance))))
                    let corners = Seq((0d, 0d), (0d, 1d), (1d, 0d), (1d, 1d)).Map(corner => new Point2d(surface.Domain(0).ParameterAt(corner.Item1), surface.Domain(1).ParameterAt(corner.Item2))).Strict()
                    let raised = corners.Map(corner => places.Filter(row => row.At.EpsilonEquals(corner, RhinoMath.ZeroTolerance)).Last.Map(static row => row.Distance).IfNone(Distance)).Strict()
                    let inner = places.Filter(row => !corners.Exists(corner => row.At.EpsilonEquals(corner, RhinoMath.ZeroTolerance))).Strict()
                    from made in Calls.Of(() => inner.IsEmpty
                        ? surface.VariableOffset(raised[0], raised[1], raised[2], raised[3], conditions.Tolerances.Absolute)
                        : surface.VariableOffset(raised[0], raised[1], raised[2], raised[3], inner.Map(static row => row.At), inner.Map(static row => row.Distance), conditions.Tolerances.Absolute))
                    select made),
            };

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Varied.IsEmpty && Direction.IsNone ? Step.Then<Brep>(brep => Alone<Brep>(Shell.Thickened(conditions, this, brep))) : None;

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions) => Moves ? Step.Then<Mesh>(mesh => Alone<Mesh>(Walled(mesh))) : None;

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Moves && Direction.IsNone ? Some<Func<SubDStage, IO<EditShapes>>>(stage => Calls.Of(() => stage.Staged.Offset(Distance, Solid)).Map(static made => new EditShapes(made))) : None;

        internal override Option<IO<EditShapes>> Reported(Conditions conditions, GeometryBase subject)
            => subject switch {
                Mesh mesh when Moves => Walled(mesh),
                SubD subd when Moves && Direction.IsNone => Calls.Of(() => subd.Offset(Distance, Solid))
                    .Bind(made => new SubDStage(this, made, conditions, Report: true).Unmapped(unitIO, renewed: true)),
                Brep or Surface when Varied.IsEmpty && Direction.IsNone => BrepConversion.Scoped(subject).Bind(brep => Shell.Thickened(conditions, this, brep)).Bracket(),
                _ => None,
            };

        private bool Moves => !BothSides && Face.IsNone && Varied.IsEmpty;

        private IO<EditShapes> Walled(Mesh mesh)
            => from made in Calls.Of(() => (mesh.Offset(Distance, Solid, Conversions.Unset(Direction), out List<int> walls), walls))
               from turned in when(Solid, IO.lift(() => MeshEdit.Outward(made.Value))).As()
               select new EditShapes(made.Value) { Added = Conversions.Rows(made.Out).Map(static face => new ComponentIndex(ComponentIndexType.MeshFace, face)).Strict() };
    }

    [Description("""
        Carries a curve or parts of a shape along a direction or a path, or to a point. A curve becomes a sheet or a capped solid.
        Of a solid the faces named or one loop become a body, or its open edges where none is named. Of a mesh or a SubD the parts named move and draw walls behind them
        """)]
    public sealed record Extrude(ExtrusionPath By) : GeometryEdit {
        public Seq<ComponentIndex> Parts { get; init; }

        public bool Cap { get; init; } = true;

        public bool BothSides { get; init; }

        public Option<Taper> Taper { get; init; }

        [Description("Reads the move of a mesh in the directions of each part, the third along its normal")]
        public bool AlongNormals { get; init; }

        public bool EdgeFrames { get; init; }

        public bool KeepOriginalFaces { get; init; }

        public Option<MeshExtruderParameterMode> TextureCoordinates { get; init; }

        public Option<MeshExtruderParameterMode> SurfaceParameters { get; init; }

        public Option<MeshExtruderFaceDirectionMode> FaceDirection { get; init; }

        [Description("Moves the open edges of a SubD where they bound the parts named")]
        public bool BoundaryEdges { get; init; }

        public bool PermitNonManifold { get; init; }

        internal override bool SelfContained => By is not Curve;

        private Fin<Transform> Motion
            => By switch {
                Vector3d along => Transform.Translation(along),
                Transform move => move,
                Curve or Point3d or null => Fault.Of(RhinoReason.Unsupported, this),
            };

        private bool Straight => Taper.IsNone && !BothSides;

        internal override IO<GeometryBase> Changed(Conditions conditions, GeometryBase subject)
            => subject is not Curve profile ? base.Changed(conditions, subject) : BrepEdit.Outward(By switch {
                Vector3d direction when !direction.IsValid || direction.IsZero => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.OutOfRange, direction)),
                Vector3d direction when Straight => Sweep.Faced(() => Surface.CreateExtrusion(profile, direction)),
                Vector3d direction when Taper.IsNone => Scopes.Acquired(Operations.Edited(profile, Step.Transformed<Curve>(Transform.Translation(-direction))))
                    .Bind(start => Sweep.Faced(() => Surface.CreateExtrusion(start, 2d * direction))).Bracket(),
                Vector3d direction when !BothSides => Taper.ToSeq() switch {
                    [{ Reference.IsNone: true } taper] => Calls.Many(() => Brep.CreateFromTaperedExtrude(profile, direction.Length, direction / direction.Length,
                        taper.Base.IfNone(() => profile.PointAtStart), taper.Angle, taper.Corners, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
                    [{ Base.IsNone: true, Corners: ExtrudeCornerType.Sharp } taper] => Calls.Many(() => Brep.CreateFromTaperedExtrudeWithRef(
                        profile, direction / direction.Length, direction.Length, taper.Angle, taper.Reference.IfNone(Plane.Unset), conditions.Tolerances.Absolute)),
                    _ => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, Taper)),
                },
                Point3d apex when Straight => Sweep.Faced(() => Surface.CreateExtrusionToPoint(profile, apex)),
                Curve path when Straight => Calls.OnGeometry([path], Sweep.Faced(() => SumSurface.Create(profile, path))),
                Vector3d or Curve or Point3d or Transform or null => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, this)),
            }, Conversions.Present(Cap && profile.IsClosed, conditions.Tolerances.Absolute)).Bind(static pieces => new Shapes<Brep>(pieces).Only).Map(static GeometryBase (made) => made);

        internal override Option<Step<Brep>> OnBrep(Conditions conditions) => Straight ? Step.Then<Brep>(Bodied) : None;

        internal IO<Brep> Bodied(Brep brep)
            => By switch {
                Vector3d along => use(() => new LineCurve(Point3d.Origin, Point3d.Origin + along)).Bind(path => Bodied(brep, path)).Bracket(),
                Curve path => Calls.OnGeometry([path], Bodied(brep, path)),
                Point3d apex => (
                    from held in IO.lift(() => Named(brep, ComponentIndexType.BrepFace, Parts))
                    from face in IO.lift(held is [var only] ? only : brep.Faces.Count is 1 ? 0 : Fin.Fail<int>(Fault.Of(RhinoReason.Mismatched, (this, Faces: brep.Faces.Count))))
                    from alone in Scopes.Acquired(Calls.Of(() => brep.Faces[face].DuplicateFace(duplicateMeshes: false)))
                    from made in Scopes.Transfer(Calls.Of(() => alone.Faces[0].CreateExtrusionToPoint(apex)), BrepEdit.Outward)
                    select made).Bracket(),
                Transform or null => IO.fail<Brep>(Fault.Of(RhinoReason.Unsupported, this)),
            };

        private IO<Brep> Bodied(Brep brep, Curve path)
            => (from held in IO.lift(() => brep.Within(Parts))
                let loop = held.Find(static part => part.ComponentIndexType is ComponentIndexType.BrepLoop).Map(part => brep.Loops[part.Index])
                from stated in IO.lift(Fault.Unless(loop.IsSome ? held.Count is 1 : held.ForAll(static part => part.ComponentIndexType is ComponentIndexType.BrepFace), RhinoReason.Unsupported, Parts))
                let faces = loop.Map(static found => Seq(found.Face.FaceIndex)).IfNone(() => held.Map(static part => part.Index).Strict())
                from alone in faces.IsEmpty ? IO.pure(brep) : Scopes.Acquired(Calls.Of(() => brep.DuplicateSubBrep(faces)))
                from made in Scopes.Transfer(loop.Match(
                    Some: found => Calls.Of(() => alone.Faces[0].Loops[found.Face.Loops.TakeWhile(other => other.LoopIndex != found.LoopIndex).Count()].CreateExtrusion(path, Cap)),
                    None: () => Calls.Of(() => alone.CreateExtrusion(path, Cap))), BrepEdit.Outward)
                select made).Bracket();

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions) => Straight ? Step.Then<Mesh>(mesh => Alone<Mesh>(Walled(mesh))) : None;

        internal override Option<IO<EditShapes>> Reported(Conditions conditions, GeometryBase subject) => subject is Mesh mesh && Straight ? Walled(mesh) : base.Reported(conditions, subject);

        private IO<EditShapes> Walled(Mesh mesh) {
            return (from move in IO.lift(Motion)
                    from held in IO.lift(() => mesh.Within(Parts))
                    from extruder in use(() => new MeshExtruder(mesh, held) { Transform = move, UVN = AlongNormals, EdgeBasedUVN = EdgeFrames, KeepOriginalFaces = KeepOriginalFaces })
                    from configured in IO.lift(() => (
                            Chosen(TextureCoordinates, mode => extruder.TextureCoordinateMode = mode),
                            Chosen(SurfaceParameters, mode => extruder.SurfaceParameterMode = mode),
                            Chosen(FaceDirection, mode => extruder.FaceDirectionMode = mode))
                        .Apply(static (_, _, _) => unit).As())
                    from walled in (from result in Scopes.Captured(() => (Accepted: extruder.ExtrudedMesh(out Mesh moved, out List<ComponentIndex> map), Mesh: moved, Map: map),
                                        static answer => [answer.Mesh])
                                    from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, Parts))
                                    from moved in Calls.Of(() => result.Mesh)
                                    select new EditShapes(moved) {
                                        Moved = Conversions.Rows(result.Map),
                                        Added = Conversions.Rows(extruder.GetWallFaces()).Map(static face => new ComponentIndex(ComponentIndexType.MeshFace, face)).Strict(),
                                    }).BracketFail()
                    select walled).Bracket();

            static Fin<Unit> Chosen<T>(Option<T> mode, Action<T> set) where T : struct, Enum => mode.Traverse(static held => Conversions.Known(held)).As().Map(held => held.Iter(set));
        }

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Straight ? Some<Func<SubDStage, IO<EditShapes>>>(stage => IO.lift(Motion).Bind(move => stage.Applied(rhino_subd_edit_kind.extrude, new() {
                extrusion = new() { transform = move, boundary_edges = BoundaryEdges, permit_non_manifold = PermitNonManifold },
            }, Parts.Map(static part => (part, false))))) : None;
    }

    private static IO<T> Alone<T>(IO<EditShapes> made) where T : GeometryBase
        => made.Bind(static shapes => Scopes.Transfer(shapes.Only, static only => IO.lift(Conversions.Cast<T>(only))));

    // --- [PARAMETERS]

    [Description("A direction left out means both of a surface")]
    public sealed record Reparameterize(Interval Domain) : GeometryEdit {
        public Option<SurfaceDirection> Direction { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Step.Of<Curve>(curve => (curve.Domain = Domain) == curve.Domain);

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => Step.Write<Surface>(surface => IO.lift(Fault.Unless(Domain is { IsValid: true, IsIncreasing: true }, RhinoReason.OutOfRange, Domain))
                .Bind(_ => Calls.Accepted(() => Along(Direction).ForAll(axis => surface.SetDomain(axis.Index, Domain) && surface.Domain(axis.Index) == Domain))));
    }

    [Description("Moves the place where a closed curve, surface or face begins, by its parameter there or by a point")]
    public sealed record Seam(GeometryAddress At) : GeometryEdit {
        [Description("Direction the seam runs across, or the one that is closed")]
        public Option<SurfaceDirection> Direction { get; init; }

        public Option<ComponentIndex> Face { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => Step.Then<Curve>(curve => IO.lift(() => curve.Parameter(At)).Bind(t => Calls.Accepted(() => curve.ChangeClosedCurveSeam(t))).Map(_ => curve));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => Face.IsSome ? None : OnNurbs(nurbs => IO.lift(() => Placed(nurbs)).Bind(at => Calls.Accepted(() => nurbs.ChangeClosedSurfaceSeam(at.Axis, at.Parameter))));

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Then<Brep>(brep =>
                from face in IO.lift(() => Named(brep, ComponentIndexType.BrepFace, [Face.IfNone(new ComponentIndex(ComponentIndexType.BrepFace, 0))]).Map(held => brep.Faces[held[0]]))
                from at in IO.lift(() => Placed(face))
                from made in Calls.Of(() => Brep.ChangeSeam(face, at.Axis, at.Parameter, conditions.Tolerances.Absolute))
                select made);

        private Fin<(int Axis, double Parameter)> Placed(Surface surface) {
            SurfaceDirection axis = Direction.IfNone(() => surface.IsClosed(SurfaceDirection.U.Index) ? SurfaceDirection.U : SurfaceDirection.V);
            return (At is double at ? at : surface.Parameter(At).Map(uv => axis.Map(u: uv.X, v: uv.Y))).Map(parameter => (axis.Index, parameter));
        }
    }

    [Description("Brings the ends of a curve or two sides of a surface together where they are within the tolerance")]
    public sealed record Close : GeometryEdit {
        public Option<SurfaceDirection> Direction { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Step.Of<Curve>(curve => curve.MakeClosed(conditions.Tolerances.Absolute));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => OnNurbs(nurbs => Calls.Accepted(() => Along(Direction).ForAll(axis => nurbs.MakeClosed(axis.Index, conditions.Tolerances.Absolute))));
    }

    public sealed record Periodic : GeometryEdit {
        public bool Smoothed { get; init; } = true;

        public Option<SurfaceDirection> Direction { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Modified<Curve>(curve => Curve.CreatePeriodicCurve(curve, Smoothed));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => Step.Then<Surface>(surface => EditStage.InPlace<Surface>().Apply(surface,
                Along(Direction).Map(axis => Modified<Surface>(held => Surface.CreatePeriodicSurface(held, axis.Index, Smoothed))).Strict()));
    }

    [Description("Draws a curve or a surface again with this many control points. The second direction of a surface takes the same ones unless stated")]
    public sealed record Rebuild(int Points) : GeometryEdit, IDomains<Rebuild> {
        [Range(1, KnotChange.MaximumDegree)] public int Degree { get; init; } = 3;

        public Option<(int Points, int Degree)> Across { get; init; }

        [Description("Keeps the directions at the ends of a curve")]
        public bool PreserveTangents { get; init; } = true;

        public static Seq<DomainRule<Rebuild>> Domains { get; } = [DomainRule.Of(static (Rebuild held) => held.Points, static held => KnotChange.PointScale(held.Degree))];

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => Step.Then<Curve>(curve => IO.lift(Fault.Unless(KnotChange.Fits(Degree, Points), RhinoReason.OutOfRange, this))
                .Bind(_ => Calls.Of<Curve>(() => curve.Rebuild(Points, Degree, PreserveTangents))));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions) {
            (int points, int degree) = Across.IfNone((Points, Degree));
            return Step.Then<Surface>(surface => IO.lift(SurfaceForm.Degrees(Degree, degree, Points, points, limit: 1000))
                .Bind(_ => Calls.Of<Surface>(() => surface.Rebuild(Degree, degree, Points, points))));
        }
    }

    [Description("Draws a curve or a surface again with as few control points as the accuracy allows")]
    public sealed record Fit : GeometryEdit {
        public int Degree { get; init; } = 3;

        [Description("Degree of the second direction of a surface, where it differs")]
        public Option<int> Across { get; init; }

        public Option<double> Accuracy { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => Modified<Curve>(curve => curve.Fit(Degree, Accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => (Degree, Across.IfNone(Degree)) is ( >= 2 and <= KnotChange.MaximumDegree and var u, >= 2 and <= KnotChange.MaximumDegree and var v)
                ? Modified<Surface>(surface => surface.Fit(u, v, Accuracy.IfNone(conditions.Tolerances.Absolute)))
                : Refused<Surface>(RhinoReason.OutOfRange);
    }

    public sealed record Knots(KnotChange Change) : GeometryEdit {
        public Option<SurfaceDirection> Direction { get; init; }

        internal override bool SelfContained => Change is not KnotChange.Like;

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Step.Then<Curve>(curve => Change.Applied(conditions.Tolerances, curve));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions) => OnNurbs(nurbs => Along(Direction).IterM(axis => Change.Applied(nurbs, axis)));
    }

    // --- [POINTS]

    [Description("Pulls a curve or a surface at one place and lets the move fade out beside it")]
    public sealed record SoftMove(GeometryAddress At, Vector3d Delta, double Falloff) : GeometryEdit {
        [Description("Falloff in the second direction of a surface, where it differs")]
        public Option<double> Across { get; init; }

        public bool FixEnds { get; init; }

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => Step.Then<Curve>(curve => IO.lift(() => curve.Parameter(At)).Bind(t => Calls.Of(() => Curve.CreateSoftEditCurve(curve, t, Delta, Falloff, FixEnds))));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => Step.Then<Surface>(surface => IO.lift(() => surface.Parameter(At)).Bind(uv =>
                Calls.Of(() => Surface.CreateSoftEditSurface(surface, uv, Delta, Falloff, Across.IfNone(Falloff), conditions.Tolerances.Absolute, FixEnds))));
    }

    public sealed record ControlPoints(params Seq<(ControlPointIndex At, ControlChange Change)> Changes) : GeometryEdit {
        [Description("Computes the normals of a mesh around each vertex again")]
        public bool UpdateNormals { get; init; } = true;

        private Fin<Seq<(T At, ControlChange Change)>> Read<T>(GeometryBase subject, Func<ControlPointIndex, Option<T>> read)
            => Calls.Each(Changes, (row, index) => read(row.At).ToFin(Fault.Of(RhinoReason.Mismatched, (row.At, subject.ObjectType), index)).Map(at => (At: at, row.Change)));

        internal override Option<Step<Curve>> OnCurve(Conditions conditions)
            => Step.Then<Curve>(curve => IO.lift(() => Read<int>(curve, static at => at is int point ? Some(point) : None))
                .Bind(changes => curve.Nurbs.Bind(nurbs => ControlChange.Edited(changes,
                    at => Conversions.Within(at, nurbs.Points.Count).Map(_ => nurbs.Points[at]),
                    at => Conversions.Present(nurbs.Points.UVNDirectionsAt(at, out Vector3d u, out Vector3d v, out Vector3d n), (u, v, n)),
                    () => nurbs.IsRational || nurbs.Points.MakeRational(),
                    (at, point) => nurbs.Points.SetPoint(at, point.X, point.Y, point.Z, point.Weight)).Map(Curve (_) => nurbs)).BracketFail()));

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => OnNurbs(surface => IO.lift(() => Read<(int U, int V)>(surface, static at => at is ValueTuple<int, int>(var u, var v) ? Some((u, v)) : None)).Bind(changes => ControlChange.Edited(changes,
                at => Conversions.Within(at.U, surface.Points.CountU).Bind(_ => Conversions.Within(at.V, surface.Points.CountV)).Map(_ => surface.Points.GetControlPoint(at.U, at.V)),
                at => Conversions.Present(surface.Points.UVNDirectionsAt(at.U, at.V, out Vector3d u, out Vector3d v, out Vector3d n), (u, v, n)),
                () => surface.IsRational || surface.MakeRational(),
                (at, point) => surface.Points.SetControlPoint(at.U, at.V, point))));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Write<Mesh>(mesh =>
                from changes in IO.lift(() => Read<ComponentIndex>(mesh, static at => at switch {
                    int vertex => Some(new ComponentIndex(ComponentIndexType.MeshVertex, vertex)),
                    ComponentIndex { ComponentIndexType: ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex } vertex => Some(vertex),
                    _ => None,
                }))
                from held in IO.lift(() => mesh.Within(changes.Map(static row => row.At).Strict()))
                from moved in ControlChange.Moved(
                    changes.Bind(row => MeshEdit.VerticesAt(mesh, row.At).Map(at => (At: at, row.Change))).Strict(),
                    at => mesh.Vertices.Point3dAt(at),
                    (at, point) => Fault.Unless(mesh.Vertices.SetVertex(at, point.X, point.Y, point.Z, UpdateNormals), RhinoReason.Declined, at))
                select unit);

        internal override Option<Step<PointCloud>> OnCloud(Conditions conditions)
            => Step.Write<PointCloud>(cloud => IO.lift(() => Read<int>(cloud, static at => at switch {
                int point => Some(point),
                ComponentIndex { ComponentIndexType: ComponentIndexType.PointCloudPoint, Index: var point } => Some(point),
                _ => None,
            })).Bind(changes => ControlChange.Moved(changes,
                at => Conversions.Within(at, cloud.Count).Map(_ => cloud[at].Location), (at, point) => ignore(cloud[at].Location = point)).Map(unit)));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Some<Func<SubDStage, IO<EditShapes>>>(stage =>
                from changes in IO.lift(() => Read<uint>(stage.Staged, static at => at switch {
                    int vertex => Some(unchecked((uint)vertex)),
                    ComponentIndex { ComponentIndexType: ComponentIndexType.SubdVertex, Index: var vertex } => Some(unchecked((uint)vertex)),
                    ValueTuple<int, int> or ComponentIndex or null => None,
                }))
                from moved in ControlChange.Moved(changes,
                    id => Conversions.Required(stage.Staged.Vertices.Find(id), subject: id).Map(static vertex => vertex.ControlNetPoint),
                    (id, point) => Fault.Unless(stage.Staged.Vertices.Find(id).SetControlNetPoint(point, bClearNeighborhoodCache: false), RhinoReason.Declined, id))
                from edited in stage.Unchanged(when(moved > 0, IO.lift(stage.Staged.ClearEvaluationCache)).As())
                select edited with { Affected = moved });
    }

    [Description("Moves faces, edges or vertices and lets what joins them follow")]
    public sealed record Move(Seq<ComponentIndex> Parts, Transform By) : GeometryEdit {
        public Option<NodaTime.Duration> TimeLimit { get; init; }

        public bool MultipleThreads { get; init; } = true;

        [Description("Whether the control net or the surface of a SubD goes where it is moved to")]
        public SubDComponentLocation Location { get; init; } = SubDComponentLocation.ControlNet;

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Write<Brep>(brep => IO.lift(() => brep.Within(Parts)).Bind(held => Calls.Accepted(() => brep.TransformComponent(
                held, By, conditions.Tolerances.Absolute, TimeLimit.Map(static span => span.TotalSeconds).IfNone(0d), MultipleThreads))));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Write<Mesh>(mesh => IO.lift(() => Fault.Unless(By.IsValid, RhinoReason.Invalid, By).Bind(_ => mesh.Within(Parts)).Bind(held => held
                .Bind(part => part.ComponentIndexType switch {
                    ComponentIndexType.MeshVertex => Seq(mesh.TopologyVertices.TopologyVertexIndex(part.Index)),
                    ComponentIndexType.MeshTopologyVertex => Seq(part.Index),
                    ComponentIndexType.MeshTopologyEdge => mesh.TopologyEdges.GetTopologyVertices(part.Index) is var ends ? Seq(ends.I, ends.J) : [],
                    ComponentIndexType.MeshFace => toSeq(mesh.TopologyVertices.IndicesFromFace(part.Index)),
                    _ => [],
                }).Distinct().Bind(corner => toSeq(mesh.TopologyVertices.MeshVertexIndices(corner))).Strict()
                .FoldM(unit, (_, at) => Fault.Unless(
                    By * mesh.Vertices.Point3dAt(at) is var to && mesh.Vertices.SetVertex(at, to.X, to.Y, to.Z, updateNormals: true), RhinoReason.Declined, at)).As())));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Some<Func<SubDStage, IO<EditShapes>>>(stage => stage.Unchanged(
                from valid in IO.lift(Fault.Unless(By.IsValid && Location is not SubDComponentLocation.Unset && Enum.IsDefined(Location), RhinoReason.Invalid, (By, Location)))
                from held in IO.lift(() => stage.Staged.Within(Parts))
                from settled in when(Location is SubDComponentLocation.Surface, stage.Settled).As()
                from moved in IO.lift(() => stage.Staged.TransformComponents(held, By, Location))
                from cleared in when(moved > 0, IO.lift(stage.Staged.ClearEvaluationCache)).As()
                select cleared));
    }

    // --- [FACES]

    [Description("Turns a curve around, the normals of a surface, a solid, a mesh or a SubD to the other side, or those of the faces named")]
    public sealed record Flip : GeometryEdit {
        public Seq<ComponentIndex> Faces { get; init; }

        [Description("Direction of a surface that turns, which turns its normal")]
        public SurfaceDirection Direction { get; init; } = SurfaceDirection.U;

        public bool VertexNormals { get; init; } = true;

        public bool FaceNormals { get; init; } = true;

        public bool Winding { get; init; } = true;

        public bool NgonBoundaries { get; init; } = true;

        internal override Option<Step<Curve>> OnCurve(Conditions conditions) => Faces.IsEmpty ? Step.Of<Curve>(static curve => curve.Reverse()) : None;

        internal override Option<Step<Surface>> OnSurface(Conditions conditions)
            => Faces.IsEmpty ? Step.Of<Surface>(surface => surface.Reverse(Direction.Index, inPlace: true) is not null) : None;

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Write<Brep>(brep => Faces.IsEmpty
                ? IO.lift(brep.Flip)
                : IO.lift(() => Named(brep, ComponentIndexType.BrepFace, Faces).Map(held => held.Iter(face => brep.Faces[face].OrientationIsReversed ^= true))));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Faces.IsEmpty ? Step.Write<Mesh>(mesh => IO.lift(() => mesh.Flip(VertexNormals, FaceNormals, Winding, NgonBoundaries))) : None;

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Faces.IsEmpty ? Some<Func<SubDStage, IO<EditShapes>>>(static stage => stage.Unchanged(Calls.Accepted(stage.Staged.Flip))) : None;
    }

    [Description("Takes parts out of a shape, or all but them: faces of a solid or a mesh, any part of a SubD, points of a cloud")]
    public sealed record Delete(Seq<ComponentIndex> Parts) : GeometryEdit {
        [Description("Keeps the parts named and takes out every other one")]
        public bool Others { get; init; }

        [Description("Takes out the vertices of a mesh nothing uses any more")]
        public bool Compact { get; init; } = true;

        [Description("Joins what lies beside a deleted edge or vertex of a SubD, in place of leaving a hole")]
        public bool Dissolve { get; init; }

        public bool MarkDeletedFaceEdges { get; init; }

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Then<Brep>(brep => IO.lift(() => Named(brep, ComponentIndexType.BrepFace, Parts))
                .Bind(held => Calls.Of(() => brep.DuplicateSubBrep(Others ? held : Enumerable.Range(0, brep.Faces.Count).Except(held)))));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Then<Mesh>(mesh => IO.lift(() => Named(mesh, ComponentIndexType.MeshFace, Parts)).Bind(held => Others
                ? Calls.Of(() => Mesh.CreateFromFilteredFaceList(mesh, MeshEdit.Mask(mesh.Faces.Count, held)))
                : Calls.Accepted(() => toHashSet(held) is var faces && mesh.Faces.DeleteFaces(faces, Compact) == faces.Count).Map(_ => mesh)));

        internal override Option<Step<PointCloud>> OnCloud(Conditions conditions)
            => Step.Write<PointCloud>(cloud => IO.lift(() => Named(cloud, ComponentIndexType.PointCloudPoint, Parts))
                .Bind(held => CloudEdit.Removed(cloud, Others ? toSeq(Enumerable.Range(0, cloud.Count).Except(held)).Strict() : held)));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Some<Func<SubDStage, IO<EditShapes>>>(stage => stage.Unmapped(
                from held in IO.lift(() => stage.Staged.Within(Parts))
                let gone = Others ? toSeq(stage.Staged.Faces).Map(static face => face.ComponentIndex()).Filter(face => !held.Exists(face.Equals)).Strict() : held
                from deleted in Calls.Accepted(() => Dissolve ? stage.Staged.DissolveOrDeleteComponents(gone) > 0 : stage.Staged.DeleteComponents(gone, MarkDeletedFaceEdges))
                select deleted));
    }

    [Description("""
        Makes one face of those that lie in one plane: every pair of them where none is named, one face with its neighbors, or two.
        Two faces of a solid also join on one cylinder, and those of a mesh are named by the edge between them
        """)]
    public sealed record MergeFaces : GeometryEdit {
        public Seq<ComponentIndex> Parts { get; init; }

        public Option<double> Distance { get; init; }

        public Option<double> Angle { get; init; }

        internal override Option<Step<Brep>> OnBrep(Conditions conditions) {
            (double tolerance, double angle) = (Distance.IfNone(conditions.Tolerances.Absolute), Angle.IfNone(conditions.Tolerances.Angle));
            return Step.Write<Brep>(brep => IO.lift(() => Named(brep, ComponentIndexType.BrepFace, Parts)).Bind(faces => faces switch {
                [] => Calls.Accepted(() => brep.MergeCoplanarFaces(tolerance, angle)),
                [var only] => Calls.Accepted(() => brep.MergeCoplanarFaces(only, tolerance, angle)),
                [var first, var second] => Calls.Accepted(() => brep.MergeCoplanarFaces(first, second, tolerance, angle) || brep.MergeCylindricalFaces(first, second, tolerance, angle)),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, this)),
            }));
        }

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Write<Mesh>(mesh => IO.lift(() => Named(mesh, ComponentIndexType.MeshTopologyEdge, Parts)).Bind(edges => edges switch {
                [] => IO.lift(() => ignore(mesh.MergeAllCoplanarFaces(Distance.IfNone(conditions.Tolerances.Absolute), Angle.IfNone(conditions.Tolerances.Angle)))),
                [var edge] => Calls.Accepted(() => mesh.Faces.MergeAdjacentFaces(edge)),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, this)),
            }));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Parts.IsEmpty ? Some<Func<SubDStage, IO<EditShapes>>>(stage => stage.Unmapped(IO.lift(() => stage.Staged.MergeAllCoplanarFaces(
                Distance.IfNone(stage.Conditions.Tolerances.Absolute), Angle.IfNone(stage.Conditions.Tolerances.Angle))))) : None;
    }

    [Description("""
        Closes holes: the inner loops of a solid's faces, the open rims of a mesh and the closed boundaries of a SubD. All of them close where none is named, the outer rim of a sheet as well,
        so an open mesh or SubD states the longest. Openings between the faces of a solid are BrepEdit.CapHoles
        """)]
    public sealed record FillHoles : GeometryEdit {
        [Description("Loops of a solid, or an edge on each rim of a mesh or a SubD")]
        public Seq<ComponentIndex> Parts { get; init; }

        [Description("Length around the largest hole to close")]
        public Option<double> Longest { get; init; }

        public SubDPatchStyle Patch { get; init; } = SubDPatchStyle.Automatic;

        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;

        private Fin<Unit> Valid => Fault.Unless(Longest.ForAll(static length => length is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Longest);

        private bool Short(double length) => Longest.ForAll(longest => length <= longest);

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Parts.IsEmpty && Longest.IsNone
                ? Modified<Brep>(brep => brep.RemoveHoles(conditions.Tolerances.Absolute))
                : Step.Then<Brep>(brep =>
                    from valid in IO.lift(Valid)
                    from named in IO.lift(() => Named(brep, ComponentIndexType.BrepLoop, Parts).Bind(held => Calls.Each(held, (loop, at) => brep.Loops[loop].LoopType switch {
                        BrepLoopType.Inner => Fin.Succ(loop),
                        var type => Fault.Of(RhinoReason.Mismatched, (Loop: loop, Type: type), at),
                    })))
                    from holes in IO.lift(() => (Parts.IsEmpty ? toSeq(brep.Loops).Filter(static loop => loop.LoopType is BrepLoopType.Inner).Map(static loop => loop.LoopIndex) : named)
                        .Filter(loop => Short(brep.Loops[loop].Trims.Sum(static trim => trim.Edge?.GetLength() ?? 0d)))
                        .Map(static loop => new ComponentIndex(ComponentIndexType.BrepLoop, loop)).Strict())
                    from filled in holes.IsEmpty ? IO.pure(brep) : Calls.Of(() => brep.RemoveHoles(holes, conditions.Tolerances.Absolute))
                    select filled);

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Parts.IsEmpty && Longest.IsNone
                ? Step.Of<Mesh>(static mesh => mesh.IsClosed || mesh.FillHoles())
                : Step.Write<Mesh>(mesh =>
                    from edges in IO.lift(() => (Named(mesh, ComponentIndexType.MeshTopologyEdge, Parts), Valid).Apply(static (held, _) => held).As())
                    from holes in IO.lift(() => Rims(mesh, edges))
                    from token in cancelToken
                    from patches in holes.Map((hole, index) => (Hole: hole, Index: index))
                        .MapM(row => conditions.Report((row.Index + 1d) / holes.Count, token).Map(_ => row.Hole.Filled(mesh)))
                    from faces in IO.lift(edges.IsEmpty ? patches.Somes().Flatten().Strict()
                        : Calls.Each(patches, (patch, index) => patch.ToFin(Fault.Of(RhinoReason.Declined, edges, index))).Map(static rows => rows.Flatten().Strict()))
                    from filled in IO.lift(Fault.Unless(holes.IsEmpty || !faces.IsEmpty, RhinoReason.Declined, holes.Count))
                    from added in IO.lift(() => mesh.Faces.AddFaces(faces))
                    from faced in Calls.Accepted(() => faces.IsEmpty || mesh.FaceNormals.ComputeFaceNormals())
                    select unit);

        private Fin<Seq<MeshBoundary>> Rims(Mesh mesh, Seq<int> edges) {
            Seq<MeshBoundary> holes = MeshBoundary.Traced(mesh).Filter(hole => hole.IsClosed && Short(hole.Length)).Strict();
            return edges.IsEmpty ? holes : Calls.Each(edges, (edge, index) => holes.Find(hole => hole.Passes(mesh, edge)).ToFin(Fault.Of(RhinoReason.Missing, edge, index)))
                .Map(static found => found.Distinct().Strict());
        }

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Some<Func<SubDStage, IO<EditShapes>>>(stage =>
                from valid in IO.lift(Valid)
                from edges in IO.lift(() => Named(stage.Staged, ComponentIndexType.SubdEdge, Parts))
                from rims in IO.lift(() => edges.IsEmpty
                    ? SubDChain.Sorted(stage.Staged, toSeq(stage.Staged.Edges).Filter(static edge => edge.FaceCount is 1).Map(static edge => edge.Id).Strict())
                        .Map(chains => chains.Filter(chain => SubDChain.Looped(chain) && Short(chain.Sum(static (SubDEdge edge) => edge.VertexFrom.ControlNetPoint.DistanceTo(edge.VertexTo.ControlNetPoint))))
                            .Map(static chain => chain.Map(static edge => edge.Id).Strict()).Strict())
                    : Fin.Succ<Seq<Seq<uint>>>([edges.Map(static edge => unchecked((uint)edge)).Strict()]))
                from patched in rims.MapM(rim => stage.Patched(rim, Patch, EdgeTag))
                select patched is [var only] ? only : new EditShapes(stage.Staged) { Added = patched.Bind(static made => made.Added).Strict() });
    }

    public sealed record Subdivide : GeometryEdit {
        public Seq<ComponentIndex> Faces { get; init; }

        [Range(1, int.MaxValue)] public int Level { get; init; } = 1;

        private Fin<Unit> Valid => Fault.Unless(Level > 0, RhinoReason.OutOfRange, Level).Bind(_ => Fault.Unless(Faces.IsEmpty || Level is 1, RhinoReason.Unsupported, (Faces, Level)));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Write<Mesh>(mesh => IO.lift(() => Valid.Bind(_ => Named(mesh, ComponentIndexType.MeshFace, Faces)))
                .Bind(held => Calls.Accepted(() => held.IsEmpty ? Enumerable.Range(0, Level).All(_ => mesh.Subdivide()) : mesh.Subdivide(held))));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Some<Func<SubDStage, IO<EditShapes>>>(stage => stage.Unmapped(IO.lift(() => Valid.Bind(_ => Named(stage.Staged, ComponentIndexType.SubdFace, Faces)))
                .Bind(held => Calls.Accepted(() => held.IsEmpty ? stage.Staged.Subdivide(Level) : stage.Staged.Subdivide(held))), renewed: Faces.IsEmpty));
    }

    // --- [EDGES]

    [Description("Divides an edge at places along it, in the middle of a SubD's where none is stated. A number is the parameter of a solid's edge, and the share of a straight one from its start")]
    public sealed record SplitEdge(ComponentIndex Edge, params Seq<GeometryAddress> At) : GeometryEdit {
        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Write<Brep>(brep =>
                from held in IO.lift(() => Named(brep, ComponentIndexType.BrepEdge, [Edge]))
                from parameters in IO.lift(() => Calls.Each(At, (at, index) => brep.Edges[held[0]].Parameter(at).MapFail(error => error.Indexed(index))))
                from split in IO.lift(() => Fault.Unless(brep.Edges.SplitEdgeAtParameters(held[0], parameters) > 0, RhinoReason.Declined, this))
                from compacted in IO.lift(brep.Compact)
                select unit);

        internal override unsafe Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Then<Mesh>(mesh => IO.lift(() => Named(mesh, ComponentIndexType.MeshTopologyEdge, [Edge])).Bind(held => At switch {
                [] => IO.fail<Mesh>(Fault.Of(RhinoReason.OutOfRange, this)),
                [Point3d at] => Calls.Accepted(() => at.IsValid && mesh.TopologyEdges.SplitEdge(held[0], at)).Map(_ => mesh),
                _ => IO.lift(Calls.Each(At, static (at, index) => at is double share
                    ? Fault.Ensure(share, static held => held is >= 0d and <= 1d, RhinoReason.OutOfRange, index)
                    : Fault.Of(RhinoReason.Mismatched, at, index))).Bind(shares => shares is [var only]
                        ? Calls.Accepted(() => mesh.TopologyEdges.SplitEdge(held[0], only)).Map(_ => mesh)
                        : IO.lift(() => {
                            fixed (double* first = shares.AsSpan())
                                return MeshEdit.Edited(this, mesh, rhino_mesh_edit_kind.split_edge, new() { split = new() { parameters = first, count = (nuint)shares.Count, edge = held[0] } });
                        })),
            }));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Some<Func<SubDStage, IO<EditShapes>>>(stage =>
                from held in IO.lift(() => Named(stage.Staged, ComponentIndexType.SubdEdge, [Edge]))
                let edge = stage.Staged.Edges.Find(unchecked((uint)held[0]))
                from at in IO.lift(At switch {
                    [] => Fin.Succ(Point3d.Unset),
                    [Point3d point] => point,
                    [double share] when share is >= 0d and <= 1d => edge.VertexFrom.ControlNetPoint + share * (edge.VertexTo.ControlNetPoint - edge.VertexFrom.ControlNetPoint),
                    _ => Fault.Of(RhinoReason.Unsupported, this),
                })
                from made in stage.Applied(rhino_subd_edit_kind.split_edge, new() { point = at }, [(Edge, false)])
                select made);
    }

    [Description("Makes one edge of a solid's edges that go on smoothly, all of them where none is named, or of two that follow each other on a SubD, of which the first stays")]
    public sealed record MergeEdges : GeometryEdit {
        public Seq<ComponentIndex> Edges { get; init; }

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Write<Brep>(brep => IO.lift(() => Named(brep, ComponentIndexType.BrepEdge, Edges)).Bind(held => held switch {
                [] => Calls.Accepted(() => brep.Edges.MergeAllEdges(conditions.Tolerances.Angle) >= 0),
                [var edge] => Calls.Accepted(() => brep.Edges.MergeEdge(edge, conditions.Tolerances.Angle) >= 0),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, this)),
            }));

        internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD
            => Edges.Count is 2 ? Some<Func<SubDStage, IO<EditShapes>>>(stage => stage.Applied(rhino_subd_edit_kind.merge_consecutive, default, Edges.Map(static edge => (edge, false)))) : None;
    }

    [Description("Draws an edge, or a face or vertex of a mesh, together into one vertex")]
    public sealed record Collapse(ComponentIndex At) : GeometryEdit {
        [Description("Vertex that stays")]
        public Option<int> Into { get; init; }

        [Description("Closes the gap a solid's trims show where the edge was")]
        public bool CloseTrimGap { get; init; } = true;

        internal override Option<Step<Brep>> OnBrep(Conditions conditions)
            => Step.Then<Brep>(brep => IO.lift(() => (Named(brep, ComponentIndexType.BrepEdge, [At]), brep.Within(ComponentIndexType.BrepVertex, Into.ToSeq())).Apply(static (_, _) => unit).As())
                .Bind(_ => BrepEdit.Applied(this, brep, new() {
                    kind = rhino_brep_edit_kind.collapse_edge,
                    data = new() { collapse = new() { edge = At.Index, vertex = Conversions.Unset(Into), close_trim_gap = CloseTrimGap } },
                })));

        internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
            => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(Seq(At))).Bind(_ => (At.ComponentIndexType, Into.IsSome) switch {
                (ComponentIndexType.MeshTopologyVertex, _) => IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyVertex, Into.ToSeq())
                    .Bind(_ => MeshEdit.Edited(this, mesh, rhino_mesh_edit_kind.collapse_vertex, new() { vertex = new() { vertex = At.Index, into = Conversions.Unset(Into) } }))),
                (_, true) => IO.fail<Mesh>(Fault.Of(RhinoReason.Unsupported, this)),
                (ComponentIndexType.MeshFace, _) => IO.lift(() => MeshEdit.Edited(this, mesh, rhino_mesh_edit_kind.collapse_face, new() { face = At.Index })),
                (ComponentIndexType.MeshTopologyEdge, _) => Calls.Accepted(() => mesh.TopologyEdges.CollapseEdge(At.Index)).Map(_ => mesh),
                _ => IO.fail<Mesh>(Fault.Of(RhinoReason.Mismatched, At)),
            }));
    }
}

[Description("Edits made one after the other on one copy. The first that is refused leaves the shape as it was and is named by its place")]
public sealed record EditSequence(params Seq<GeometryEdit> Edits) : GeometryEdit {
    internal override bool SelfContained => Edits.ForAll(static edit => edit.SelfContained);

    internal override IO<GeometryBase> Changed(Conditions conditions, GeometryBase subject) => EditStage.InPlace<GeometryBase>().Apply(subject, Steps(conditions));

    internal override Seq<Step<GeometryBase>> Steps(Conditions conditions) => Edits.Bind(edit => edit.Steps(conditions)).Strict();

    internal override IO<Seq<Step<GeometryBase>>> Prepared(Conditions conditions) => Edits.MapM(edit => edit.Prepared(conditions)).Map(static steps => steps.Flatten().Strict());
}
