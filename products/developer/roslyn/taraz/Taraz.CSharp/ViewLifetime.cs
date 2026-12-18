using System.Buffers;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Views {
    internal static IOperation? Source(IOperation operation, ImmutableArray<ISymbol> views)
        => operation switch {
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } when IsOneOf(method, views) => instance,
            IImplicitIndexerReferenceOperation { IndexerSymbol: var slice, Instance: var instance } when IsOneOf(slice, views) => instance,
            IPropertyReferenceOperation { Instance: { } instance, Property: var property } when IsOneOf(property, views) => instance,
            IConversionOperation { OperatorMethod: { } method, Operand: var operand } when IsOneOf(method, views) => operand,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BorrowedMemoryEscapeRule() : CompilationStartAnalyzer(Descriptors.BorrowedMemoryEscape) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Lifetimes lifetimes = host.Table(static held => new Lifetimes(held));
        return [
            new AnalyzerAction.Operation([OperationKind.Return, OperationKind.SimpleAssignment], (found, analysis) => {
                if (found is IReturnOperation { ReturnedValue: { } returned }) lifetimes.Check(found, returned, analysis);
                else if (found is ISimpleAssignmentOperation { Value: var assigned }) lifetimes.Check(found, assigned, analysis);
            }),
        ];
    }

    private static bool Alike(IOperation origin, IOperation resource)
        => (origin.Syntax == resource.Syntax && origin.Kind == resource.Kind)
        || (origin is IParameterReferenceOperation { Parameter: var parameter } && IsSame(Variable(resource), parameter));

    private static bool Outlives(IOperation found, SyntaxNode scope, DataFlow flow)
        => found switch {
            IReturnOperation or ISimpleAssignmentOperation { Target: IParameterReferenceOperation { Parameter.RefKind: RefKind.Out or RefKind.Ref } } => true,
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation }
                => flow.Reads(found).Any(read => !scope.Span.Contains(read.Syntax.Span) && ExplicitParent(read) is not (IIsPatternOperation or IBinaryOperation)),
            ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } target }
                => HasBackingField(target.Member) && !Root(found).Descendants().Any(held => held.Syntax != target.Syntax && IsSame(ReferencedSymbol(held), target.Member) && IsWrite(held)),
            _ => false,
        };

    private static IEnumerable<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> Declared(IVariableDeclarationGroupOperation declared, SyntaxNode scope)
        => from declaration in declared.Declarations
           from declarator in declaration.Declarators
           from value in declarator.Initializer is { Value: var value } ? [value] : ImmutableArray<IOperation>.Empty
           select (value, (ISymbol?)declarator.Symbol, scope);

    // --- [TABLES]

    private sealed class Lifetimes(CompilationStart host) {
        private static readonly string s_sequence = typeof(ReadOnlySequence<>).FullName;
        private static readonly ImmutableArray<string> s_views = [typeof(Memory<>).FullName, typeof(ReadOnlyMemory<>).FullName, typeof(Span<>).FullName, typeof(ReadOnlySpan<>).FullName];

        private readonly RuntimeSymbols _runtime = host.Table(static held => new RuntimeSymbols(held));

        private readonly ImmutableArray<ISymbol> _views = host.Members([.. s_views.Append(s_sequence).Select(static view => $"T:{view}")]);

        private readonly ImmutableArray<ISymbol> _lent = host.Members(
            $"T:{typeof(Memory<>).FullName}", $"T:{typeof(Span<>).FullName}", $"T:{typeof(ReadOnlySpan<>).FullName}");

        private readonly ImmutableArray<ISymbol> _lenders = host.Members($"T:{typeof(IMemoryOwner<>).FullName}", $"T:{typeof(IBufferWriter<>).FullName}");

        private readonly ImmutableArray<ISymbol> _contracts = host.Members($"P:{typeof(IMemoryOwner<>).FullName}.{nameof(IMemoryOwner<>.Memory)}");

        private readonly ImmutableArray<ISymbol> _narrowed = host.Members([
            .. s_views.Append(s_sequence).Select(static view => $"O:{view}.{nameof(Memory<>.Slice)}"),
            .. s_views.Select(static view => $"O:{view}.{WellKnownMemberNames.ImplicitConversionName}"),
            $"P:{typeof(Memory<>).FullName}.{nameof(Memory<>.Span)}", $"P:{typeof(ReadOnlyMemory<>).FullName}.{nameof(ReadOnlyMemory<>.Span)}",
            $"P:{s_sequence}.{nameof(ReadOnlySequence<>.First)}", $"P:{s_sequence}.FirstSpan",
        ]);

        private readonly ImmutableArray<ISymbol> _deferred = [
            .. (host.Type(typeof(Enumerable))?.GetMembers() ?? []).Where(static member => member is IMethodSymbol { ReturnType.OriginalDefinition.SpecialType: var made } method
                && made is SpecialType.System_Collections_Generic_IEnumerable_T && method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
            .. host.Table(static held => new LanguageExtSymbols(held)).Lifts,
        ];

        internal void Check(IOperation found, IOperation value, OperationAnalysisContext analysis) {
            if (Scopes(found).ToImmutableArray() is { IsEmpty: false } held
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && held.RemoveAll(scope => !Outlives(found, scope.Scope, flow)) is { IsEmpty: false } scopes
                && Lost(value, scopes, flow))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BorrowedMemoryEscape, value.Syntax.GetLocation(), value.Syntax));
        }

        private bool Lost(IOperation value, ImmutableArray<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> scopes, DataFlow flow)
            => SkipConversions(value) is IConditionalOperation { Condition: var tested, WhenTrue: var chosen, WhenFalse: { } otherwise }
                && scopes.Any(scope => Chosen(scope.Resource, tested) is not null)
                ? Lost(chosen, [.. scopes.Select(scope => Chosen(scope.Resource, tested) is { WhenTrue: var arm } ? (arm, scope.Variable, scope.Scope) : scope)], flow)
                    && Lost(otherwise, [.. scopes.Select(scope => Chosen(scope.Resource, tested) is { WhenFalse: { } arm } ? (arm, scope.Variable, scope.Scope) : scope)], flow)
                : Aliases(value, scopes, flow) || (flow.ReachingDefinitions(value, view => Views.Source(view, _narrowed)) is { IsEmpty: false } origins
                    && scopes.Select(scope => flow.ReachingDefinitions(scope.Resource)).Where(static resources => resources.Length is 1).SelectMany(static resources => resources)
                        .ToImmutableArray() is var released
                    && origins.All(origin => Released(origin, released)
                        || (Owner(origin) is { } owner && (Aliases(owner, scopes, flow)
                            || (flow.ReachingDefinitions(owner) is { IsEmpty: false } sources && sources.All(source => Released(source, released)))))
                        || Deferred(origin).Any(function => function.Descendants().Any(read => Variable(read) is { } variable && scopes.Any(scope => IsSame(scope.Variable, variable))))));

        private static bool Released(IOperation origin, ImmutableArray<IOperation> released) => released.Any(resource => Alike(origin, resource));

        private static IConditionalOperation? Chosen(IOperation resource, IOperation tested)
            => SkipConversions(resource) is IConditionalOperation { Condition: var condition } choice && IsSameValue(SkipConversions(condition), SkipConversions(tested)) ? choice : null;

        private static bool Aliases(IOperation value, ImmutableArray<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> scopes, DataFlow flow)
            => TraverseBreadthFirst([SkipConversions(value)], held => flow.Definitions(held) is [var write] ? write switch {
                IVariableDeclaratorOperation { Initializer.Value: var given } => [SkipConversions(given)],
                ISimpleAssignmentOperation { Value: var given } => [SkipConversions(given)],
                _ => [],
            } : []).Any(held => Variable(held) is { } variable && scopes.Any(scope => IsSame(scope.Variable, variable)));

        // --- [SCOPES]

        private IEnumerable<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> Scopes(IOperation site)
            => Iterate(site.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .SelectMany(held => Scoped(held, site.Syntax.Span));

        private IEnumerable<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> Scoped(IOperation held, TextSpan site)
            => held switch {
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => Declared(group, held.Syntax),
                IUsingOperation { Resources: var resource } => [(resource, Variable(SkipConversions(resource)), held.Syntax)],
                IBlockOperation { Operations: var steps } => steps.TakeWhile(step => step.Syntax.SpanStart < site.Start).OfType<IUsingDeclarationOperation>()
                    .SelectMany(step => Declared(step.DeclarationGroup, held.Syntax)),
                ITryOperation { Finally: { Operations: var steps } cleanup } when !cleanup.Syntax.Span.Contains(site)
                    => steps.Select(Disposed).OfType<IOperation>().Select(resource => (resource, Variable(SkipConversions(resource)), held.Syntax)),
                _ => [],
            };

        private IOperation? Disposed(IOperation? step)
            => step switch {
                IExpressionStatementOperation { Operation: var call } => Disposed(call),
                IAwaitOperation { Operation: var call } => Disposed(call),
                IConditionalAccessOperation { Operation: var resource, WhenNotNull: IInvocationOperation { TargetMethod: var method } } when _runtime.Frees(method) => resource,
                IInvocationOperation { Instance: { } resource, TargetMethod: var method } => _runtime.Frees(method) ? resource : Disposed(resource),
                _ => null,
            };

        // --- [ORIGINS]

        private IOperation? Owner(IOperation origin)
            => origin switch {
                IPropertyReferenceOperation { Instance: { Type: { } owner } instance, Property: var property } when Lends(property, property.Type, owner) => instance,
                IInvocationOperation { Instance: { Type: { } owner } instance, TargetMethod: var method }
                    when Lends(method, method.ReturnType, owner) && !method.Parameters.Any(parameter => parameter.Type is IArrayTypeSymbol || IsOneOf(parameter.Type, _views)) => instance,
                _ => null,
            };

        private bool Lends(ISymbol member, ITypeSymbol view, ITypeSymbol owner)
            => OverriddenOrImplementedMembers(member).Any(held => IsOneOf(held, _contracts))
            || (!IsInSource(member) && (IsOneOf(view, _lent) || (IsOneOf(view, _views) && (IsOneOf(owner, _lenders) || owner.AllInterfaces.Any(face => IsOneOf(face, _lenders))))));

        private IEnumerable<IAnonymousFunctionOperation> Deferred(IOperation origin)
            => origin switch {
                IAnonymousFunctionOperation function => [function],
                IDelegateCreationOperation { Target: var target } => Deferred(target),
                IInvocationOperation { TargetMethod: var method, Arguments: var given } when IsOneOf(method, _deferred)
                    => given.SelectMany(argument => Deferred(SkipConversions(argument.Value))),
                _ => [],
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AdvancedBufferViewRule() : CompilationStartAnalyzer(Descriptors.AdvancedBufferView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        string writer = typeof(IBufferWriter<>).FullName;
        string span = typeof(Span<>).FullName;
        string memory = typeof(Memory<>).FullName;
        ImmutableArray<string> readable = [span, typeof(ReadOnlySpan<>).FullName, memory, typeof(ReadOnlyMemory<>).FullName];
        ImmutableArray<ISymbol> advances = host.Members($"O:{writer}.{nameof(IBufferWriter<>.Advance)}");
        ImmutableArray<ISymbol> acquisitions = host.Members($"O:{writer}.{nameof(IBufferWriter<>.GetSpan)}", $"O:{writer}.{nameof(IBufferWriter<>.GetMemory)}");
        ImmutableArray<ISymbol> writable = host.Members($"T:{span}", $"T:{memory}");
        ImmutableArray<ISymbol> narrowed = host.Members(
            $"O:{span}.{nameof(Span<>.Slice)}", $"O:{memory}.{nameof(Memory<>.Slice)}", $"P:{memory}.{nameof(Memory<>.Span)}", $"P:{span}.Item(System.Int32)");
        bool Commits(IInvocationOperation call, IOperation receiver, IOperation scope, DataFlow flow)
            => call.Instance is { } committed && OverriddenOrImplementedMembers(call.TargetMethod).Any(member => IsOneOf(member, advances))
            && (Shared(receiver, committed, scope)
                || (receiver.Type?.IsReferenceType is true && committed.Type?.IsReferenceType is true
                    && flow.ReachingDefinitions(receiver) is [var acquired] && flow.ReachingDefinitions(committed) is [var advanced] && Shared(acquired, advanced, scope)));
        bool Advanced(IOperation view, IOperation use, DataFlow flow)
            => flow.ReachingDefinitions(view, held => Views.Source(held, narrowed)) is [IInvocationOperation { Instance: { } receiver } acquired, ..] origins
            && origins.All(origin => origin.Syntax == acquired.Syntax) && OverriddenOrImplementedMembers(acquired.TargetMethod).Any(member => IsOneOf(member, acquisitions))
            && Root(use) is var scope
            && flow.Before(use, held => held is IInvocationOperation call && (call.Syntax == acquired.Syntax || Commits(call, receiver, scope, flow)))
                .Nearest.Any(held => held.Syntax != acquired.Syntax && flow.Reaches(held, use, step => step.Syntax == acquired.Syntax));
        void Check(IOperation? view, IOperation use, OperationAnalysisContext analysis) {
            if (view is not null && Advanced(view, use, host.Flow(use, analysis.GetControlFlowGraph(), analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.AdvancedBufferView, view.Syntax.GetLocation(), view.Syntax));
        }

        return advances.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(host.Members($"O:{span}.{nameof(Span<>.Clear)}", $"O:{span}.{nameof(Span<>.Fill)}"), (found, analysis)
                => Check(found is IInvocationOperation { Instance: { } target } ? target : null, found, analysis)),
            new AnalyzerAction.MemberReference(host.Members([.. readable.SelectMany(static view
                => new[] { $"O:{view}.{nameof(Span<>.CopyTo)}", $"O:{view}.{nameof(Span<>.TryCopyTo)}" })]), (found, analysis)
                => Check(found is IInvocationOperation { Arguments: [{ Value: var destination }] } ? destination : null, found, analysis)),
            new AnalyzerAction.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
                    OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.Return],
                (found, analysis) => Check(View(found, analysis.ContainingSymbol, writable), found, analysis)),
        ];
    }

    private static IOperation? View(IOperation found, ISymbol owner, ImmutableArray<ISymbol> writable)
        => found switch {
            IReturnOperation { ReturnedValue: { } result } when owner is IMethodSymbol { ReturnsByRef: true } && Indexed(result, writable) is { } view => view,
            IReturnOperation { ReturnedValue: { } result } when IsOneOf(result.Type, writable) => result,
            ISimpleAssignmentOperation { IsRef: true } => null,
            IAssignmentOperation { Target: var target } => Indexed(target, writable),
            IIncrementOrDecrementOperation { Target: var target } => Indexed(target, writable),
            _ => null,
        };

    private static IOperation? Indexed(IOperation target, ImmutableArray<ISymbol> writable)
        => target switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } when IsOneOf(instance.Type, writable) => instance,
            IImplicitIndexerReferenceOperation { Instance: { } instance } when IsOneOf(instance.Type, writable) => instance,
            ILocalReferenceOperation { Local.RefKind: RefKind.Ref } local => local,
            _ => null,
        };

    private static bool Shared(IOperation? left, IOperation? right, IOperation body)
        => (left, right) switch {
            (IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }, _) => Shared(operand, right, body),
            (_, IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }) => Shared(left, operand, body),
            (IFieldReferenceOperation { Field: { IsReadOnly: true, RefKind: RefKind.None, Type.IsReferenceType: true } field, Instance: var first },
                IFieldReferenceOperation { Field: var other, Instance: var second }) when IsSame(field, other)
                && !body.DescendantsAndSelf().OfType<IFieldReferenceOperation>().Any(reference => IsSame(reference.Field, field) && IsWrite(reference))
                => Shared(first, second, body),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => true,
            (null, null) => true,
            ( { } first, { } second) when Variable(first) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and var variable
                && IsSame(variable, Variable(second))
                => !References(body, variable).Any(static held => IsWrite(held)
                    || held.Parent is IAddressOfOperation or ISimpleAssignmentOperation { IsRef: true }
                        or IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsRef: true } }),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedCompilationRule() : CompilationStartAnalyzer(Descriptors.CachedCompilation) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> owned = host.Members(
            "T:Microsoft.CodeAnalysis.Compilation", "T:Microsoft.CodeAnalysis.SemanticModel", "T:Microsoft.CodeAnalysis.ISymbol", "T:Microsoft.CodeAnalysis.IOperation",
            "T:Microsoft.CodeAnalysis.AttributeData", "T:Microsoft.CodeAnalysis.TypedConstant", "T:Microsoft.CodeAnalysis.SyntaxTree", "T:Microsoft.CodeAnalysis.SyntaxNode",
            "T:Microsoft.CodeAnalysis.SyntaxToken", "T:Microsoft.CodeAnalysis.SyntaxReference", "T:Microsoft.CodeAnalysis.Location", "T:Microsoft.CodeAnalysis.Diagnostic",
            "T:Microsoft.CodeAnalysis.GeneratorSyntaxContext", "T:Microsoft.CodeAnalysis.GeneratorAttributeSyntaxContext");
        const string Providers = "O:Microsoft.CodeAnalysis.IncrementalValueProviderExtensions";
        const string Syntax = "O:Microsoft.CodeAnalysis.SyntaxValueProvider";
        return [
            new AnalyzerAction.MemberReference(
                host.Members($"{Providers}.Select", $"{Providers}.SelectMany", $"{Syntax}.CreateSyntaxProvider", $"{Syntax}.ForAttributeWithMetadataName"), (found, analysis) => {
                    if (found is IInvocationOperation { Type: INamedTypeSymbol { TypeArguments: [var cached] } }
                        && TraverseBreadthFirst<ITypeSymbol>([cached], held => Parts(held, analysis.CancellationToken), SymbolEqualityComparer.Default)
                            .FirstOrDefault(held => BaseTypesAndSelf(held).Concat(held.AllInterfaces).Any(type => IsOneOf(type, owned))) is { } run)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CachedCompilation, NameLocation(found), cached.ToDisplayString(s_displayFormat), run.ToDisplayString(s_displayFormat)));
                }),
        ];
    }

    private static IEnumerable<ITypeSymbol> Parts(ITypeSymbol held, CancellationToken token)
        => held switch {
            IArrayTypeSymbol { ElementType: var element } => [element],
            INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(static element => element.Type),
            INamedTypeSymbol { TypeKind: not TypeKind.Delegate } type => [
                .. type.TypeKind is TypeKind.Class or TypeKind.Struct || type.AllInterfaces.Any(static face => face.SpecialType is SpecialType.System_Collections_IEnumerable)
                    ? type.TypeArguments : [],
                .. BaseTypesAndSelf(type.OriginalDefinition).SelectMany(static owner => owner.GetMembers()).OfType<IFieldSymbol>()
                    .Where(static field => !field.IsStatic).Select(static field => field.Type),
                .. type.IsClosed ? type.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes.CastArray<ITypeSymbol>() : [],
            ],
            _ => [],
        };
}
