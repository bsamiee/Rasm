using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp.ControlFlow;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BypassedFactoryRule() : CompilationStartAnalyzer(Descriptors.BypassedFactory) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ImmutableArray<INamedTypeSymbol> outcomes = [.. new[] { package.Fin, package.Validation, package.Either, package.Option }.OfType<INamedTypeSymbol>()];
        if (outcomes.IsEmpty) return [];

        ThrowingFactoryRule.Raisers raisers = host.Table(static start => new ThrowingFactoryRule.Raisers(start));
        SourceGraph<IMethodSymbol, bool> graph = new((method, cancellation) => {
            ImmutableArray<IOperation> steps = [.. BodyOperations(method, host, cancellation)];
            return (steps.Any(step => step is not IMethodReferenceOperation && raisers.Raises(step, cancellation) is not null), [
                .. steps.SelectMany(static IEnumerable<IMethodSymbol> (step) => step switch {
                    IPropertyReferenceOperation { Property: var property } => new[] { IsWriteOnly(step) ? null : property.GetMethod, IsWrite(step) ? property.SetMethod : null }.OfType<IMethodSymbol>(),
                    IMethodReferenceOperation => [],
                    _ when TargetSymbol(step) is IMethodSymbol target => [target],
                    _ => [],
                }).Where(IsInSource).Select(static target => target.OriginalDefinition),
            ]);
        });
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, analysis)
                => operation is IObjectCreationOperation { Constructor: { } constructor, Arguments: { IsEmpty: false } arguments }
                    && analysis.ContainingSymbol is IMethodSymbol { IsStatic: true, MethodKind: MethodKind.Ordinary,
                        ReturnType: INamedTypeSymbol { TypeArguments: [.., var result] } outcome } factory
                    && IsSame(factory.ContainingType, constructor.ContainingType) && IsOneOf(outcome, outcomes)
                    && SymbolEqualityComparer.Default.Equals(result, constructor.ContainingType)
                    && Exposes(constructor.DeclaredAccessibility, factory.DeclaredAccessibility) && factory.Parameters.Length == arguments.Length
                    && factory.Parameters.All(parameter => arguments.Any(argument => IsSame(Variable(SkipConversions(argument.Value)), parameter)
                        && SymbolEqualityComparer.Default.Equals(parameter.Type, argument.Parameter?.Type)))
                    && RejectsInput(operation, factory, package, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    && !graph.From(constructor.OriginalDefinition, analysis.CancellationToken).Any(static raises => raises)
                        ? [Diagnostic.Create(Descriptors.BypassedFactory, operation.Syntax.GetLocation(), DisplayName(factory), constructor.ContainingType.Name)]
                        : []),
        ];
    }

    private static bool Exposes(Accessibility constructor, Accessibility factory)
        => constructor is not Accessibility.Private && (constructor is Accessibility.Public || constructor == factory
            || factory is Accessibility.Private or Accessibility.ProtectedAndInternal
            || (constructor is Accessibility.ProtectedOrInternal && factory is Accessibility.Protected or Accessibility.Internal));

    private static bool RejectsInput(IOperation creation, IMethodSymbol factory, LanguageExtSymbols package, DataFlow flow) {
        bool TestsInput(IOperation test)
            => flow.ReachingDefinitions(test).Any(origin => origin.DescendantsAndSelf(static part => part is not (INameOfOperation or IAnonymousFunctionOperation or ILocalFunctionOperation))
                .OfType<IParameterReferenceOperation>().Any(read => IsSame(read.Parameter.ContainingSymbol, factory)));

        IOperation? Prior(IOperation step)
            => step is IInvocationOperation call && InAssemblyOf(call.TargetMethod, package.Prelude) && package.IsResult(call.Type)
                && !IsOneOf(call.TargetMethod, package.Guards) ? Receiver(call) : package.NarrowedOperand(step);

        ImmutableArray<IOperation> results = [
            .. Root(creation).Descendants(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IReturnOperation>()
                .Select(static exit => exit.ReturnedValue).OfType<IOperation>().SelectMany(value => flow.ReachingDefinitions(value)),
        ];
        return results.Any(result => result.Syntax.Span.Contains(creation.Syntax.Span))
            && ((results.Any(package.IsRefusal) && flow.Guarded(creation, (condition, _) => TestsInput(condition)))
                || (FirstAncestor<IAnonymousFunctionOperation>(creation) is { } continuation
                    && DeclaredOperations.DelegateArgument(continuation) is { Parent: IInvocationOperation call }
                    && call.TargetMethod.Name is "Map" or "Select" or "Bind" or "SelectMany" && InAssemblyOf(call.TargetMethod, package.Prelude)
                    && Receiver(call) is { } source && flow.ReachingDefinitions(source, Prior).OfType<IInvocationOperation>()
                        .Any(guard => IsOneOf(guard.TargetMethod, package.Guards) && Argument(guard, 0) is { } test && TestsInput(test))));
    }

    private static IEnumerable<IOperation> BodyOperations(IMethodSymbol method, CompilationStart host, CancellationToken token)
        => from reference in CallGraph.Node(method).DeclaringSyntaxReferences
           from root in reference.GetSyntax(token) switch {
               TypeDeclarationSyntax type => type.Members.SelectMany(static member => member switch {
                   PropertyDeclarationSyntax { Initializer: { } initializer } property when !property.Modifiers.Any(SyntaxKind.StaticKeyword)
                       => [initializer.Value],
                   FieldDeclarationSyntax field when !field.Modifiers.Any(SyntaxKind.StaticKeyword)
                       => field.Declaration.Variables.Select(static variable => variable.Initializer?.Value).OfType<ExpressionSyntax>(),
                   _ => [],
               }).Cast<SyntaxNode>().Concat(type.BaseList?.Types.OfType<PrimaryConstructorBaseTypeSyntax>() ?? []),
               var declaration => [declaration],
           }
           from operation in host.Operation(root, token) is { } body
               ? (body is ILocalFunctionOperation local ? local.Body : body)?.DescendantsAndSelf(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation or INameOfOperation)) ?? []
               : []
           select operation;
}
