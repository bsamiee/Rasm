using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ModifiedKeyRule() : CompilationStartAnalyzer(Descriptors.ModifiedKey) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Members("F:Eto.Forms.Keys.KeyMask") is not [IFieldSymbol { ConstantValue: int mask }]) return [];

        ImmutableArray<ISymbol> equalities = host.Members($"M:{typeof(object).FullName}.{nameof(Equals)}({typeof(object).FullName})");

        static IEnumerable<IOperation> Tests(IOperation key)
            => ExplicitParent(key) switch {
                ISwitchOperation choice => choice.Cases.SelectMany(static row => row.Clauses).SelectMany(static clause => clause switch {
                    ISingleValueCaseClauseOperation { Value: var value } => [value],
                    _ => clause.Descendants().OfType<IConstantPatternOperation>().Where(static test => test.Parent is not IPropertySubpatternOperation).Select(static test => test.Value),
                }),
                (IIsPatternOperation or ISwitchExpressionOperation or IPropertySubpatternOperation) and var test
                    => test.Descendants().OfType<IConstantPatternOperation>().Where(held => MatchedValue(held) is { } examined && SkipConversions(examined) == key).Select(static held => held.Value),
                _ => [],
            };

        bool Modified(IOperation value)
            => SkipConversions(value) switch {
                { ConstantValue: { HasValue: true, Value: int bits } } => (bits & ~mask) is not 0,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Or, OperatorMethod: null, LeftOperand: var left, RightOperand: var right } => Modified(left) || Modified(right),
                _ => false,
            };

        void Report(OperationAnalysisContext analysis, DataFlow flow, ISymbol member, IEnumerable<IOperation> compared) {
            foreach (IOperation value in compared.Where(value => flow.ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(Modified)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ModifiedKey, value.Syntax.GetLocation(), DisplayName(member), value.Syntax));
        }

        return [
            new AnalyzerAction.MemberReference(host.Members("P:Eto.Forms.KeyEventArgs.Key", "P:Eto.Forms.KeyMonitorEventArgs.Key"), (found, analysis) => {
                if (TargetSymbol(found) is not { } member) return;
                DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                Report(analysis, flow, member, flow.Copies(found).SelectMany(key
                    => ExplicitParent(key) is { } use && DataFlow.Compared(use is IArgumentOperation { Parent: { } call } ? call : use, equalities) is var (left, right, _)
                        ? [SkipConversions(left) == key ? right : left]
                        : Tests(key)));
            }),
            new AnalyzerAction.MemberReference(host.Members("O:Eto.Forms.KeyEventArgs.IsKeyDown", "O:Eto.Forms.KeyEventArgs.IsKeyUp"), (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 0) is { } key)
                    Report(analysis, host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), call.TargetMethod, [key]);
            }),
        ];
    }
}
