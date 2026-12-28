using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DigitizerDefinition : PlugInDefinition {
    public required UnitSystem Units { get; init; }
    public required double PointTolerance { get; init; }
    public required Func<Func<DigitizerSample, IO<Unit>>, IO<IO<Unit>>> Enable { get; init; }

    internal Func<bool, bool> Enabling(DigitizerPlugIn host, HostSession owner) {
        Ref<Option<Owned<Unit>>> device = Ref(Option<Owned<Unit>>.None);
        IO<Unit> opened = IO.lift((
                Fault.Unless(PointTolerance is > 0 and < double.PositiveInfinity, RhinoReason.OutOfRange, PointTolerance),
                Conversions.Known(Units).Bind(static units => Fault.Unless(units is not UnitSystem.Unset, RhinoReason.Invalid, units)))
            .Apply(static (_, _) => unit).As())
            >> Scopes.Clear(device)
            >> Scopes.Replace(device, Scopes.Acquired(Enable(sample => sample.Send(host)), static disable => disable).Map(unit));
        return enable => owner.Run((enable ? opened : Scopes.Clear(device)).Scoped().OnMainThread, $"{nameof(DigitizerPlugIn)}.{nameof(Enable)}").IsSucc;
    }
}

public sealed record DigitizerSample(Either<Point3d, Ray3d> At, MouseButton Button, bool Shift, bool Control) {
    internal IO<Unit> Send(DigitizerPlugIn host)
        => At.Match(
            Left: point => IO.lift(Fault.Unless(point.IsValid, RhinoReason.Invalid, point))
                >> IO.lift(() => host.SendPoint(point, Button, Shift, Control)).OnMainThread,
            Right: ray => IO.lift(Fault.Unless(ray.Position.IsValid && ray.Direction.IsValid && !ray.Direction.IsZero, RhinoReason.Invalid, ray))
                >> IO.lift(() => host.SendRay(ray, Button, Shift, Control)).OnMainThread);
}
