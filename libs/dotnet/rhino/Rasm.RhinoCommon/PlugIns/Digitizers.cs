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
    public required Func<DigitizerOutput, IO<IO<Unit>>> Enable { get; init; }
}

public sealed record DigitizerOutput(Func<DigitizerSample, IO<Unit>> Send);

public sealed record DigitizerSample(Either<Point3d, Ray3d> At, MouseButton Button, bool Shift, bool Control);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DigitizerBody {

    // --- [STATE]

    private readonly DigitizerDefinition _definition;
    private readonly DigitizerOutput _output;
    private readonly Ref<Option<IO<Unit>>> _disable = Ref(Option<IO<Unit>>.None);

    internal DigitizerBody(DigitizerDefinition definition, DigitizerOutput output) => (_definition, _output) = (definition, output);

    // --- [MEMBERS]

    public UnitSystem DigitizerUnitSystem => _definition.Units;

    public double PointTolerance => _definition.PointTolerance;

    public bool EnableDigitizer(bool enable)
        => Session.Run(
                from disabled in _disable.Exchange(static _ => None).Bind(static held => held.Traverse(static disable => disable).As())
                from enabled in when(enable, _definition.Enable(_output).Bind(disable => _disable.Exchange(_ => Some(disable))).Map(static _ => unit)).As()
                select enable,
                $"{nameof(DigitizerPlugIn)}.{nameof(EnableDigitizer)}")
            .IsSucc;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static (PlugInBody PlugIn, DigitizerBody Digitizer) Digitizer<TDefinition>(DigitizerPlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<DigitizerDefinition> {
        DigitizerDefinition definition = TDefinition.Definition;
        return (
            new(host, typeof(TDefinition).Assembly, definition.PlugIn, [], members, registered),
            new(definition, new DigitizerOutput(sample => sample.At.Match(
                Left: point => IO.lift(() => host.SendPoint(point, sample.Button, sample.Shift, sample.Control)),
                Right: ray => IO.lift(() => host.SendRay(ray, sample.Button, sample.Shift, sample.Control))))));
    }
}
