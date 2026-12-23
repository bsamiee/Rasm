using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Semantics;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DeclaredOperations {
    extension(CompilationStart host) {
        internal IOperation? Declaration(ISymbol symbol, CancellationToken token, SemanticModel? model = null)
            => CallGraph.Node(symbol) is { DeclaringSyntaxReferences: [var source] } && host.Compilation.ContainsSyntaxTree(source.SyntaxTree)
                ? (model?.SyntaxTree == source.SyntaxTree ? model : host.Model(source.SyntaxTree)).GetOperation(source.GetSyntax(token), token)
                : null;

        internal IOperation? InitialValue(ISymbol member, CancellationToken token)
            => member.DeclaringSyntaxReferences is [var declaration] && host.Compilation.ContainsSyntaxTree(declaration.SyntaxTree)
            && (declaration.GetSyntax(token) switch {
                VariableDeclaratorSyntax field => field.Initializer,
                PropertyDeclarationSyntax property => property.Initializer,
                _ => null,
            }) is { Value: var source } && Expression(host.Model(source.SyntaxTree), source, token) is { } value ? SkipConversions(value) : null;

        internal IOperation? ReturnedValue(ISymbol member, CancellationToken token)
            => (member is IPropertySymbol property ? property.GetMethod : member) is IMethodSymbol { IsAsync: false } method
            && Block(host.Declaration(method, token)) is { } body ? SingleOperation(body) : null;

        internal IOperation? Callback(IOperation origin, CancellationToken token)
            => origin switch {
                IAnonymousFunctionOperation => origin,
                IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } local } => host.Declaration(local, token, origin.SemanticModel),
                _ => null,
            };
    }

    extension(IMethodSymbol method) {
        internal IEnumerable<IMethodSymbol> Alternatives(string? name = null)
            => from candidate in GetMethods(method.ContainingType, name ?? method.Name)
               where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic && candidate.IsVararg == method.IsVararg && !IsSame(candidate, method)
               select candidate.IsGenericMethod
                   ? candidate.Construct(method.TypeArguments, method.IsDefinition
                       ? [.. Enumerable.Repeat(NullableAnnotation.NotAnnotated, method.Arity)]
                       : method.TypeArgumentNullableAnnotations)
                   : candidate;

        internal bool HasSameResult(IMethodSymbol other)
            => method.RefKind == other.RefKind && method.ReturnNullableAnnotation == other.ReturnNullableAnnotation
            && SymbolEqualityComparer.IncludeNullability.Equals(method.ReturnType, other.ReturnType);

        internal bool HasParameters(ImmutableArray<IParameterSymbol> parameters, SymbolEqualityComparer? comparer = null)
            => method.Parameters.Length == parameters.Length && method.Parameters.Zip(parameters, (left, right)
                => left.RefKind == right.RefKind && left.ScopedKind == right.ScopedKind && (comparer ?? SymbolEqualityComparer.IncludeNullability).Equals(left.Type, right.Type))
                .All(static same => same);
    }

    extension(InvocationExpressionSyntax invocation) {
        internal SimpleNameSyntax? InvokedName
            => invocation.Expression switch {
                MemberAccessExpressionSyntax access => access.Name,
                MemberBindingExpressionSyntax binding => binding.Name,
                SimpleNameSyntax simple => simple,
                _ => null,
            };
    }

    internal static IEnumerable<Edit> Retarget(IInvocationOperation call, IMethodSymbol method)
        => call.Syntax is InvocationExpressionSyntax { InvokedName: { } name } ? [
            name is GenericNameSyntax generic && generic.Arity == method.Arity ? Edits.Replace(name, $"{method}{generic.TypeArgumentList}") : Edits.Replace(name, $"{method}"),
            .. RetargetedLabels(call, method).Select(static pair => Edits.Replace(pair.Label, $"{pair.Target}")),
        ] : [];

    internal static IEnumerable<(IdentifierNameSyntax Label, IParameterSymbol Target)> RetargetedLabels(IInvocationOperation call, IMethodSymbol target)
        => call.Arguments.SelectMany(argument => argument is { Syntax: ArgumentSyntax { NameColon.Name: var label }, Parameter.Ordinal: var source }
            && source + (call.TargetMethod.ReducedFrom is null ? 0 : 1) - (target.ReducedFrom is null ? 0 : 1) is var ordinal
            && ordinal >= 0 && ordinal < target.Parameters.Length
                ? [(label, target.Parameters[ordinal])] : Enumerable.Empty<(IdentifierNameSyntax, IParameterSymbol)>());

    internal static IBlockOperation? Block(IOperation? operation)
        => operation switch {
            IMethodBodyBaseOperation method => method.BlockBody ?? method.ExpressionBody,
            ILocalFunctionOperation function => function.Body,
            IAnonymousFunctionOperation lambda => lambda.Body,
            IBlockOperation block => block,
            _ => null,
        };

    internal static IEnumerable<(IOperation Resource, ISymbol? Variable)> UsingResources(IOperation operation)
        => operation switch {
            IUsingOperation { Resources: var resource } => UsingResources(resource),
            IUsingDeclarationOperation { DeclarationGroup: var group } => UsingResources(group),
            IVariableDeclarationGroupOperation declarations
                => from declaration in declarations.Declarations
                   from declarator in declaration.Declarators
                   let initializer = declarator.GetVariableInitializer()
                   where initializer is not null
                   select (initializer.Value, (ISymbol?)declarator.Symbol),
            _ => [(operation, Variable(SkipConversions(operation)))],
        };

    internal static (ISymbol Member, IOperation Value)? MemberWrite(IOperation operation)
        => operation switch {
            IFieldInitializerOperation { InitializedFields: [var field], Value: var value } => (field, value),
            IPropertyInitializerOperation { InitializedProperties: [var property], Value: var value } => (property, value),
            ISimpleAssignmentOperation {
                Target: IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member },
                Value: var value,
            } => (member, value),
            _ => null,
        };

    internal static IEnumerable<ISymbol> StoredMembers(ISymbol input, IEnumerable<ISymbol> assignments)
        => input is IParameterSymbol
            ? input.ContainingType.GetMembers(input.Name).Where(member => member is IPropertySymbol && member.Locations.Any(location => location.IsInSource && input.Locations.Contains(location)))
                .Concat(assignments)
            : [input];

    internal static ISymbol? ReadOnlyVariable(IOperation instance)
        => SkipConversions(instance) switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } local => local.Local,
            IParameterReferenceOperation { Parameter.RefKind: RefKind.None } parameter => parameter.Parameter,
            IFieldReferenceOperation {
                Field: { IsReadOnly: true, RefKind: RefKind.None } field,
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } => field,
            _ => null,
        };

    internal static IEnumerable<IOperation> ExpandedArguments(IInvocationOperation call)
        => call.Arguments.SelectMany(static argument => SkipConversions(argument.Value) switch {
            IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
            ICollectionExpressionOperation { Elements: var elements } => elements,
            var branch => [branch],
        }).Select(SkipConversions);

    internal static IArgumentOperation? DelegateArgument(IOperation function)
        => ExplicitParent(function) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation argument ? argument : null;

    internal static IOperation? Expression(SemanticModel model, ExpressionSyntax syntax, CancellationToken token)
        => model.GetOperation(Iterate(syntax, static node => node is ParenthesizedExpressionSyntax group ? group.Expression : null).Last(), token);
}
