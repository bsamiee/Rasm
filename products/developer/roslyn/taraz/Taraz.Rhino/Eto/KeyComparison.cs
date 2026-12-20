using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ModifiedKeyRule() : CompilationStartAnalyzer(Descriptors.ModifiedKey) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Members("F:Eto.Forms.Keys.KeyMask") is not [IFieldSymbol { ConstantValue: int mask }]) return [];

        ImmutableArray<ISymbol> equalities = host.Table(static host => new RhinoCommonSymbols(host)).Equalities;
        return [
            new AnalyzerAction.MemberReference(host.Members("P:Eto.Forms.KeyEventArgs.Key", "P:Eto.Forms.KeyMonitorEventArgs.Key"), (operation, analysis)
                => operation is IPropertyReferenceOperation { Property: var property } && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    ? ModifiedKeys(flow.Copies(operation).Where(key => key == operation || (flow.ReachingDefinitions(key) is [var origin] && origin.Syntax == operation.Syntax))
                        .SelectMany(key => ComparedValues(key, equalities)).Distinct(), property, flow, mask)
                    : []),
            new AnalyzerAction.MemberReference(host.Members("O:Eto.Forms.KeyEventArgs.IsKeyDown", "O:Eto.Forms.KeyEventArgs.IsKeyUp"), (operation, analysis)
                => operation is IInvocationOperation { TargetMethod: var method } call && Argument(call, 0) is { } key
                    ? ModifiedKeys([key], method, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken), mask)
                    : []),
        ];
    }

    private static IEnumerable<Diagnostic> ModifiedKeys(IEnumerable<IOperation> values, ISymbol member, DataFlow flow, int mask)
        => from value in values
           where HasModifier(value, flow, mask, [])
           select Diagnostic.Create(Descriptors.ModifiedKey, value.Syntax.GetLocation(), DisplayName(member), value.Syntax);

    private static bool HasModifier(IOperation value, DataFlow flow, int mask, ImmutableHashSet<IOperation> visited)
        => SkipConversions(value) switch {
            { ConstantValue: { HasValue: true, Value: int bits } } => (bits & ~mask) is not 0,
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Or, OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                => HasModifier(left, flow, mask, visited) || HasModifier(right, flow, mask, visited),
            var source when !visited.Contains(source) && flow.ReachingDefinitions(source) is { IsEmpty: false } origins && visited.Add(source) is var next
                => origins.All(origin => HasModifier(origin, flow, mask, next)),
            _ => false,
        };

    private static IEnumerable<IOperation> ComparedValues(IOperation key, ImmutableArray<ISymbol> equalities)
        => ExplicitParent(key) switch {
            { } use when DataFlow.Compared(use is IArgumentOperation { Parent: { } call } ? call : use, equalities) is (var left, var right, _)
                => SkipConversions(left) == key ? [right] : SkipConversions(right) == key ? [left] : [],
            (IIsPatternOperation or ISwitchOperation or ISwitchExpressionOperation or IPropertySubpatternOperation) and var test
                => from part in test.Descendants()
                   let value = part switch {
                       IConstantPatternOperation constant when MatchedValue(constant) is { } matched && SkipConversions(matched) == key => constant.Value,
                       ISingleValueCaseClauseOperation { Parent.Parent: var choice, Value: var compared } when choice == test => compared,
                       _ => null,
                   }
                   where value is not null
                   select value,
            _ => [],
        };
}
