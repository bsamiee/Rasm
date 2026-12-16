using System.ComponentModel.DataAnnotations;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public double Length => Start.DistanceTo(End);

    public Plane Frame => Framed(Start, End, Normal);

    public Option<Plane> Turning
        => Vector3d.CrossProduct(Vector3d.ZAxis, Frame.XAxis) switch {
            var level when !level.IsTiny() => Some(new Plane(Frame.Origin, level, Vector3d.CrossProduct(Frame.XAxis, level))),
            _ => None,
        };

    public Option<double> Tilt => Turning.Map(turning => double.Atan2(Frame.YAxis * turning.YAxis, Frame.YAxis * turning.XAxis));

    public Fin<ArchSpan> Tilted(double angle)
        => Turning.ToFin(Fault.Of(ArchReason.Degenerate, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    // --- [PLAN]

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public Plane Plan(double still) => new(At(still), double.Abs(Frame.XAxis.Z) < RhinoMath.SqrtEpsilon ? Vector3d.ZAxis : Normal);

    public double Heading(double still) => Plan(still) switch { var plan => double.Atan2(Frame.XAxis * plan.YAxis, Frame.XAxis * plan.XAxis) };

    public Fin<ArchSpan> Reaching(double length, double still = 0.5)
        => Validated(At(still) - Frame.XAxis * (still * length), At(still) + Frame.XAxis * ((1d - still) * length), Normal);

    public Fin<ArchSpan> Headed(double heading, double still)
        => Transform.Rotation(heading - Heading(still), Plan(still).ZAxis, At(still)) switch { var turn => Validated(turn * Start, turn * End, turn * Normal) };

    public ArchSpan Reversed => Create(End, Start, -Normal);

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal)
        => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal)
        => (validationError, normal) = Framed(start, end, normal) switch {
            { IsValid: true } frame => (null, frame.ZAxis),
            _ => (Fault.Of(ArchReason.Degenerate, (start, end, normal)), normal),
        };

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal) => new(new Line(start, end).PointAt(0.5), end - start, Vector3d.CrossProduct(normal, end - start));
}

[ValueObject<string>]
internal sealed partial class ArchRail {
    public Fin<Curve> Curve => CommonObject.FromJSON(_value) is Curve curve ? curve : Fault.Of(RhinoReason.Unreadable, nameof(ArchRail));

    public Fin<ArchRail> Moved(Transform motion) => Curve.Bind(curve => Fault.Unless(curve.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(curve)));

    public static Line Bay(Curve curve, double start, double span) => new(Along(curve, start), Along(curve, start + span));

    private static Point3d Along(Curve curve, double length) => curve.LengthParameter(length, out double parameter) ? curve.PointAt(parameter) : curve.PointAtEnd;

    public static Fin<ArchRail> Of(Curve curve) => Optional(curve.ToJSON(new SerializationOptions())).Filter(static text => text.Length > 0).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType));
}

internal sealed record ArchRow(int Bays = 1) {
    public Option<double> Pier { get; init; }
    public Option<ArchRail> Rail { get; init; }

    public Fin<Seq<Plane>> Frames(Arch arch)
        => Rail.Match<Fin<Seq<Plane>>>(
            Some: rail => rail.Curve.Map(curve => toSeq(Range(0, Bays)).Map(bay => ArchRail.Bay(curve, bay * (arch.Length + arch.Pier), arch.Length))
                .Map(bay => new Plane(bay.PointAt(0.5), bay.Direction, Vector3d.CrossProduct(arch.Span.Normal, bay.Direction))).Strict()),
            None: () => toSeq(Range(0, Bays)).Map(bay => arch.Span.Frame with { Origin = arch.Span.Frame.PointAt(bay * (arch.Length + arch.Pier), 0d) }).Strict());
}

internal sealed record ArchWall(double Above, double Depth);

internal sealed record Arch(ArchShape Shape, ArchSpan Span) {
    public double Stilt { get; init; }
    public Option<ArchRing> Ring { get; init; }
    public ArchRow Row { get; init; } = new();
    public Option<ArchWall> Wall { get; init; }

    // --- [PLACE]

    [JsonIgnore]
    public double Length => Span.Length;

    [JsonIgnore]
    public double Rise => Shape.Rise * Length;

    [JsonIgnore]
    public Vector3d Up => Span.Frame.YAxis * double.CopySign(1d, Shape.Rise);

    [JsonIgnore]
    public Vector3d Inward => -Span.Frame.ZAxis;

    [JsonIgnore]
    public Plane Facing => new(Span.Frame.Origin + Up * Stilt, Span.Frame.XAxis, Up);

    [JsonIgnore]
    public Option<RingSection> Section
        => Ring.Map(ring => new RingSection(Shape, ring.Scaled(1d / Length, 1d / Length, 1d / Length) with {
            Crown = double.Min(ring.Crown / Length, Shape.Profile.Thickest), Foot = double.Min(ring.Foot / Length, Shape.Profile.Thickest),
        }));

    [JsonIgnore]
    public Point3d Top => Facing.PointAt(0d, double.Abs(Rise));

