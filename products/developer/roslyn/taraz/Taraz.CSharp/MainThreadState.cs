using System.Runtime.InteropServices;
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DesktopAfterStaRule() : CompilationStartAnalyzer(Descriptors.DesktopAfterSta) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? import = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");

        string? Entry(IMethodSymbol method)
            => method.GetDllImportData() is { ModuleName: "user32" or "user32.dll" } native ? native.EntryPointName ?? method.Name
                : FindAttribute(method, import) is { ConstructorArguments: [{ Value: "user32" or "user32.dll" }] } library
                    ? library.NamedArguments.FirstOrDefault(static pair => pair.Key is nameof(DllImportAttribute.EntryPoint)).Value.Value as string ?? method.Name
                    : null;

        static IEnumerable<IInvocationOperation> Calls(IOperation body)
            => body.Descendants().OfType<IInvocationOperation>().Where(call => ContainingBody(call) == body);

        static ISymbol? Storage(IOperation value)
            => value.Parent switch {
                ISimpleAssignmentOperation assignment => ReferencedSymbol(assignment.Target),
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation local } => local.Symbol,
                _ => null,
            };

        ISymbol? Selected(IInvocationOperation call)
            => Entry(call.TargetMethod) is "SetThreadDesktop" && Argument(call, 0) is { } argument ? ReferencedSymbol(argument) : null;

        bool Selects(IInvocationOperation call, ISymbol desktop, CancellationToken cancellation)
            => IsSame(Selected(call), desktop)
                || (call.TargetMethod.DeclaringSyntaxReferences is [var declaration]
                    && host.Operation(declaration.GetSyntax(cancellation), cancellation) is { } helper
                    && Calls(helper).Select(Selected).Any(selected => IsSame(selected, desktop)
                        || call.Arguments.Any(argument => IsSame(argument.Parameter, selected) && IsSame(ReferencedSymbol(argument.Value), desktop))));

        bool SwitchesDesktop(IBlockOperation body, CancellationToken cancellation) {
            IInvocationOperation[] calls = [.. Calls(body)];
            return !calls.Any(call => IsSame(call.TargetMethod.ContainingType, host.Type(typeof(Thread))) && call.TargetMethod.Name is nameof(Thread.SetApartmentState)
                    && Argument(call, 0) is { ConstantValue.Value: (int)ApartmentState.Unknown })
                && calls.Any(created => Entry(created.TargetMethod) is "CreateDesktopW" or "CreateDesktopA" or "CreateDesktopExW" or "CreateDesktopExA"
                    && Storage(created) is { } desktop
                    && calls.Any(call => call.Syntax.SpanStart > created.Syntax.SpanStart && Selects(call, desktop, cancellation)));
        }

        return [
            new AnalyzerAction.MemberReference(host.Members($"O:{typeof(Thread).FullName}.{nameof(Thread.SetApartmentState)}"), (operation, analysis)
                => operation is IInvocationOperation { Instance: { } thread, Arguments: [{ Value.ConstantValue.Value: (int)ApartmentState.STA }] } call
                    && ContainingBody(call).Descendants().OfType<IObjectCreationOperation>().Any(creation
                        => IsSame(creation.Type, call.TargetMethod.ContainingType) && creation.Syntax.SpanStart < call.Syntax.SpanStart
                        && IsSame(Storage(creation), ReferencedSymbol(thread))
                        && creation.Arguments is [{ Value: var start }, ..] && Lambda(start) is { } action
                        && SwitchesDesktop(action.Body, analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.DesktopAfterSta, call.Syntax.GetLocation(), thread.Syntax)]
                    : []),
        ];
    }
}
