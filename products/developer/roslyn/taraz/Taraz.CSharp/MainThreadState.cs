using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticAppKitStateRule() : CompilationStartAnalyzer(Descriptors.StaticAppKitState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type("T:AppKit.NSApplication") is { ContainingNamespace: var appKit, ContainingAssembly: var kit }
            && host.Type("T:ObjCRuntime.ThreadSafeAttribute") is var threadSafe
            ? [
                new AnalyzerAction.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.ConstructorBody], (found, analysis) => {
                    if (analysis.ContainingSymbol is { IsStatic: true } held
                        && Reached(found.ChildOperations, static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation or INameOfOperation
                            ? Enumerable.Empty<IOperation>() : operation.ChildOperations)
                            .FirstOrDefault(part => part is IObjectCreationOperation or IInvocationOperation or IPropertyReferenceOperation
                                or IFieldReferenceOperation { Field.IsConst: false }
                                && Target(part) is { ContainingType: { } owner } member && Same(owner.ContainingAssembly, kit)
                                && SymbolEqualityComparer.Default.Equals(owner.ContainingNamespace, appKit)
                                && Marked(member, threadSafe) is not { ConstructorArguments: not [{ Value: false }] }) is { } built)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.StaticAppKitState, built.Syntax.GetLocation(),
                            held is IMethodSymbol ? held.ContainingType.Name : held.Name, built.Syntax));
                }),
            ]
            : [];
}
