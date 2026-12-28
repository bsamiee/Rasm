using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PrimitiveSurface : IOperation<GeometricPrimitive, Shapes<Surface>> {
    public bool Nurbs { get; init; }

    public IO<Shapes<Surface>> Run(Conditions conditions, GeometricPrimitive primitive) {
        IO<Seq<Surface>> sides = primitive.Made(
            static flat => Calls.Many<Surface>(() => [new PlaneSurface(flat.Plane, flat.X, flat.Y)]),
            static box => Scopes.Acquired(Calls.Of(() => Brep.CreateFromBox(box)))
                .Bind(static solid => Scopes.Transfer(toSeq(solid.Faces).Map(static face => Facing(Calls.Of(face.DuplicateSurface), _ => face.OrientationIsReversed))))
                .Bracket(),
            static round => IO.lift(() => round.Region(bottom: false, top: false)).Bind(static region => Scopes.Transfer(
                (region.Sides.Map(static side => (side.Edge, side.Flipped)) + region.Rims.Filter(static rim => rim.IsDisc).Map(static rim => (rim.Edge, rim.Flipped)))
                    .Map(side => Revolved(region, side.Edge, side.Flipped).Map(static Surface (made) => made))
                + region.Ends.Bind(end => End(region, end.Turn, end.Facing, end.Inner)))));
        return (Nurbs ? Scopes.Acquired(sides).Bind(static held => Scopes.Transfer(held.Map(static side => Calls.Of<Surface>(side.ToNurbsSurface)))).Bracket() : sides)
            .Map(static made => new Shapes<Surface>(made));
    }

    internal static IO<RevSurface> Revolved(RevolvedRegion region, Profile edge, bool flipped)
        => Facing(Scopes.Acquired(Calls.Of(() => edge.Drawn(new Plane(region.Frame.Origin, region.Frame.XAxis, region.Frame.ZAxis), edge.Extent)))
            .Bind(profile => Calls.Of(() => RevSurface.Create(profile, new Line(region.Frame.Origin, region.Frame.ZAxis, 1d), region.Angles.T0, region.Angles.T1)))
            .Bracket(), _ => flipped);

    private static Seq<IO<Surface>> End(RevolvedRegion region, double turn, double facing, Profile inner) {
        Plane section = region.Section(turn);
        Seq<double> stations = region.Stations(1);
        return stations.Zip(stations.Tail).Map(static part => (Start: part.First, End: part.Second))
            .Filter(part => region.Outer.At(0.5 * (part.Start + part.End)).X > 0d)
            .Map(part => Facing(
                (from edge in Scopes.Acquired(Calls.Of(() => region.Outer.Drawn(section, part)))
                 from made in inner is Profile.Round { Radius: 0d, Center: var center }
                     ? Calls.Of(() => Surface.CreateExtrusionToPoint(edge, section.PointAt(center.X, center.Y)))
                     : Scopes.Acquired(Calls.Of(() => inner.Drawn(section, part))).Bind(other => Calls.Of<Surface>(() => NurbsSurface.CreateRuledSurface(edge, other)))
                 select made).Bracket(),
                side => side.NormalAt(side.Domain(0).Mid, side.Domain(1).Mid) * region.Direction(turn, Vector2d.Zero, facing) < 0d));
    }

    private static IO<T> Facing<T>(IO<T> make, Func<T, bool> reversed) where T : Surface
        => Scopes.Transfer(make, side => when(reversed(side), Calls.Accepted(() => side.Reverse(0, inPlace: true) is not null)).As().Map(_ => side));
}
