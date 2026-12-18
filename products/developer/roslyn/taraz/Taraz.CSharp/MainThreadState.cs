using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DesktopAfterStaRule() : CompilationStartAnalyzer(Descriptors.DesktopAfterSta) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> setApartment = host.Members(
            $"O:{typeof(Thread).FullName}.{nameof(Thread.SetApartmentState)}", $"O:{typeof(Thread).FullName}.{nameof(Thread.TrySetApartmentState)}");
        if (setApartment.IsEmpty) return [];

        INamedTypeSymbol? import = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        ISymbol? entryPoint = host.Members("P:System.Runtime.InteropServices.LibraryImportAttribute.EntryPoint").FirstOrDefault();

        static bool IsUser32(string? module)
            => string.Equals(module, "user32", StringComparison.OrdinalIgnoreCase) || string.Equals(module, "user32.dll", StringComparison.OrdinalIgnoreCase);

        string? EntryName(IMethodSymbol method)
            => OriginalDeclaration(method) is not IMethodSymbol declaration ? null
                : declaration.GetDllImportData() is { ModuleName: var module } native && IsUser32(module) ? native.EntryPointName ?? declaration.Name
                : FindAttribute(declaration, import) is { ConstructorArguments: [{ Value: string libraryModule }] } library && IsUser32(libraryModule)
                    ? library.Option(entryPoint).Value as string ?? declaration.Name
                : null;

        static IEnumerable<IInvocationOperation> DirectCalls(IOperation body)
            => body.Descendants(static operation => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>();

        bool AttachesDesktop(IOperation body, bool followHelpers, CancellationToken cancellation)
            => DirectCalls(body).ToImmutableArray() is var calls
            && calls.FirstOrDefault(step => EntryName(step.TargetMethod) is "SetThreadDesktop"
                || (followHelpers && step.TargetMethod.DeclaringSyntaxReferences is [var declaration]
                    && host.Operation(declaration.GetSyntax(cancellation), cancellation) is { } helper
                    && AttachesDesktop(helper, followHelpers: false, cancellation))) is { } attach
            && !calls.Any(step => step.Syntax.SpanStart < attach.Syntax.SpanStart && IsOneOf(step.TargetMethod, setApartment)
                && Argument(step, 0) is { ConstantValue.Value: (int)ApartmentState.Unknown });

        return [
            new AnalyzerAction.MemberReference(setApartment, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } thread, Arguments: [{ Value.ConstantValue.Value: (int)ApartmentState.STA }] } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (ReferencedSymbol(thread) is IFieldSymbol or IPropertySymbol
                        ? ContainingBody(call).Descendants(static node => node is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                            .OfType<IObjectCreationOperation>()
                            .Where(creation => creation.Parent is ISimpleAssignmentOperation assignment
                                && IsSame(ReferencedSymbol(assignment.Target), ReferencedSymbol(thread))
                                && flow.Reaches(creation, call, static _ => false))
                        : flow.ReachingDefinitions(thread).OfType<IObjectCreationOperation>())
                        .Where(creation => IsSame(creation.Type, call.TargetMethod.ContainingType))
                        .Select(static creation => creation.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value)
                        .OfType<IOperation>()
                        .SelectMany(start => (SkipConversions(start) is IDelegateCreationOperation { Target: var target }
                            ? [target] : flow.ReachingDefinitions(start))
                            .SelectMany(origin => origin switch {
                                IAnonymousFunctionOperation { Body: var body } => [body],
                                IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } local }
                                    => Root(call).Descendants().OfType<ILocalFunctionOperation>().Where(function => IsSame(function.Symbol, local))
                                        .Select(static function => function.Body).OfType<IOperation>(),
                                IMethodReferenceOperation { Method.DeclaringSyntaxReferences: [var declaration] }
                                    when host.Operation(declaration.GetSyntax(analysis.CancellationToken), analysis.CancellationToken) is { } body => [body],
                                _ => [],
                            }))
                        .Any(body => AttachesDesktop(body, followHelpers: true, analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.DesktopAfterSta, call.Syntax.GetLocation(), thread.Syntax)]
                    : []),
        ];
    }
}
