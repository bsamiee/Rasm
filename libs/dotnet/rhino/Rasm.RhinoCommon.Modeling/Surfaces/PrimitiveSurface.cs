using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PrimitiveSurface : IOperation<GeometricPrimitive, Shapes<Surface>> {
    public Revolution Revolution { get; init; } = Revolution.Whole;

    public bool Nurbs { get; init; }

    public IO<Shapes<Surface>> Run(Conditions conditions, GeometricPrimitive primitive) {
        IO<Seq<Surface>> sides = IO.lift(primitive.Checked).Bind(held => held switch {
            Rectangle3d rectangle => Calls.Many<Surface>(() => [new PlaneSurface(rectangle.Plane, rectangle.X, rectangle.Y)]),
            Box box => Scopes.Acquired(Calls.Of(() => Brep.CreateFromBox(box)))
                .Bind(static solid => Scopes.Transfer(toSeq(solid.Faces).Map(static face => Scopes.Transfer(Calls.Of(face.DuplicateSurface), side =>
                    when(face.OrientationIsReversed, Calls.Accepted(() => side.Reverse(0, inPlace: true) is not null)).As().Map(_ => side)))))
                .Bracket(),
            Sphere or Cylinder or Cone or Torus => Revolution.Of(held).Map(static turned => Seq<Surface>(turned)),
            null => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.Missing, nameof(GeometricPrimitive))),
        });
        return (Nurbs ? Scopes.Acquired(sides).Bind(static held => Scopes.Transfer(held.Map(static side => Calls.Of<Surface>(side.ToNurbsSurface)))).Bracket() : sides)
            .Map(static made => new Shapes<Surface>(made));
    }
}