    [JsonIgnore]
    public bool Plumb => Up.IsParallelTo(Vector3d.ZAxis) is not 0;

    public PolylineCurve Drawn(Seq<System.Numerics.Complex> through) => new(through.Map(At));

    public Point3d At(System.Numerics.Complex at) => Facing.PointAt(at.Real * Length, at.Imaginary * Length);

    public double Widened(double depth) => 1d + Ring.Map(ring => ring.Splay(depth)).IfNone(0d) / Length;

    public Transform Deep(double depth)
        => Transform.Translation(Inward * depth + Span.Frame.XAxis * Ring.Map(ring => ring.Skew(depth)).IfNone(0d)) * Transform.Scale(Facing, Widened(depth), Widened(depth), 1d);

    [JsonIgnore]
    public double Pier => Row.Pier.IfNone(() => 2d * Ring.Map(static ring => ring.Foot).IfNone(0d));

    // --- [CHANGES]

    public Fin<Arch> Risen(double rise)
        => Shape.Type.Reach.Match<Fin<Arch>>(
            Some: _ => this with { Shape = Shape.Risen(rise / Length) },
            None: () => Span.Reaching(Length * double.Abs(rise / Rise)).Map(span => this with { Span = span, Shape = Shape.Risen(double.CopySign(Shape.Rise, rise)) }));

    public Fin<Arch> Deepened(double depth)
        => ArchSpan.Validated(Span.Start + Inward * double.Min(depth, 0d), Span.End + Inward * double.Min(depth, 0d), Span.Normal)
            .Map(span => this with { Span = span, Ring = Ring.Map(ring => ring with { Depth = double.Abs(depth) }) });

    public Fin<Arch> Rowed(ArchRow row)
        => (this with { Row = row }) switch {
            var arch => row.Rail.Match<Fin<Arch>>(
                Some: rail => from curve in rail.Curve
                              let bay = ArchRail.Bay(curve, 0d, (curve.GetLength() + arch.Pier) / row.Bays - arch.Pier)
                              from span in ArchSpan.Validated(bay.From, bay.To, Vector3d.CrossProduct(bay.Direction, Up))
                              select arch with { Span = span },
                None: () => arch),
        };

    public Fin<Arch> Moved(FrameChange change)
        => from span in ArchSpan.Validated(
               change.Frame.Origin - change.Frame.XAxis * (Length * change.Scale.X / 2d),
               change.Frame.Origin + change.Frame.XAxis * (Length * change.Scale.X / 2d),
               change.Frame.ZAxis)
           from rail in Row.Rail.Traverse(held => held.Moved(
               Transform.PlaneToPlane(Plane.WorldXY, change.Frame) * Transform.Scale(Plane.WorldXY, change.Scale.X, change.Scale.Y, change.Scale.Z) * Transform.PlaneToPlane(Span.Frame, Plane.WorldXY))).As()
           from faced in (this with {
               Span = span,
               Shape = Shape.Risen(Shape.Rise * change.Scale.Y / change.Scale.X),
               Stilt = Stilt * double.Abs(change.Scale.Y),
               Ring = Ring.Map(ring => ring.Scaled(double.Abs(change.Scale.X), double.Abs(change.Scale.Y), change.Scale.Z)),
               Row = Row with { Pier = Row.Pier.Map(pier => pier * double.Abs(change.Scale.X)), Rail = rail },
               Wall = Wall.Map(wall => new ArchWall(wall.Above * double.Abs(change.Scale.Y), wall.Depth * double.Abs(change.Scale.Z))),
           }).Faced
           select faced;

    private Fin<Arch> Faced
        => Ring.Filter(static ring => ring.Depth < 0d).Match<Fin<Arch>>(
            Some: ring => (Depth: -ring.Depth, Wide: Length + ring.Splay(-ring.Depth), Middle: Span.At(0.5) + Inward * ring.Depth + Span.Frame.XAxis * ring.Skew(-ring.Depth)) switch {
                var (depth, wide, middle) => ArchSpan.Validated(middle - Span.Frame.XAxis * (wide / 2d), middle + Span.Frame.XAxis * (wide / 2d), Span.Normal).Map(span => this with {
                    Span = span, Ring = ring.Scaled(1d, wide / Length, 1d) with { Depth = depth, LeftJamb = -ring.LeftJamb, RightJamb = -ring.RightJamb },
                }),
            },
            None: () => this);

    // --- [DOCUMENTS]

    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec.Json<Arch>(nameof(Arch), version: 2),
        static (conditions, arch) => new ArchGeometry().Run(conditions, arch).Bind(static made => made.Only),
        static (arch, motion) => FrameChange.Of(arch.Span.Frame, motion).MapFail(inner => Fault.Of(ArchReason.Degenerate, motion, inner: inner)).Bind(arch.Moved)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchSolidObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Morphed = Some<Func<Arch, SpaceMorph, Fin<Arch>>>(static (arch, morph) =>
            FrameChange.Of(arch.Span.Frame, morph, morph.Tolerance).MapFail(inner => Fault.Of(ArchReason.Degenerate, morph, inner: inner)).Bind(arch.Moved)),
        Description = Some(("arch", "arches")),
    };
}

