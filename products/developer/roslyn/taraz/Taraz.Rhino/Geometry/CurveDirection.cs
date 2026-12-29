using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Geometry;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CurveDirectionRule() : CompilationStartAnalyzer(Descriptors.CurveDirection) {
    private sealed record Distance(IPropertyReferenceOperation First, IPropertyReferenceOperation Second, IMethodSymbol Measure) {
        internal bool MatchesEnds => IsSame(First.Property, Second.Property);

        internal Distance? Ordered(Distance other, DataFlow flow)
            => !IsSame(Measure, other.Measure) ? null
                : SameCurve(First, other.First, flow) && SameCurve(Second, other.Second, flow) ? other
                : SameCurve(First, other.Second, flow) && SameCurve(Second, other.First, flow) ? new(other.Second, other.First, Measure)
                : null;
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> distances = host.Members(
            "M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Point3d.DistanceToSquared(Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> ends = host.Members("P:Rhino.Geometry.Curve.PointAtStart", "P:Rhino.Geometry.Curve.PointAtEnd");
        return host.Members("M:Rhino.Geometry.Curve.DoDirectionsMatch(Rhino.Geometry.Curve,Rhino.Geometry.Curve)") is [var compare]
            && !distances.IsEmpty && ends is [_, _]
            ? [new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis) =>
                operation is IBinaryOperation { OperatorMethod: null, IsLifted: false } comparison
                && BoundTemplate.NormalizeComparison(comparison) is (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual, var left, var right)
                && !IsCapturedAsSyntax(comparison, host) && Matches(left, right, host.Flow(comparison, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.CurveDirection, comparison.Syntax.GetLocation(), comparison.Syntax, DisplayName(compare))]
                    : [])]
            : [];

        bool Matches(IOperation left, IOperation right, DataFlow flow)
            => Sum(left, flow) is (var first, var second) && Sum(right, flow) is (var third, var fourth)
            && !SameCurve(first.First, first.Second, flow)
            && first.Ordered(second, flow) is { } matched && matched.MatchesEnds == first.MatchesEnds && !IsSame(matched.First.Property, first.First.Property)
            && first.Ordered(third, flow) is { } crossed && crossed.MatchesEnds != first.MatchesEnds
            && first.Ordered(fourth, flow) is { } other && other.MatchesEnds == crossed.MatchesEnds && !IsSame(other.First.Property, crossed.First.Property);

        (Distance First, Distance Second)? Sum(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value) is [IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null } sum]
                && Read(sum.LeftOperand, flow) is { } first && Read(sum.RightOperand, flow) is { } second ? (first, second) : null;

        Distance? Read(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value) is [IInvocationOperation { Instance: { } point, TargetMethod: var method } distance]
                && IsOneOf(method, distances) && EndpointOf(point, flow) is { } first
                && Argument(distance, 0) is { } other && EndpointOf(other, flow) is { } second ? new(first, second, method) : null;

        IPropertyReferenceOperation? EndpointOf(IOperation point, DataFlow flow)
            => flow.ReachingDefinitions(point) is [IPropertyReferenceOperation { Instance: not null } end] && IsOneOf(end.Property, ends) ? end : null;
    }

    private static bool SameCurve(IPropertyReferenceOperation left, IPropertyReferenceOperation right, DataFlow flow)
        => flow.SameOrigin(left.Instance, right.Instance, static _ => false);
}
