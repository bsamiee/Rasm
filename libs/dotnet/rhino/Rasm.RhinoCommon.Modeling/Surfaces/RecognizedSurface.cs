using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RecognizedSurface {
    public static IO<Option<RecognizedSurface>> Of(Tolerances tolerances, Surface surface)
        => IO.lift(Option<RecognizedSurface> () =>
                surface.TryGetPlane(out Plane plane, tolerances.Absolute) ? new Planar(plane)
                : surface.TryGetSphere(out Sphere sphere, tolerances.Absolute) ? new Spherical(sphere)
                : surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerances.Absolute) ? new Cylindrical(cylinder)
                : surface.TryGetCone(out Cone cone, tolerances.Absolute) ? new Conical(cone)
                : surface.TryGetTorus(out Torus torus, tolerances.Absolute) ? new Toroidal(torus)
                : None)
            .Bind(analytic => analytic.Match(
                Some: static found => IO.pure(Some(found)),
                None: () => IO.lift(() => (Found: surface.TryGetExtrusion(out Extrusion extrusion, tolerances.Absolute), Held: extrusion))
                    .Bind(static attempt => attempt.Found
                        ? Products.Maybe(() => attempt.Held).Map(static held => held.Map<RecognizedSurface>(static extrusion => new Extruded(extrusion)))
                        : IO.lift(() => Optional(attempt.Held).Iter(static refused => refused.Dispose()).Return(Option<RecognizedSurface>.None)))));

    public abstract Option<IO<Surface>> ToSurface(bool revolved);

    public sealed record Planar(Plane Value) : RecognizedSurface {
        public override Option<IO<Surface>> ToSurface(bool revolved) => None;
    }

    public sealed record Spherical(Sphere Value) : RecognizedSurface {
        public override Option<IO<Surface>> ToSurface(bool revolved) => Some(Products.Of<Surface>(() => revolved ? Value.ToRevSurface() : Value.ToNurbsSurface()));
    }

    public sealed record Cylindrical(Cylinder Value) : RecognizedSurface {
        public override Option<IO<Surface>> ToSurface(bool revolved) => Some(Products.Of<Surface>(() => revolved ? Value.ToRevSurface() : Value.ToNurbsSurface()));
    }

    public sealed record Conical(Cone Value) : RecognizedSurface {
        public override Option<IO<Surface>> ToSurface(bool revolved) => Some(Products.Of<Surface>(() => revolved ? Value.ToRevSurface() : Value.ToNurbsSurface()));
    }

    public sealed record Toroidal(Torus Value) : RecognizedSurface {
        public override Option<IO<Surface>> ToSurface(bool revolved) => Some(Products.Of<Surface>(() => revolved ? Value.ToRevSurface() : Value.ToNurbsSurface()));
    }

    public sealed record Extruded(Extrusion Value) : RecognizedSurface {
        public override Option<IO<Surface>> ToSurface(bool revolved) => None;
    }
}
