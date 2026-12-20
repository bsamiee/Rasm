using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DigitizerDefinition {
    public required PlugInDefinition PlugIn { get; init; }
    public required UnitSystem Units { get; init; }
    public required double PointTolerance { get; init; }
    public required Func<Func<DigitizerSample, IO<Unit>>, IO<IO<Unit>>> Enable { get; init; }
}

public sealed record DigitizerSample(Either<Point3d, Ray3d> At, MouseButton Button, bool Shift, bool Control) {
    internal IO<Unit> Send(DigitizerPlugIn host)
        => At.Match(
            Left: point => IO.lift(Fault.Unless(point.IsValid, RhinoReason.Invalid, point))
                >> IO.lift(() => host.SendPoint(point, Button, Shift, Control)).OnMainThread,
            Right: ray => IO.lift(Fault.Unless(ray.Position.IsValid && ray.Direction.IsValid && !ray.Direction.IsZero, RhinoReason.Invalid, ray))
                >> IO.lift(() => host.SendRay(ray, Button, Shift, Control)).OnMainThread);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DigitizerBody {
    private readonly Ref<Option<Owned<Unit>>> _device = Ref(Option<Owned<Unit>>.None);
    private readonly DigitizerDefinition _definition;
    private readonly DigitizerPlugIn _host;
    private readonly HostSession _owner;

    internal DigitizerBody(DigitizerDefinition definition, DigitizerPlugIn host, HostSession owner) => (_definition, _host, _owner) = (definition, host, owner);

    public UnitSystem DigitizerUnitSystem => _definition.Units;

    public double PointTolerance => _definition.PointTolerance;

    public bool EnableDigitizer(bool enable)
        => _owner.Run((Scopes.Clear(_device) >> (enable ? Scopes.Replace(_device, Enabled) : unitIO)).Scoped().OnMainThread,
            $"{nameof(DigitizerPlugIn)}.{nameof(EnableDigitizer)}").IsSucc;

    private IO<Unit> Enabled
        => from tolerance in IO.lift(Fault.Unless(PointTolerance is > 0 and < double.PositiveInfinity, RhinoReason.OutOfRange, PointTolerance))
           from units in IO.lift(Conversions.Known(DigitizerUnitSystem).Bind(static units => Fault.Unless(units is not UnitSystem.Unset, RhinoReason.Invalid, units)))
           from device in Scopes.Acquired(_definition.Enable(sample => sample.Send(_host)), static disable => disable)
           select unit;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static (PlugInBody PlugIn, DigitizerBody Digitizer) Digitizer<TDefinition>(DigitizerPlugIn host, HostMembers members, Seq<Registration> registered)
        where TDefinition : IDefined<DigitizerDefinition> {
        DigitizerDefinition definition = TDefinition.Definition;
        PlugInBody plugIn = new(host, typeof(TDefinition).Assembly, definition.PlugIn, members, registered);
        return (plugIn, new DigitizerBody(definition, host, plugIn.Owner));
    }
}
