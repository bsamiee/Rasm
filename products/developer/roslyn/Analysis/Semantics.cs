using System.Collections.Immutable;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Semantics {

    // --- [REPORTS]

    internal static readonly SymbolDisplayFormat s_shown
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    internal static Location Named(IOperation operation)
        => operation.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } syntax
            ? Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(access.Name.SpanStart, syntax.Span.End))
            : operation.Syntax.GetLocation();

    // --- [SYMBOLS]

    internal static ImmutableArray<IMethodSymbol> Members(INamedTypeSymbol? owner, params ImmutableArray<string> names)
        => [.. names.SelectMany(name => owner?.GetMembers(name) ?? []).OfType<IMethodSymbol>()];

    internal static bool Same(ISymbol? symbol, ISymbol? other) => symbol is not null && other is not null && DeclarationComparer.s_shared.Equals(symbol, other);

    internal static bool Among<T>(ISymbol? symbol, ImmutableArray<T> members) where T : class, ISymbol
        => symbol is not null && members.CastArray<ISymbol>().Contains(symbol, DeclarationComparer.s_shared);

    internal static IEnumerable<T> Chain<T>(T? seed, Func<T, T?> next) where T : class {
        for (T? held = seed; held is not null; held = next(held)) yield return held;
    }

    internal static IEnumerable<TNode> Reached<TNode>(IEnumerable<TNode> seeds, Func<TNode, IEnumerable<TNode>> next, IEqualityComparer<TNode>? comparer = null) {
        HashSet<TNode> seen = [with(comparer)];
        Queue<TNode> pending = new(seeds.Where(seen.Add));
        while (pending.Count > 0) {
            TNode held = pending.Dequeue();
            yield return held;
            foreach (TNode found in next(held).Where(seen.Add)) pending.Enqueue(found);
        }
    }

    internal static IEnumerable<ISymbol> Containers(ISymbol? symbol) => Chain(symbol, static held => held.ContainingSymbol);

    internal static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => Chain(type, static held => held.BaseType);

    internal static ISymbol Enclosing(ISymbol symbol)
        => Containers(symbol).First(static held => held is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction });

    internal static bool Derives(ITypeSymbol? type, INamedTypeSymbol root) => Bases(type).Any(held => Same(held, root));

    internal static AttributeData? Marked(ISymbol symbol, INamedTypeSymbol? attribute)
        => symbol.GetAttributes().FirstOrDefault(data => attribute is not null && Same(data.AttributeClass, attribute));

    internal static bool Shipped(ISymbol? symbol, INamedTypeSymbol? package)
        => symbol is not null && package is not null && !Sourced(symbol) && SymbolEqualityComparer.Default.Equals(symbol.ContainingAssembly, package.ContainingAssembly);

    internal static bool Sourced(ISymbol symbol) => symbol.Locations.Any(static location => location.IsInSource);

    internal static bool Befriended(Host host)
        => host.Type(typeof(InternalsVisibleToAttribute)) is var friend
        && (host.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue("build_property.TestAssemblyName", out string? named) ? named : null) is var tests
        && host.Compilation.Assembly.GetAttributes().Any(mark => Same(mark.AttributeClass, friend) && mark.ConstructorArguments is [{ Value: string name }]
            && !(AssemblyIdentity.TryParseDisplayName(name, out AssemblyIdentity? identity) && string.Equals(identity.Name, tests, StringComparison.OrdinalIgnoreCase)));

    internal static bool FixedDispatch(IMethodSymbol method)
        => method.IsSealed || method.ContainingType.IsSealed || method is { IsVirtual: false, IsOverride: false, IsAbstract: false };

    internal static bool Exposed(ISymbol symbol)
        => symbol is IPropertySymbol { ExplicitInterfaceImplementations.IsEmpty: false } or IEventSymbol { ExplicitInterfaceImplementations.IsEmpty: false }
            or IMethodSymbol { ExplicitInterfaceImplementations.IsEmpty: false }
        || Containers(symbol).TakeWhile(static held => held is not INamespaceSymbol)
            .All(static held => held.DeclaredAccessibility is Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal || held is IParameterSymbol);

    internal static bool Mentions(ITypeSymbol type, ITypeParameterSymbol held)
        => SymbolEqualityComparer.Default.Equals(type, held) || type switch {
            INamedTypeSymbol named => named.TypeArguments.Any(argument => Mentions(argument, held))
                || (named.ContainingType is { } owner && Mentions(owner, held)),
            IArrayTypeSymbol array => Mentions(array.ElementType, held),
            IPointerTypeSymbol pointer => Mentions(pointer.PointedAtType, held),
            IFunctionPointerTypeSymbol { Signature: var signature }
                => Mentions(signature.ReturnType, held) || signature.Parameters.Any(parameter => Mentions(parameter.Type, held)),
            _ => false,
        };

    internal static bool Implements(IMethodSymbol method, ISymbol member)
        => Same(method, member) || (member.ContainingType?.TypeKind is TypeKind.Interface && Contracts(method).Any(contract => Same(contract, member)));

    internal static IEnumerable<ISymbol> Contracts(ISymbol member)
        => member.ContainingType is { AllInterfaces.IsEmpty: false } owner && member.Kind is SymbolKind.Method or SymbolKind.Property or SymbolKind.Event
            ? from face in owner.AllInterfaces
              from contract in member.DeclaredAccessibility is Accessibility.Public ? face.GetMembers(member.Name) : face.GetMembers()
              where contract.Kind == member.Kind && Same(owner.FindImplementationForInterfaceMember(contract), member)
              select contract
            : [];

    internal static bool Contracted(ISymbol member) => Contracts(member).Any();

    internal static IEnumerable<ISymbol> Fulfilled(ISymbol member) => Overridden(member).SelectMany(static held => Contracts(held).Prepend(held));

    internal static bool Fulfills(IMethodSymbol method, Func<ISymbol, bool> contract) => Fulfilled(method).Any(contract);

    internal static ITypeSymbol? Typed(ISymbol? member)
        => member switch {
            IMethodSymbol method => method.ReturnType,
            IPropertySymbol property => property.Type,
            IFieldSymbol field => field.Type,
            ILocalSymbol local => local.Type,
            IParameterSymbol parameter => parameter.Type,
            _ => null,
        };

    internal static ISymbol Member(ISymbol symbol) => symbol is IMethodSymbol { AssociatedSymbol: { } associated } ? associated : symbol;

    internal static IEnumerable<ISymbol> Overridden(ISymbol? member)
        => Chain(member, static held => held switch {
            IMethodSymbol method => method.OverriddenMethod,
            IPropertySymbol property => property.OverriddenProperty,
            IEventSymbol notification => notification.OverriddenEvent,
            _ => null,
        });

    internal static string Label(ISymbol member)
        => member is IMethodSymbol { MethodKind: MethodKind.Constructor } ? $"new {member.ContainingType.Name}" : $"{member.ContainingType.Name}.{member.Name}";

    internal static ISymbol Declaration(ISymbol value)
        => value switch {
            IMethodSymbol { ReducedFrom: { } method } => Declaration(method),
            IMethodSymbol { AssociatedExtensionImplementation: { } implementation } => implementation.OriginalDefinition,
            IMethodSymbol { PartialDefinitionPart: { } method } => method.OriginalDefinition,
            IPropertySymbol { PartialDefinitionPart: { } property } => property.OriginalDefinition,
            IEventSymbol { PartialDefinitionPart: { } notification } => notification.OriginalDefinition,
            _ => value.OriginalDefinition,
        };

    // --- [OPERATIONS]

    internal static T? Ancestor<T>(IOperation operation, Func<T, bool> wanted) where T : class, IOperation
        => Chain(operation.Parent, static held => held.Parent).OfType<T>().FirstOrDefault(wanted);

    internal static bool Inside<T>(IOperation operation) where T : class, IOperation => Ancestor<T>(operation, static _ => true) is not null;

    internal static IOperation? Consumer(IOperation operation)
        => Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not IConversionOperation { IsImplicit: true, OperatorMethod: null });

    internal static bool Discarded(IInvocationOperation call)
        => Consumer(Chain<IOperation>(call, static held => Consumer(held) is IConditionalAccessOperation access && Stripped(access.WhenNotNull) == held ? access : null).Last())
            is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation or IParameterReferenceOperation { Parameter.IsDiscard: true } };

    internal static bool CapturesText(IOperation expression, INamedTypeSymbol? caller)
        => caller is not null && Chain(expression, static held => held.Parent).Any(held => held.Parent switch {
            IArgumentOperation { Parameter: { } parameter, Parent: var call } => Captured(call, parameter.Name, caller),
            IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call when receiver == held
                => Captured(call, method.ReducedFrom?.Parameters[0].Name ?? method.ContainingType.ExtensionParameter?.Name, caller),
            _ => false,
        });

    private static bool Captured(IOperation? call, string? name, INamedTypeSymbol caller)
        => name is not null && (call switch {
            IInvocationOperation invocation => invocation.Arguments,
            IObjectCreationOperation creation => creation.Arguments,
            IPropertyReferenceOperation indexer => indexer.Arguments,
            _ => [],
        }).Any(argument => argument is { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
            && Marked(parameter, caller)?.ConstructorArguments is [{ Value: string captured }]
            && string.Equals(name, captured, StringComparison.Ordinal));

    internal static bool Quoted(IOperation operation, Host host)
        => (host.Type(typeof(Expression<>)) is { } tree && Ancestor<IConversionOperation>(operation, cast => Same(cast.Type, tree)) is not null)
        || CapturesText(operation, host.Type(typeof(CallerArgumentExpressionAttribute)));

    internal static IOperation Stripped(IOperation operation)
        => operation is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion ? Stripped(conversion.Operand) : operation;

    internal static bool Null(IOperation value) => value.ConstantValue is { HasValue: true, Value: null };

    internal static IAnonymousFunctionOperation? Lambda(IOperation value)
        => Stripped(value) is IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } ? function : null;

    internal static ISymbol? Variable(IOperation reference)
        => reference switch {
            IParameterReferenceOperation parameter => parameter.Parameter,
            ILocalReferenceOperation local => local.Local,
            _ => null,
        };

    internal static ISymbol? Holder(IOperation value)
        => Stripped(value) switch {
            IFieldReferenceOperation reference => reference.Field,
            IPropertyReferenceOperation reference => reference.Property,
            var held => Variable(held),
        };

    internal static IEnumerable<IOperation> References(IOperation operation, ISymbol variable)
        => Root(operation).DescendantsAndSelf().Where(held => Same(Variable(held), variable));

    internal static IOperation? Argument(IInvocationOperation call, int ordinal) => call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == ordinal)?.Value;

    internal static IOperation? Sole(IBlockOperation body)
        => body.Operations switch {
            [var step, ..] steps when steps.Length is 1 || steps is [_, IReturnOperation { ReturnedValue: null, IsImplicit: true }] => step switch {
                IReturnOperation { ReturnedValue: { } returned } => Stripped(returned),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                IReturnOperation { IsImplicit: true } => null,
                _ => step,
            },
            _ => null,
        };

    internal static IOperation? Receiver(IInvocationOperation call)
        => call.Instance ?? call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value;

    internal static bool Parameterless(IInvocationOperation call)
        => (call.Instance is not null || call.TargetMethod.IsExtensionMethod) && call.Arguments.Length == (call.Instance is null ? 1 : 0);

    internal static IOperation Root(IOperation operation) => Chain(operation, static held => held.Parent).Last();

    internal static IOperation Extent(IOperation operation)
        => Chain(operation, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).LastOrDefault() ?? operation;

    internal static ITypeSymbol? Returning(IOperation site, CancellationToken token)
        => Ancestor<IOperation>(site, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
            IAnonymousFunctionOperation function => function.Symbol.ReturnType,
            ILocalFunctionOperation function => function.Symbol.ReturnType,
            _ => Typed(site.SemanticModel?.GetEnclosingSymbol(site.Syntax.SpanStart, token)),
        };

    internal static IEnumerable<ISymbol> Assigned(IOperation operation)
        => operation switch {
            IAssignmentOperation { Target: var target } => Assignees(target),
            IIncrementOrDecrementOperation { Target: var target } => Assignees(target),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Value: var target } => Assignees(target),
            IForEachLoopOperation { LoopControlVariable: not IVariableDeclaratorOperation and var target } => Assignees(target),
            IVariableDeclaratorOperation declarator when declarator.Initializer is not null || declarator.Parent is IForEachLoopOperation or ICatchClauseOperation
                => [declarator.Symbol],
            IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
            IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
            IListPatternOperation { DeclaredSymbol: { } local } => [local],
            _ => [],
        };

    private static IEnumerable<ISymbol> Assignees(IOperation target)
        => target switch {
            ITupleOperation tuple => tuple.Elements.SelectMany(static element => Assignees(element)),
            IDeclarationExpressionOperation { Expression: var declared } => Assignees(declared),
            _ => Variable(target) is { } variable ? [variable] : [],
        };

    private static IOperation Assignee(IOperation reference)
        => Chain(reference, static held => held.Parent is ITupleOperation or IDeclarationExpressionOperation ? held.Parent : null).Last();

    internal static bool Written(IOperation reference)
        => Assignee(reference) is var target && target.Parent switch {
            IAssignmentOperation assignment => assignment.Target == target,
            IForEachLoopOperation loop => loop.LoopControlVariable == target,
            IIncrementOrDecrementOperation or IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } => true,
            _ => false,
        };

    internal static bool Overwritten(IOperation reference)
        => Written(reference) && Assignee(reference).Parent is ISimpleAssignmentOperation or IDeconstructionAssignmentOperation or IForEachLoopOperation
            or IArgumentOperation { Parameter.RefKind: RefKind.Out };

    internal static bool Pure(IOperation operation)
        => operation switch { { ConstantValue.HasValue: true } or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation
                                  or IInstanceReferenceOperation or IAnonymousFunctionOperation => true,
            ILocalReferenceOperation local => local.Local.RefKind is RefKind.None,
            IParameterReferenceOperation parameter => parameter.Parameter.RefKind is RefKind.None,
            IFieldReferenceOperation { Field: { IsReadOnly: true, IsVolatile: false }, Instance: IInstanceReferenceOperation } => true,
            IDelegateCreationOperation creation => Pure(creation.Target),
            IMethodReferenceOperation reference => reference.Instance is null or IInstanceReferenceOperation,
            IConversionOperation { OperatorMethod: null, IsChecked: false, Conversion: { IsImplicit: true, IsUnion: false } } conversion => Pure(conversion.Operand),
            IUnaryOperation { OperatorMethod: null, IsChecked: false, Operand: var operand } => Pure(operand),
            IBinaryOperation { OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder) } binary
                when binary.Type?.TypeKind is not TypeKind.Dynamic && binary.Type?.SpecialType is not (SpecialType.System_Decimal or SpecialType.System_String)
                => Pure(binary.LeftOperand) && Pure(binary.RightOperand),
            ICoalesceOperation { ValueConversion.IsIdentity: true } or ITupleOperation or IConditionalOperation => operation.ChildOperations.All(Pure),
            _ => false,
        };

    internal static ISymbol? Target(IOperation operation)
        => operation switch {
            IInvocationOperation call => call.TargetMethod,
            IMemberReferenceOperation reference => reference.Member,
            IObjectCreationOperation creation => creation.Constructor,
            IConversionOperation conversion => conversion.OperatorMethod,
            IBinaryOperation binary => binary.OperatorMethod,
            IUnaryOperation unary => unary.OperatorMethod,
            ICompoundAssignmentOperation assignment => assignment.OperatorMethod,
            IIncrementOrDecrementOperation step => step.OperatorMethod,
            _ => null,
        };

    internal static (IOperation Subject, ImmutableArray<(IOperation Arm, IOperation? Test, IOperation? Guard)> Arms)? Dispatch(IOperation operation)
        => operation switch {
            ISwitchExpressionOperation expression => (expression.Value, [.. expression.Arms.Select(static arm => ((IOperation)arm, (IOperation?)arm.Pattern, arm.Guard))]),
            ISwitchOperation statement => (statement.Value, [
                .. statement.Cases.SelectMany(static section => section.Clauses).Select(static clause => clause switch {
                    IPatternCaseClauseOperation patterned => ((IOperation)patterned, (IOperation?)patterned.Pattern, patterned.Guard),
                    ISingleValueCaseClauseOperation valued => (valued, valued.Value, null),
                    IDefaultCaseClauseOperation => (clause, null, null),
                    _ => (clause, clause, null),
                }),
            ]),
            _ => null,
        };

    internal static bool CatchesAll(IOperation? test, IOperation? guard)
        => guard is null && test switch {
            null => true,
            IPatternOperation pattern => Open(pattern),
            _ => false,
        };

    private static bool Open(IPatternOperation pattern)
        => pattern switch {
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Open(either.LeftPattern) || Open(either.RightPattern),
            IBinaryPatternOperation both => Open(both.LeftPattern) && Open(both.RightPattern),
            IRecursivePatternOperation recursive
                => Whole(recursive.MatchedType, recursive) && recursive.PropertySubpatterns.IsEmpty && recursive.DeconstructionSubpatterns.All(Open),
            IDiscardPatternOperation => true,
            IDeclarationPatternOperation declaration => Whole(declaration.MatchedType, declaration),
            ITypePatternOperation type => Whole(type.MatchedType, type),
            INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } } => true,
            _ => false,
        };

    private static bool Whole(ITypeSymbol? matched, IPatternOperation tested)
        => matched is null or { SpecialType: SpecialType.System_Object } || SymbolEqualityComparer.Default.Equals(matched, tested.InputType);

    internal static bool Projects(IOperation result, IOperation subject, ISymbol? bound = null)
        => Stripped(result) switch {
            IBlockOperation { Operations: [.., IReturnOperation last] } => Projects(last, subject, bound),
            IReturnOperation { ReturnedValue: { } value } => Projects(value, subject, bound),
            IInvocationOperation call when !call.TargetMethod.ReturnsVoid
                => (call.Instance is { } instance && Projects(instance, subject, bound)) || call.Arguments.Any(argument => Projects(argument.Value, subject, bound)),
            IObjectCreationOperation made => made.Arguments.Any(argument => Projects(argument.Value, subject, bound)),
            IConversionOperation conversion => Projects(conversion.Operand, subject, bound),
            var value => SameValue(value, subject) || Same(Variable(value), bound),
        };

    internal static bool SameValue(IOperation? left, IOperation? right)
        => (left, right) switch {
            (ILocalReferenceOperation { Local: { RefKind: RefKind.None } first }, ILocalReferenceOperation second) => Same(first, second.Local),
            (IParameterReferenceOperation { Parameter: { RefKind: RefKind.None } first }, IParameterReferenceOperation second) => Same(first, second.Parameter),
            (IFieldReferenceOperation { Field: { IsReadOnly: true } first, Instance: var receiver }, IFieldReferenceOperation second)
                => SymbolEqualityComparer.Default.Equals(first, second.Field) && SameValue(receiver, second.Instance),
            (IInstanceReferenceOperation first, IInstanceReferenceOperation second)
                => first.ReferenceKind == second.ReferenceKind && SymbolEqualityComparer.Default.Equals(first.Type, second.Type),
            (null, null) => true,
            _ => false,
        };
}

internal sealed class DeclarationComparer : IEqualityComparer<ISymbol> {
    internal static readonly DeclarationComparer s_shared = new();

    public bool Equals(ISymbol? x, ISymbol? y) => x is null ? y is null : y is not null && SymbolEqualityComparer.Default.Equals(Declaration(x), Declaration(y));

    public int GetHashCode(ISymbol obj) => SymbolEqualityComparer.Default.GetHashCode(Declaration(obj));
}
