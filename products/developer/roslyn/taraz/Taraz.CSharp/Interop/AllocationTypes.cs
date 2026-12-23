using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;

namespace Taraz.CSharp.Interop;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AllocatedTypeCastRule() : CompilationStartAnalyzer(Descriptors.AllocatedTypeCast) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Members("M:Foundation.NSObject.Alloc(ObjCRuntime.Class)"), (operation, analysis)
                => operation is IInvocationOperation { TargetMethod: { ReturnType: INamedTypeSymbol allocated } method }
                    ? from value in host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).Copies(operation)
                      where value == operation || Variable(value) is not null
                      from target in TestedTypes(value)
                      where InheritsFrom(target, allocated) && !IsSame(target, allocated)
                      select Diagnostic.Create(Descriptors.AllocatedTypeCast, ExplicitParent(value)!.Syntax.GetLocation(), DisplayName(method), allocated.Name, target.Name)
                    : []),
        ];

    private static IEnumerable<ITypeSymbol> TestedTypes(IOperation value)
        => (ExplicitParent(value) switch {
            IConversionOperation { OperatorMethod: null, Type: { } target } => [target],
            IIsTypeOperation { TypeOperand: var target } => [target],
            IIsPatternOperation { Pattern: var pattern } => MatchedTypes(pattern),
            { } choice when SwitchArms(choice) is (var subject, var arms) && SkipConversions(subject) == value
                => arms.Select(static arm => arm.Test).OfType<IPatternOperation>().SelectMany(MatchedTypes),
            _ => [],
        }).OfType<ITypeSymbol>();

    private static IEnumerable<ITypeSymbol?> MatchedTypes(IPatternOperation pattern) => TypePatterns.Components(pattern).Select(TypePatterns.MatchedType);
}
