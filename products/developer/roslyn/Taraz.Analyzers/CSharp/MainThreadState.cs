using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticAppKitStateRule() : CompilationStartAnalyzer(Descriptors.StaticAppKitState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type("T:AppKit.NSApplication") is { ContainingNamespace: var appKit, ContainingAssembly: var kit }
            ? [
                new AnalyzerAction.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer], (found, analysis) => {
                    if (analysis.ContainingSymbol is { IsStatic: true } held
                        && Reached(found.ChildOperations, static operation => operation is IAnonymousFunctionOperation or INameOfOperation
                            ? Enumerable.Empty<IOperation>() : operation.ChildOperations)
                            .FirstOrDefault(part => part is IObjectCreationOperation or IInvocationOperation or IPropertyReferenceOperation
                                or IFieldReferenceOperation { Field.IsConst: false }
                                && Target(part)?.ContainingType is { } owner && Same(owner.ContainingAssembly, kit)
                                && SymbolEqualityComparer.Default.Equals(owner.ContainingNamespace, appKit)) is { } built)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.StaticAppKitState, built.Syntax.GetLocation(), held.Name, built.Syntax));
                }),
            ]
            : [];
}
