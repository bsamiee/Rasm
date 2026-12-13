using System.Collections.Concurrent;
using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal abstract record Rule {
    private Rule() { }

    internal abstract void Register(CompilationStartAnalysisContext start);

    internal sealed record Operations<T>(ImmutableArray<OperationKind> Kinds, Func<T, OperationAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule where T : IOperation {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterOperationAction(analysis => Emit(Find((T)analysis.Operation, analysis), analysis.ReportDiagnostic), Kinds);
    }

    internal sealed record Nodes(ImmutableArray<SyntaxKind> Kinds, Func<SyntaxNode, SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSyntaxNodeAction(analysis => Emit(Find(analysis.Node, analysis), analysis.ReportDiagnostic), Kinds);
    }

    internal sealed record Symbols(ImmutableArray<SymbolKind> Kinds, Func<ISymbol, SymbolAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSymbolAction(analysis => Emit(Find(analysis.Symbol, analysis), analysis.ReportDiagnostic), Kinds);
    }

    internal sealed record Trees(Func<SyntaxTree, SyntaxTreeAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSyntaxTreeAction(analysis => Emit(Find(analysis.Tree, analysis), analysis.ReportDiagnostic));
    }

    internal sealed record Blocks(Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterOperationBlockAction(analysis => Emit(Find(analysis), analysis.ReportDiagnostic));
    }

    internal sealed record Census<T>(
        ImmutableArray<OperationKind> Kinds,
        Func<IOperation, OperationAnalysisContext, IEnumerable<(ISymbol Key, T Seen)>> Sight,
        Func<OperationBlockAnalysisContext, IEnumerable<(ISymbol Key, T Seen)>> Survey,
        Func<Ledger<T>, CompilationAnalysisContext, IEnumerable<Diagnostic>> Reduce) : Rule {
        internal override void Register(CompilationStartAnalysisContext start) {
            ConcurrentDictionary<ISymbol, ImmutableArray<T>> seen = new(SymbolEqualityComparer.Default);
            ConcurrentDictionary<ISymbol, ImmutableArray<IOperation>> bodies = new(SymbolEqualityComparer.Default);
            void Record(IEnumerable<(ISymbol Key, T Seen)> sightings)
                => Emit(sightings, sighting => seen.AddOrUpdate(sighting.Key, _ => [sighting.Seen], (_, held) => held.Add(sighting.Seen)));
            if (!Kinds.IsEmpty) start.RegisterOperationAction(analysis => Record(Sight(analysis.Operation, analysis)), Kinds);
            start.RegisterOperationBlockAction(block => {
                ImmutableArray<IOperation> added = [
                    .. block.OperationBlocks.Where(static held => held is not (IAttributeOperation or IParameterInitializerOperation)).Select(static held => held switch {
                        ISymbolInitializerOperation initializer => initializer.Value,
                        IMethodBodyBaseOperation { BlockBody: { } body } => body,
                        IMethodBodyBaseOperation { ExpressionBody: { } body } => Sole(body) ?? body,
                        IBlockOperation { Syntax: ArrowExpressionClauseSyntax } body => Sole(body) ?? body,
                        _ => held,
                    }),
                ];
                bodies.AddOrUpdate(Member(block.OwningSymbol).OriginalDefinition, added, (_, held) => held.AddRange(added));
                Record(Survey(block));
            });
            start.RegisterCompilationEndAction(end => Emit(Reduce(
                new Ledger<T>(seen.ToImmutableDictionary(SymbolEqualityComparer.Default), symbol => bodies.TryGetValue(symbol.OriginalDefinition, out ImmutableArray<IOperation> held) ? held : []),
                end), end.ReportDiagnostic));
        }
    }
}

internal sealed record Ledger<T>(ImmutableDictionary<ISymbol, ImmutableArray<T>> Seen, Func<ISymbol, ImmutableArray<IOperation>> Bodies) {
    internal IEnumerable<TCase> Cases<TCase>(ISymbol key) where TCase : T => Seen.TryGetValue(key, out ImmutableArray<T> held) ? held.OfType<TCase>() : [];
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class RuleAnalyzer(params DiagnosticDescriptor[] rules) : DiagnosticAnalyzer {
    public sealed override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; } = [.. rules];

    protected virtual GeneratedCodeAnalysisFlags GeneratedCode => GeneratedCodeAnalysisFlags.None;

    public sealed override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCode);
        context.RegisterCompilationStartAction(start => Emit(Rules(start.Compilation), rule => rule.Register(start)));
    }

    private protected abstract IEnumerable<Rule> Rules(Compilation compilation);
}

