using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticAppKitStateRule() : CompilationStartAnalyzer(Descriptors.StaticAppKitState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type("T:AppKit.NSApplication") is { ContainingNamespace: var appKit, ContainingAssembly: var assembly }
            && host.Type("T:ObjCRuntime.ThreadSafeAttribute") is var threadSafe
            ? [
                new AnalyzerAction.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.ConstructorBody], (operation, analysis)
                    => analysis.ContainingSymbol is { IsStatic: true } member
                        && (member is IMethodSymbol ? member.ContainingType : member) is { Name: var name }
                        && operation.Descendants(static parent => parent is not (IAnonymousFunctionOperation or ILocalFunctionOperation or INameOfOperation))
                            .FirstOrDefault(part => part is IObjectCreationOperation or IInvocationOperation or IPropertyReferenceOperation
                                or IFieldReferenceOperation { Field.IsConst: false }
                                && TargetSymbol(part) is { ContainingType: { } owner } target && IsSame(owner.ContainingAssembly, assembly)
                                && SymbolEqualityComparer.Default.Equals(owner.ContainingNamespace, appKit)
                                && FindAttribute(target, threadSafe) is not { ConstructorArguments: not [{ Value: false }] }) is { } use
                            ? [Diagnostic.Create(Descriptors.StaticAppKitState, use.Syntax.GetLocation(), name, use.Syntax)]
                            : []),
            ]
            : [];
}