internal sealed record ArchState(Arch Arch, Seq<Arch> Beside, double Metres) {
    public Arch Placed { get; init; } = Arch;
    public bool Touched { get; init; } = true;
    public bool Named { get; init; }
    public bool Centered { get; init; }
    public Option<Vector3d> Eye { get; init; }
    public Option<Func<Arch, Arch>> Dress { get; init; }
    public bool Turned { get; init; }

    [Display(Name = "Thrust line")]
    public bool Thrust { get; init; }
    public Option<ArchFamily> Relatives { get; init; }

    // --- [VALUES]

    public double Rise => Arch.Rise;
    public double Span => Arch.Length;
    public double Heading => Arch.Span.Heading(0d);
    public double Tilt => Arch.Span.Tilt.IfNone(0d);
    public double Ring => Arch.Ring.Map(static ring => ring.Crown).IfNone(0d);
    public double Depth => Arch.Ring.Map(static ring => ring.Depth).IfNone(0d);
    public int Bays => Arch.Row.Bays;
    public double Pier => Arch.Pier;
    public ArchType Type => Arch.Shape.Type;
    public ArchCrown Crown => Arch.Shape.Crown;
    public int Lobes => Arch.Shape.Lobes;
    public ArchFamily Family => Relatives.IfNone(Arch.Shape.Type.Family);

    public double Metre => 1d / Metres;

    public ArchRing Stone => Arch.Ring.IfNone(() => ArchRing.Proportioned(Arch.Shape, Span) switch { var ring => ring with { Depth = Arch.Wall.Map(static wall => wall.Depth).IfNone(double.Min(ring.Depth, 0.8 * Metre)) } });

    public Option<Arch> Other(Landmark mark) => mark.Of.Bind(static key => key is Key.Ordinal { Index: var index } ? Some((int)index) : None).Bind(index => Beside.At(index));

    public ArchState With(Arch arch) => this with { Arch = arch };

    public Fin<ArchState> Spanned(double still, Func<ArchSpan, double, Fin<ArchSpan>> change)
        => change(Arch.Span, Turned ? 1d - still : still).Map(span => Eye.Exists(eye => span.Normal * eye > 0d)
            ? this with { Turned = !Turned, Arch = Dressed(Arch with { Span = span.Reversed }) }
            : With(Dressed(Arch with { Span = span })));

    private Arch Dressed(Arch arch) => Dress.Map(dress => dress(arch)).IfNone(arch);

    // --- [DOCUMENTS]

    private static readonly Atom<bool> s_thrust = Atom(value: false);

    private static readonly StateSource<bool> s_pinned = new(
        s_thrust.ValueIO.Map(static shown => Seq(shown)),
        HostEvent.Of(s_thrust).Signal.Feed,
        static commit => s_thrust.SwapIO(shown => commit.Change(shown).IfFail(shown)).Map(static _ => unit));

    public static StateSource<ArchState> Selected(RhinoDoc doc, Option<Guid> touched = default)
        => StateSource.Join(
            Arch.Definition.Selected(doc, touched), s_pinned, StateSource.Held(Option<ArchFamily>.None),
            static (arch, thrust, relatives) => (Arch: arch, Thrust: thrust, Relatives: relatives),
            static held => held) switch {
                var held => StateSource.Join(
                    held,
                    new StateReading<(Seq<Arch> All, Option<Arch> Touched, double Metres)>(Read(doc, touched), Source.empty<Unit>()),
                    static (one, read) => new ArchState(one.Arch, Nearest(one.Arch, read.All), read.Metres) { Touched = read.Touched.ForAll(one.Arch.Equals), Thrust = one.Thrust, Relatives = one.Relatives },
                    static state => (state.Arch, state.Thrust, state.Relatives)),
            };

    public static Seq<Arch> Nearest(Arch arch, Seq<Arch> all) => toSeq(all.OrderBy(other => other.Span.Frame.Origin.DistanceTo(arch.Span.Frame.Origin)).Take(4)).Strict();

    public static IO<(Seq<Arch> All, Option<Arch> Touched, double Metres)> Read(RhinoDoc doc, Option<Guid> touched)
        => from all in new ObjectTarget.All(new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Curve | ObjectType.Brep }).In(doc)
           select (
               All: all.Filter(static held => held.IsSelected(checkSubObjects: false) is 0).Choose(static held => Arch.Definition.State(held).ToOption()).Strict(),
               Touched: touched.Bind(id => all.Find(held => held.Id == id)).Bind(static held => Arch.Definition.State(held).ToOption()),
               Metres: LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters));
}

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchCurveObject : DefinedCurveObject<ArchCurveObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchCurveObject() { }

    public ArchCurveObject(Curve curve) : base(curve) { }

    public static CustomObjectDefinition<Arch> Definition => Arch.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchSolidObject : DefinedBrepObject<ArchSolidObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchSolidObject() { }

    public ArchSolidObject(Brep brep) : base(brep) { }

    public static CustomObjectDefinition<Arch> Definition => Arch.Definition;
}