public abstract class RuleSuppressor(params SuppressionDescriptor[] suppressions) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [.. suppressions];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context)
        => Emit(
            from diagnostic in context.ReportedDiagnostics
            from rule in SupportedSuppressions
            where string.Equals(rule.SuppressedDiagnosticId, diagnostic.Id, StringComparison.Ordinal) && Suppresses(rule, diagnostic, context)
            select Suppression.Create(rule, diagnostic),
            context.ReportSuppression);

    private protected abstract bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context);

    private protected static SyntaxNode? Site(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Semantics {

    // --- [REPORTS]

    internal static readonly SymbolDisplayFormat s_shown = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    internal static void Emit<T>(IEnumerable<T> found, Action<T> apply) {
        foreach (T item in found) apply(item);
    }

    internal static Location Named(IOperation operation)
        => operation.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } syntax
            ? Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(access.Name.SpanStart, syntax.Span.End))
            : operation.Syntax.GetLocation();

    // --- [SYMBOLS]

    internal static ImmutableArray<ISymbol> Declared(Compilation compilation, params string[] ids)
        => [.. ids.SelectMany(id => DocumentationCommentId.GetSymbolsForDeclarationId(id, compilation))];

    internal static ImmutableArray<IMethodSymbol> Members(INamedTypeSymbol? owner, params ImmutableArray<string> names)
        => [.. names.SelectMany(name => owner?.GetMembers(name) ?? []).OfType<IMethodSymbol>()];

    extension(WellKnownTypeProvider types) {
        internal INamedTypeSymbol? Resolved(Type type) => type.FullName is { } name ? types.GetOrCreateTypeByMetadataName(name) : null;

        internal ImmutableArray<INamedTypeSymbol> Present(params ImmutableArray<string> names) => [.. names.Select(types.GetOrCreateTypeByMetadataName).OfType<INamedTypeSymbol>()];
    }

    internal static bool Same(ISymbol? symbol, ISymbol? other)
        => symbol is not null && other is not null && SymbolEqualityComparer.Default.Equals(Declaration(symbol), Declaration(other));

    internal static bool Among<T>(ISymbol? symbol, ImmutableArray<T> members) where T : class, ISymbol
        => symbol is not null && members.Select(Declaration).Contains(Declaration(symbol), SymbolEqualityComparer.Default);

    internal static IEnumerable<T> Chain<T>(T? seed, Func<T, T?> next) where T : class {
        for (T? held = seed; held is not null; held = next(held)) yield return held;
    }

    internal static IEnumerable<ISymbol> Containers(ISymbol? symbol) => Chain(symbol, static held => held.ContainingSymbol);

    internal static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => Chain(type, static held => held.BaseType);

    internal static ISymbol Enclosing(ISymbol symbol)
        => Containers(symbol).First(static held => held is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction });

    internal static bool Derives(ITypeSymbol? type, INamedTypeSymbol root) => Bases(type).Any(held => Same(held, root));

    internal static AttributeData? Marked(ISymbol symbol, INamedTypeSymbol? attribute) => symbol.GetAttributes().FirstOrDefault(data => attribute is not null && Same(data.AttributeClass, attribute));

    internal static bool Sourced(ISymbol symbol) => symbol.Locations.Any(static location => location.IsInSource);

    internal static bool Exposed(ISymbol symbol)
        => symbol is IPropertySymbol { ExplicitInterfaceImplementations.IsEmpty: false } or IEventSymbol { ExplicitInterfaceImplementations.IsEmpty: false } or IMethodSymbol { ExplicitInterfaceImplementations.IsEmpty: false }
        || Containers(symbol).TakeWhile(static held => held is not INamespaceSymbol)
            .All(static held => held.DeclaredAccessibility is Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal || held is IParameterSymbol);

    internal static bool Mentions(ITypeSymbol type, ITypeParameterSymbol held)
        => SymbolEqualityComparer.Default.Equals(type, held)
        || (type is INamedTypeSymbol { TypeArguments: var arguments } && arguments.Any(argument => Mentions(argument, held)))
        || (type is IArrayTypeSymbol array && Mentions(array.ElementType, held));

    internal static bool Implements(IMethodSymbol method, ISymbol member) => Same(method, member) || Same(method.ContainingType?.FindImplementationForInterfaceMember(member), method);

    internal static bool Fulfills(IMethodSymbol method, Func<ISymbol, bool> contract)
        => Overridden(method).Any(contract)
        || method.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(member => contract(member) && Implements(method, member));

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

    private static ISymbol Declaration(ISymbol value)
        => (value is IMethodSymbol method ? method.AssociatedExtensionImplementation ?? method.ReducedFrom ?? method : value).OriginalDefinition;

    // --- [OPERATIONS]

    internal static T? Ancestor<T>(IOperation operation, Func<T, bool> wanted) where T : class, IOperation
        => Chain(operation.Parent, static held => held.Parent).OfType<T>().FirstOrDefault(wanted);

    internal static bool Inside<T>(IOperation operation) where T : class, IOperation => Ancestor<T>(operation, static _ => true) is not null;

    internal static IOperation? Consumer(IOperation operation)
        => Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not IConversionOperation { IsImplicit: true, OperatorMethod: null });

    internal static IOperation Stripped(IOperation operation)
        => Chain(operation, static held => held is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion ? conversion.Operand : null).Last();

    internal static IAnonymousFunctionOperation? Lambda(IOperation value) => Stripped(value) is IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } ? function : null;

    internal static ISymbol? Variable(IOperation reference)
        => reference switch {
            IParameterReferenceOperation parameter => parameter.Parameter,
            ILocalReferenceOperation local => local.Local,
            _ => null,
        };

    internal static IOperation? Sole(IBlockOperation body)
        => body.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true }).ToImmutableArray() is { Length: 1 } steps
            ? steps[0] switch {
                IReturnOperation { ReturnedValue: { } returned } => Stripped(returned),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                var step => step,
            }
            : null;

    internal static IOperation? Receiver(IInvocationOperation call)
        => call.Instance ?? call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value;

    internal static bool Parameterless(IInvocationOperation call) => (call.Instance is not null || call.TargetMethod.IsExtensionMethod) && call.Arguments.Length == (call.Instance is null ? 1 : 0);

    internal static IOperation Root(IOperation operation) => Chain(operation, static held => held.Parent).Last();

    internal static IOperation Extent(IOperation operation)
        => Chain(operation, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Last();

    internal static ITypeSymbol? Returning(IOperation site, CancellationToken token)
        => Ancestor<IOperation>(site, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
            IAnonymousFunctionOperation function => function.Symbol.ReturnType,
            ILocalFunctionOperation function => function.Symbol.ReturnType,
            _ => site.SemanticModel?.GetEnclosingSymbol(site.Syntax.SpanStart, token) switch {
                IMethodSymbol method => method.ReturnType,
                IPropertySymbol property => property.Type,
                IFieldSymbol field => field.Type,
                _ => null,
            },
        };

    internal static bool Written(IOperation reference)
        => Chain(reference, static held => held.Parent as ITupleOperation).Last() switch {
            { Parent: IAssignmentOperation assignment } outer => assignment.Target == outer,
            { Parent: IIncrementOrDecrementOperation or IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } } => true,
            _ => false,
        };

    internal static ISymbol? Target(IOperation operation)
        => operation switch {
            IInvocationOperation call => call.TargetMethod,
            IMemberReferenceOperation reference => reference.Member,
            IObjectCreationOperation creation => creation.Constructor,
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
}
