using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record RegistrationFact {
    internal sealed record Member(ISymbol Symbol) : RegistrationFact;

    internal sealed record Source(ISymbol? Symbol) : RegistrationFact;

    internal sealed record Value(ISymbol Destination, ISymbol Referenced) : RegistrationFact;

    internal sealed record ReaderArgument(IParameterSymbol Reader, IParameterSymbol Parameter) : RegistrationFact;

    internal sealed record IncompleteStore(INamedTypeSymbol Type) : RegistrationFact;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class RegistrationAnalyzer(OperationKind memberKind) : ScopeAnalyzer<RegistrationFact, CompilationAnalysisContext> {
    internal sealed override ImmutableArray<OperationKind> Kinds { get; } = [memberKind, OperationKind.Invocation];

    internal static bool IsPublic(ISymbol member)
        => ContainingSymbols(member).TakeWhile(static symbol => symbol is not INamespaceSymbol).All(static symbol => symbol.DeclaredAccessibility is Accessibility.Public);

    protected abstract IEnumerable<RegistrationFact> Registrations(IInvocationOperation call, OperationAnalysisContext analysis);

    protected abstract IEnumerable<Diagnostic> Find(ImmutableArray<RegistrationFact> facts, Func<ISymbol, bool> isRegistered, CompilationAnalysisContext end);

    protected static RegistrationFact Registration(IOperation origin)
        => ReferencedMember(origin) switch {
            null => new RegistrationFact.Source(TargetSymbol(origin) ?? Variable(origin)),
            ITypeParameterSymbol parameter => new RegistrationFact.Source(parameter),
            var member => new RegistrationFact.Member(member),
        };

    protected sealed override IEnumerable<RegistrationFact> Facts(IOperation operation, OperationAnalysisContext analysis)
        => operation switch {
            IInvocationOperation { TargetMethod: var method } call => memberKind is OperationKind.TypeOf && (method.IsGenericMethod || method.ContainingType.IsGenericType)
                ? [
                    .. Registrations(call, analysis),
                    .. from row in Iterate(method.ContainingType, static type => type.ContainingType)
                           .SelectMany(static type => type.TypeParameters.Zip(type.TypeArguments, static (parameter, argument) => (Parameter: parameter, Argument: argument)))
                           .Concat(method.TypeParameters.Zip(method.TypeArguments, static (parameter, argument) => (Parameter: parameter, Argument: argument)))
                       where row.Argument is INamedTypeSymbol { IsGenericType: true } && IsInSource(row.Argument)
                       select new RegistrationFact.Value(row.Parameter, row.Argument),
                ]
                : Registrations(call, analysis),
            _ when ReferencedMember(operation) is
                    (INamedTypeSymbol { IsGenericType: true, IsUnboundGenericType: false } or IMethodSymbol { ContainingType.IsGenericType: true }) and var member
                && Destination(operation, analysis.ContainingSymbol) is { } source => [new RegistrationFact.Value(source, member)],
            _ => [],
        };

    protected sealed override IEnumerable<Diagnostic> Find(ImmutableArray<RegistrationFact> facts, CompilationAnalysisContext end) {
        ImmutableHashSet<ISymbol> registered = [with(DeclarationComparer.s_shared), .. facts.OfType<RegistrationFact.Member>().Select(static fact => fact.Symbol)];
        ImmutableHashSet<ISymbol> sources = [with(DeclarationComparer.s_shared), .. facts.OfType<RegistrationFact.Source>().Select(static fact => fact.Symbol).OfType<ISymbol>()];
        ILookup<ISymbol, ISymbol> values = facts.OfType<RegistrationFact.Value>().ToLookup(static fact => fact.Referenced, static fact => fact.Destination, DeclarationComparer.s_shared);
        bool hasUnresolvedSource = facts.Any(static fact => fact is RegistrationFact.Source { Symbol: null }) || !sources.IsSubsetOf(values.SelectMany(static row => row));
        return Find(facts, member => registered.Contains(member) || values[member].Any(source => hasUnresolvedSource || sources.Contains(source)), end);
    }

    private static ISymbol? ReferencedMember(IOperation operation)
        => operation switch {
            ITypeOfOperation reference => reference.TypeOperand,
            IMethodReferenceOperation reference => reference.Method,
            _ => null,
        };

    private static ISymbol? Destination(IOperation value, ISymbol container)
        => (from ancestor in Iterate(value.Parent, static ancestor => ancestor.Parent).TakeWhile(static ancestor => ancestor is not IBlockOperation)
            let target = ancestor switch {
                IReturnOperation => CallGraph.EnclosingFunction(ancestor) switch {
                    IAnonymousFunctionOperation function => function.Symbol,
                    ILocalFunctionOperation function => function.Symbol,
                    _ => AssociatedMember(container),
                },
                IArgumentOperation { Parameter: { } parameter } when IsInSource(parameter) => parameter,
                IFieldInitializerOperation { InitializedFields: [var field, ..] } => field,
                IPropertyInitializerOperation { InitializedProperties: [var property, ..] } => property,
                IVariableDeclaratorOperation declarator => declarator.Symbol,
                ISimpleAssignmentOperation { Target: var assigned } => TargetSymbol(assigned) ?? Variable(assigned),
                _ => null,
            }
            where target is not null
            select target).FirstOrDefault();
}
