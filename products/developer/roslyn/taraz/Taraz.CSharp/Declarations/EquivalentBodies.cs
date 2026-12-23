using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Declarations;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DuplicateBodyRule() : CompilationStartAnalyzer(Descriptors.DuplicateBody) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        IMethodSymbol? currentMethod = GetMethods(host.Type(typeof(MethodBase)), nameof(MethodBase.GetCurrentMethod)).FirstOrDefault();
        IMethodSymbol? entryPoint = host.Compilation.GetEntryPoint(token);
        return [
            new AnalyzerAction.NamedType(type => type.GetMembers().OfType<IMethodSymbol>().Where(CanShareBody).Skip(1).Any() ? new MethodBodies(type, currentMethod, entryPoint) : null),
        ];
    }

    private static bool CanShareBody(IMethodSymbol method)
        => method is {
            MethodKind: MethodKind.Ordinary, DeclaredAccessibility: not Accessibility.Public,
            IsAsync: false, IsVirtual: false, IsOverride: false, IsPartialDefinition: false, PartialDefinitionPart: null, Arity: 0,
            ReturnsByRef: false, ReturnsByRefReadonly: false, ExplicitInterfaceImplementations.IsEmpty: true, IsImplicitlyDeclared: false,
        } && !ImplementsInterfaceMember(method);

    private sealed record Body(IMethodSymbol Method, ImmutableArray<OperationShape> Operations, ImmutableArray<(ForEachStatementInfo Enumerator, RefKind Element)> Iterations) {
        private readonly int _hash = Operations.Aggregate(
            (Method.IsStatic, Method.IsReadOnly, Method.Parameters.Length).GetHashCode(), static (hash, operation) => (hash, operation).GetHashCode());

        public override int GetHashCode() => _hash;

        public bool Equals([NotNullWhen(true)] Body? other)
            => other is not null && _hash == other._hash && Method.IsStatic == other.Method.IsStatic && Method.IsReadOnly == other.Method.IsReadOnly
            && Method.HasSameResult(other.Method) && Method.HasParameters(other.Method.Parameters)
            && Operations.SequenceEqual(other.Operations) && Iterations.SequenceEqual(other.Iterations);
    }

    private sealed class MethodBodies(INamedTypeSymbol type, IMethodSymbol? currentMethod, IMethodSymbol? entryPoint) : ScopeAnalyzer<Body, SymbolAnalysisContext> {
        internal override bool ReadsBlocks => true;

        protected override IEnumerable<Body> Facts(OperationBlockAnalysisContext block)
            => block.OwningSymbol is IMethodSymbol method && !IsSame(method, entryPoint) && IsSame(method.ContainingType, type) && CanShareBody(method)
                && method.GetAttributes().IsEmpty && method.GetReturnTypeAttributes().IsEmpty
                && method.Parameters.All(static parameter
                    => parameter is { RefKind: RefKind.None, ScopedKind: ScopedKind.None, IsParams: false, IsOptional: false } && parameter.GetAttributes().IsEmpty)
                && block.OperationBlocks is [var operation] && DeclaredOperations.Block(operation) is { } root
                && root.DescendantsAndSelf().ToImmutableArray() is var operations
                && operations.OfType<IForEachLoopOperation>().Select(loop => loop is {
                    Syntax: CommonForEachStatementSyntax statement, SemanticModel: { } model, Locals: [var element],
                } ? (Enumerator: model.GetForEachStatementInfo(statement), Element: element.RefKind) : default).ToImmutableArray() is var iterations
                && iterations.All(static iteration => iteration.Enumerator.ElementType is not null)
                && operations.Where(static part => part is IBinaryOperation or IUnaryOperation or IInvocationOperation or IObjectCreationOperation or IConditionalOperation
                    or ISwitchExpressionOperation or IAssignmentOperation or IWithOperation or IInterpolationOperation).Skip(1).Any()
                && method.Parameters.Concat(operations.SelectMany(DeclaredVariables)).Distinct(SymbolEqualityComparer.Default)
                    .Select(static (variable, index) => (Variable: variable, Index: index))
                    .ToImmutableDictionary(static row => row.Variable, static row => row.Index, SymbolEqualityComparer.Default) is var ordinals
                && operations.Select(part => OperationShape.Of(part, variable => ordinals.TryGetValue(variable, out int ordinal) ? ordinal : null, currentMethod))
                    .ToImmutableArray() is var shapes
                && shapes.All(static shape => shape.Kind is not OperationKind.None)
                    ? [new(method, shapes, iterations)]
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Body> facts, SymbolAnalysisContext end)
            => from copies in facts.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal)
                   .ThenBy(static body => body.Method.Locations[0].SourceSpan.Start).GroupBy(static body => body)
               let origin = copies.Key.Method
               from copy in copies.Skip(1).Select(static body => body.Method)
               where !string.Equals(copy.Name, origin.Name, StringComparison.Ordinal)
               select Diagnostic.Create(Descriptors.DuplicateBody, copy.Locations[0], [origin.Locations[0]], copy.Name, origin.Name);

        private static IEnumerable<ISymbol> DeclaredVariables(IOperation operation)
            => operation switch {
                IAnonymousFunctionOperation function => function.Symbol.Parameters,
                IVariableDeclaratorOperation declarator => [declarator.Symbol],
                ILocalReferenceOperation { IsDeclaration: true, Local: var local } => [local],
                IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
                IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
                IListPatternOperation { DeclaredSymbol: { } local } => [local],
                _ => [],
            };
    }
}
