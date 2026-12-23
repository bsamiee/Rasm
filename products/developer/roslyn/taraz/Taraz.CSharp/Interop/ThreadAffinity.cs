using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Interop;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticAppKitStateRule() : CompilationStartAnalyzer(Descriptors.StaticAppKitState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:AppKit.NSApplication") is not { ContainingNamespace: var appKit, ContainingAssembly: var assembly }) return [];

        INamedTypeSymbol? threadSafe = host.Type("T:ObjCRuntime.ThreadSafeAttribute");
        bool IsAppKit(ITypeSymbol type) => IsSame(type.ContainingAssembly, assembly) && SymbolEqualityComparer.Default.Equals(type.ContainingNamespace, appKit);
        bool IsThreadSafe(ISymbol symbol)
            => (symbol is IPropertySymbol { GetMethod: { } getter } ? [getter, symbol] : new[] { symbol })
                .Concat(BaseTypesAndSelf(symbol.ContainingType))
                .Select(candidate => FindAttribute(candidate, threadSafe)).FirstOrDefault(static attribute => attribute is not null)
                is { ConstructorArguments: not [{ Value: false }] };
        return [
            new AnalyzerAction.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.ConstructorBody], (operation, analysis)
                => analysis.ContainingSymbol is { IsStatic: true } member
                    && (member is IMethodSymbol ? member.ContainingType : member) is { Name: var name }
                    ? from root in operation is IConstructorBodyOperation body
                          ? (body.BlockBody ?? body.ExpressionBody)?.Operations ?? []
                          : [operation]
                      where root is not ILocalFunctionOperation
                      from use in new[] {
                          root.Descendants(static parent => parent is not (IAnonymousFunctionOperation or ILocalFunctionOperation or INameOfOperation))
                              .FirstOrDefault(part => part is IObjectCreationOperation or IInvocationOperation or IPropertyReferenceOperation
                                      or IFieldReferenceOperation { Field.IsConst: false }
                                  && TargetSymbol(part) is { ContainingType: { } owner } target
                                  && (part is IObjectCreationOperation
                                      ? BaseTypesAndSelf(owner).Any(IsAppKit) && !IsThreadSafe(target)
                                      : OverriddenMembersAndSelf(target).FirstOrDefault(overridden => overridden.ContainingType is { } declaring && IsAppKit(declaring))
                                          is { } appKitMember && !IsThreadSafe(appKitMember))),
                      }.OfType<IOperation>()
                      select Diagnostic.Create(Descriptors.StaticAppKitState, use.Syntax.GetLocation(), name, use.Syntax)
                    : []),
        ];
    }
}
