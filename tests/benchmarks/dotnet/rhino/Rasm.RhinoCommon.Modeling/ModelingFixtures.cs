using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModelingFixtures {
    internal static Tolerances Tolerances { get; } = Tolerances.Validated(0.001d, 0.01d, 0.001d).ThrowIfFail();
}
