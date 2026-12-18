using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MemberValues {
    internal static IOperation? Value(ISymbol member, CompilationStart host, CancellationToken token)
        => (member is IPropertySymbol { GetMethod: var getter } ? getter : member as IMethodSymbol) is { IsAsync: false, DeclaringSyntaxReferences: [var declared] }
        && host.Operation(declared.GetSyntax(token), token) switch {
            IMethodBodyBaseOperation { BlockBody: var block, ExpressionBody: var expression } => block ?? expression,
            var held => held as IBlockOperation,
        } is { } body ? SingleOperation(body) : null;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleInitializerRule() : CompilationStartAnalyzer(Descriptors.StaleInitializer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new Copies(host))];

    private sealed class Copies(CompilationStart host) : CompilationAnalyzer {
        private readonly ConcurrentQueue<ImmutableHashSet<ISymbol>> _changes = new();

        private readonly ConcurrentQueue<(ISymbol Member, ISymbol Input)> _held = new();

        private readonly ConcurrentQueue<(ISymbol Member, ISymbol Input, SyntaxReference Site)> _reads = new();

        private readonly ConcurrentDictionary<(ISymbol Member, ISymbol? State), byte> _renewed = new();

        private readonly ConcurrentQueue<(INamedTypeSymbol Owner, IParameterSymbol Taken, ISymbol Input, SyntaxReference Site)> _passed = new();

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.With, OperationKind.PropertyInitializer, OperationKind.FieldInitializer, OperationKind.SimpleAssignment, OperationKind.Invocation];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            if (found is IWithOperation { Initializer.Initializers: var changes })
                _changes.Enqueue([
                    with(SymbolEqualityComparer.Default),
                    .. changes.OfType<ISimpleAssignmentOperation>().Select(static change => change.Target).OfType<IMemberReferenceOperation>()
                        .Select(static target => target.Member.OriginalDefinition),
                ]);
            else if (Stored(found) is ( { IsStatic: false, ContainingType.IsRecord: true, OriginalDefinition: var member }, var value) && !IsInside<IAnonymousFunctionOperation>(found))
                Store(found, member, value, analysis.ContainingSymbol);
            else if (found is IInvocationOperation { TargetMethod: { MethodKind: MethodKind.Constructor, ContainingType: { IsRecord: true } taker }, Arguments: var given }
                && analysis.ContainingSymbol.ContainingType is { IsRecord: true, OriginalDefinition: var owner } && !IsSame(taker, owner))
                foreach ((IParameterSymbol taken, ISymbol input, SyntaxReference site) in
                    from argument in given
                    from taken in argument is { ArgumentKind: not ArgumentKind.DefaultValue, Parameter.OriginalDefinition: { } parameter } ? [parameter] : ImmutableArray<IParameterSymbol>.Empty
                    let site = argument.Syntax.GetReference()
                    from input in Inputs(argument.Value)
                    select (taken, input, site))
                    _passed.Enqueue((owner, taken, input, site));
        }

        internal override void End(CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> held = _held.Where(static copy => copy.Member is IPropertySymbol { SetMethod: not null })
                .ToLookup(static copy => copy.Input, static copy => copy.Member, SymbolEqualityComparer.Default);
            foreach ((ISymbol Member, ISymbol State, SyntaxReference Site) stale in _reads
                .SelectMany(read => States(read.Input, held).Where(state => Stale(state, read.Member)).Select(state => (read.Member, State: state, read.Site)))
                .GroupBy(static row => row.Member, SymbolEqualityComparer.Default)
                .Select(static member => member.OrderBy(static row => row.State.Name, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Reported(stale, held, host.Model(stale.Site.SyntaxTree), end.CancellationToken));
            foreach ((IPropertySymbol member, ISymbol state, SyntaxReference site) in
                (from row in _passed
                 from member in Inherited(row.Owner, row.Taken, held)
                 from state in States(row.Input, held)
                 where Stale(state, member) && (member.SetMethod is not null || Copied(state, member))
                 select (Member: member, State: state, row.Site))
                    .GroupBy(static row => row.Site).Select(static rows => rows.OrderBy(static row => row.State.Name, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.StaleInitializer, site.GetSyntax(end.CancellationToken).GetLocation(), member.Name, state.Name));
        }

        private void Store(IOperation found, ISymbol member, IOperation value, ISymbol container) {
            if (Renewal(member, value, container) is { } renewal) _renewed.TryAdd(renewal, 0);
            else if (container is IFieldSymbol or IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Constructor })
                foreach ((ISymbol input, bool whole) in Inputs(value).Select(input => (input, IsSame(ReferencedSymbol(value), input)))) {
                    if (whole) _held.Enqueue((member, input));
                    if (!whole || found is ISymbolInitializerOperation) _reads.Enqueue((member, input, found.Syntax.GetReference()));
                }
        }

        private bool Stale(ISymbol state, ISymbol member)
            => state is IPropertySymbol { SetMethod: { } setter, OriginalDefinition: var changed } && !IsSame(state, member)
            && !_renewed.ContainsKey((member, null)) && !_renewed.ContainsKey((member, changed))
            && (IsExternallyVisible(setter) || Copied(changed, member));

        private bool Copied(ISymbol state, ISymbol member) => _changes.Any(copy => copy.Contains(state.OriginalDefinition) && !copy.Contains(member.OriginalDefinition));

        private static IEnumerable<IPropertySymbol> Inherited(INamedTypeSymbol owner, IParameterSymbol taken, ILookup<ISymbol, ISymbol> held)
            => BaseTypesAndSelf(taken.ContainingType).SelectMany(type => type.GetMembers(taken.Name)).Take(1).Concat(held[taken]).OfType<IPropertySymbol>()
                .Where(member => (member.SetMethod is not null || HasBackingField(member.OriginalDefinition))
                    && BaseTypesAndSelf(owner).TakeWhile(type => !IsSame(type, member.ContainingType)).All(type => type.GetMembers(member.Name).IsEmpty)).Take(1);

        private static (ISymbol Member, IOperation Value)? Stored(IOperation found)
            => found switch {
                IPropertyInitializerOperation { InitializedProperties: [var property], Value: var value } => (property, value),
                IFieldInitializerOperation { InitializedFields: [var field], Value: var value } => (field, value),
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member },
                    Value: var value,
                } => (member, value),
                _ => null,
            };

        private static (ISymbol Member, ISymbol? State)? Renewal(ISymbol member, IOperation value, ISymbol container)
            => container switch {
                IMethodSymbol { AssociatedSymbol: IPropertySymbol { OriginalDefinition: var state } } => (member, state),
                IMethodSymbol { MethodKind: MethodKind.Constructor, Parameters: [{ Type: var source }], ContainingType: var made } when IsSame(source, made) && Deferred(value)
                    => (member, null),
                _ => null,
            };

        private static bool Deferred(IOperation value)
            => SkipConversions(value) switch {
                IDelegateCreationOperation => true,
                IObjectCreationOperation { Arguments: var given, Initializer: null } => given.All(static argument => Deferred(argument.Value)),
                var held => held.ConstantValue.HasValue || held is IDefaultValueOperation,
            };

        private static IEnumerable<ISymbol> Inputs(IOperation value)
            => value.DescendantsAndSelf().Select(static ISymbol? (read) => read switch {
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } input } => input,
                IPropertyReferenceOperation {
                    Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Property.OriginalDefinition: var state,
                } => state,
                _ => null,
            }).OfType<ISymbol>().Distinct(SymbolEqualityComparer.Default);

        private static IEnumerable<ISymbol> States(ISymbol input, ILookup<ISymbol, ISymbol> held)
            => input is IPropertySymbol ? [input] : input.ContainingType.GetMembers(input.Name).Where(static member => member is IPropertySymbol or IFieldSymbol).Concat(held[input]);

        private static Diagnostic Reported((ISymbol Member, ISymbol State, SyntaxReference Site) stale,
            ILookup<ISymbol, ISymbol> held, SemanticModel model, CancellationToken token)
            => Descriptors.StaleInitializer.With(stale.Member.Locations[0], model,
                Recomputed(stale.Member, stale.Site, held, model, token), token, stale.Member.Name, stale.State.Name);

        private static ImmutableArray<Edit> Recomputed(ISymbol member, SyntaxReference site, ILookup<ISymbol, ISymbol> held, SemanticModel model, CancellationToken token)
            => member is IPropertySymbol { Type: { IsValueType: true } or { SpecialType: SpecialType.System_String } }
                && site.GetSyntax(token) is EqualsValueClauseSyntax {
                    Value: var value, Parent: PropertyDeclarationSyntax {
                        AccessorList.Accessors: [{ AttributeLists.Count: 0, Modifiers.Count: 0, Keyword.RawKind: (int)SyntaxKind.GetKeyword }],
                    } declaration,
                }
                && model.GetOperation(value, token) is { } bound && RuntimeSymbols.Total(bound)
                && bound.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                    .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).ToImmutableArray() is var inputs
                && inputs.SelectMany(read => States(read.Parameter, held).Where(state => !IsSame(state, member)).Take(1).Select(state => Edits.Replace(read.Syntax, $"{state}")))
                    .ToImmutableArray() is var reads
                && reads.Length == inputs.Length
                    ? [Edits.Replace(declaration,
                        $"{Location.Create(declaration.SyntaxTree, TextSpan.FromBounds(declaration.SpanStart, declaration.Identifier.Span.End))} => {value};"), .. reads]
                    : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnassignedMemberReadRule() : CompilationStartAnalyzer(Descriptors.UnassignedMemberRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Operation([OperationKind.PropertyReference, OperationKind.Invocation], (found, analysis) => {
                if (analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: { TypeKind: TypeKind.Class } made }
                    && Own(found) is { } called && !IsWriteOnly(found) && !IsInside<INameOfOperation>(found) && !IsInside<ILoopOperation>(found)
                    && ContainingBody(found) is IConstructorBodyOperation body
                    && !IsSame(body.Initializer?.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault()?.TargetMethod.ContainingType, made)
                    && Dereferenced(called, host, analysis.CancellationToken)
                        .FirstOrDefault(member => Unset(member, made, analysis.CancellationToken) && !body.Descendants().Any(held => Assigns(held, member, found))) is { } unset)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnassignedMemberRead, found.Syntax.GetLocation(), called.Name, unset.Name));
            }),
        ];

    private static ISymbol? Own(IOperation held)
        => held switch {
            IInvocationOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, TargetMethod: var method }
                when IsNonVirtual(method) => method.OriginalDefinition,
            IPropertyReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Property: { GetMethod: { } getter } property }
                when IsNonVirtual(getter) => property.OriginalDefinition,
            IFieldReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Field: var field } => field.OriginalDefinition,
            _ => null,
        };

    private static bool Assigns(IOperation held, ISymbol member, IOperation found)
        => IsSame(ReferencedSymbol(held), member) && IsWrite(held) && held.Syntax.SpanStart < found.Syntax.SpanStart && held.Parent?.Syntax.Span.Contains(found.Syntax.Span) is not true;

    private static bool Unset(ISymbol member, INamedTypeSymbol made, CancellationToken token)
        => IsSame(member.ContainingType, made) && MemberType(member) is { IsReferenceType: true } && member.DeclaringSyntaxReferences is [var declared]
        && (member, declared.GetSyntax(token)) switch {
            (IFieldSymbol { IsReadOnly: true }, VariableDeclaratorSyntax { Initializer: null }) => true,
            (IPropertySymbol { SetMethod: null or { IsInitOnly: true } }, PropertyDeclarationSyntax { Initializer: null, ExpressionBody: null, AccessorList.Accessors: var accessors })
                => accessors.All(static accessor => accessor is { Body: null, ExpressionBody: null }),
            _ => false,
        };

    private static IEnumerable<ISymbol> Dereferenced(ISymbol called, CompilationStart host, CancellationToken token)
        => TraverseBreadthFirst([called], held => Evaluated(held, host, token).Select(Own).OfType<ISymbol>(), SymbolEqualityComparer.Default)
            .SelectMany(held => Evaluated(held, host, token)).Where(static read => read.Parent switch {
                IInvocationOperation { Instance: var subject } => subject == read,
                IMemberReferenceOperation { Instance: var subject } => subject == read,
                IArrayElementReferenceOperation { ArrayReference: var subject } => subject == read,
                _ => false,
            }).Select(Own).OfType<ISymbol>();

    private static IEnumerable<IOperation> Evaluated(ISymbol called, CompilationStart host, CancellationToken token)
        => called is IFieldSymbol ? [] : MemberValues.Value(called, host, token) is { } value
            ? value.DescendantsAndSelf().Where(held => !IsInside<INameOfOperation>(held)
                && !Iterate(held, static step => step.Parent).TakeWhile(step => step != value).Any(static step => IsConditionallyEvaluated(step) || step is IAnonymousFunctionOperation))
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RecursiveToStringRule() : CompilationStartAnalyzer(Descriptors.RecursiveToString) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Symbol([SymbolKind.Property], (symbol, analysis) => {
                if (symbol is IPropertySymbol { IsVirtual: false, IsAbstract: false, ContainingType: { IsRecord: true } owner } property && Shown(property)
                    && MemberValues.Value(property, host, analysis.CancellationToken) is { } value and not IThrowOperation
                    && (Made(value, owner) ?? Printed(property, analysis.CancellationToken)) is { } made && Prints(made)
                    && TraverseBreadthFirst<ITypeSymbol>([made.OriginalDefinition], held => BaseTypesAndSelf(held).TakeWhile(IsInSource).SelectMany(static type => type.GetMembers()).Where(Shown)
                            .Select(member => Printed(member, analysis.CancellationToken)?.OriginalDefinition).OfType<ITypeSymbol>(), SymbolEqualityComparer.Default)
                        .Any(held => BaseTypesAndSelf(held).Any(type => IsSame(type, owner))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.RecursiveToString, property.Locations[0], property.Name, made.ToDisplayString(s_displayFormat)));
            }),
        ];

    private static ITypeSymbol? Made(IOperation value, INamedTypeSymbol owner)
        => value switch {
            IObjectCreationOperation { Type: var made } => made,
            IWithOperation { Operand: IInstanceReferenceOperation } or IInstanceReferenceOperation when !owner.IsAbstract => owner,
            _ => null,
        };

    private static ITypeSymbol? Printed(ISymbol member, CancellationToken token)
        => MemberType(member) is { IsRecord: true } type && (type.IsValueType || type.NullableAnnotation is NullableAnnotation.NotAnnotated) && Settled(type, token) ? type : null;

    private static bool Settled(ITypeSymbol type, CancellationToken token)
        => Prints(type) && (type.IsSealed || (type.IsClosed && type.GetClosedDerivedTypeInfo(token) is { IsComplete: true, ClosedDerivedTypes: var cases }
            && cases.All(held => Settled(held, token))));

    private static bool Prints(ITypeSymbol type)
        => type.IsRecord && Synthesized(type, nameof(ToString)) && BaseTypesAndSelf(type).TakeWhile(IsInSource).All(static held => Synthesized(held, "PrintMembers"));

    private static bool Synthesized(ITypeSymbol type, string name) => type.GetMembers(name).Any(static member => member.IsImplicitlyDeclared);

    private static bool Shown(ISymbol member)
        => member is { IsStatic: false, DeclaredAccessibility: Accessibility.Public } and (IFieldSymbol or IPropertySymbol { IsIndexer: false, IsOverride: false, GetMethod: not null });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StoredCollectionViewRule() : CompilationStartAnalyzer(Descriptors.StoredCollectionView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Derivations derivations = host.Table(static held => new Derivations(held));
        return [
            new AnalyzerAction.SymbolStart(scope => {
                ConcurrentQueue<(Location Site, ISymbol Stored, Derivation Source)> stored = new();
                scope.RegisterOperationAction(derivations.Read, OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.ParameterReference);
                scope.RegisterOperationAction(
                    analysis => derivations.Store(stored, analysis), OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.SimpleAssignment);
                scope.RegisterSymbolEndAction(end => derivations.Close(stored, end));
            }),
        ];
    }

    private static bool Constructing(IOperation operation, ISymbol container)
        => container is IMethodSymbol { MethodKind: MethodKind.Constructor } or IFieldSymbol or IPropertySymbol && !IsInside<IAnonymousFunctionOperation>(operation);

    private static ISymbol? Captured(IOperation value, INamedTypeSymbol owner)
        => SkipConversions(value) switch {
            IMemberReferenceOperation {
                Member: (IFieldSymbol or IPropertySymbol) and { IsStatic: false, OriginalDefinition: var member }, Instance: null or IInstanceReferenceOperation,
            } when IsSame(member.ContainingType, owner) => member,
            IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var made }, OriginalDefinition: var parameter } }
                when IsSame(made, owner) => parameter,
            _ => null,
        };

    private static (ISymbol Stored, IOperation Value)? Set(IOperation found, ISymbol container)
        => found switch {
            IFieldInitializerOperation { InitializedFields: [{ IsStatic: false, IsConst: false, OriginalDefinition: var field }], Value: var value } => (field, value),
            IPropertyInitializerOperation { InitializedProperties: [{ IsStatic: false, OriginalDefinition: var property }], Value: var value } => (property, value),
            ISimpleAssignmentOperation { Target: var target, Value: var value }
                when container is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner } && Constructing(found, container)
                    && Captured(target, owner) is (IFieldSymbol or IPropertySymbol) and var stored
                => (stored, value),
            _ => null,
        };

    private static ISymbol? Applied(IOperation read)
        => (ExplicitParent(read) is IArgumentOperation { Parent: var taker } ? taker : ExplicitParent(read)) switch {
            IInvocationOperation { TargetMethod: var method } when OverriddenMembersAndSelf(method).Last().ContainingType.SpecialType is not SpecialType.System_Object => method.OriginalDefinition,
            IPropertyReferenceOperation { Property.OriginalDefinition: var property } => property,
            IArrayElementReferenceOperation { ArrayReference.Type: var array } => array,
            _ => null,
        };

    private static IEnumerable<Derivation> Reads(IOperation value, INamedTypeSymbol owner)
        => value.DescendantsAndSelf().Where(read => ContainingBody(read) == ContainingBody(value))
            .Select(read => read.Type is { IsReferenceType: true, SpecialType: not SpecialType.System_String } && Captured(read, owner) is { } held && Applied(read) is { } by
                ? new Derivation(held, by, View: false)
                : null)
            .OfType<Derivation>();

    private static ITypeSymbol? Element(ITypeSymbol type)
        => type is IArrayTypeSymbol { ElementType: var item }
            ? item
            : type.AllInterfaces.CastArray<ITypeSymbol>().Add(type).OfType<INamedTypeSymbol>()
                .FirstOrDefault(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T)?.TypeArguments[0];

    private static bool Settable(ISymbol member)
        => member is IFieldSymbol { IsReadOnly: false, DeclaredAccessibility: not Accessibility.Private }
            or IPropertySymbol { SetMethod: { IsInitOnly: false, DeclaredAccessibility: not Accessibility.Private } };

    // --- [MODELS]

    private sealed record Derivation(ISymbol Held, ISymbol? By, bool View);

    // --- [TABLES]

    private sealed class Derivations(CompilationStart host) {
        private readonly Mutations _mutations = host.Table(static held => new Mutations(held));

        private readonly ImmutableArray<ISymbol> _memories = host.Members($"T:{typeof(Memory<>).FullName}", $"T:{typeof(ReadOnlyMemory<>).FullName}");

        private readonly ImmutableArray<INamedTypeSymbol> _concurrent = [
            .. new[] { typeof(ConcurrentBag<>), typeof(ConcurrentQueue<>), typeof(ConcurrentStack<>), typeof(ConcurrentDictionary<,>), typeof(BlockingCollection<>) }
                .Select(host.Type).OfType<INamedTypeSymbol>(),
        ];

        private readonly ImmutableArray<ISymbol> _persistent = [
            .. new[] { typeof(IImmutableList<>), typeof(IImmutableSet<>), typeof(IImmutableQueue<>), typeof(IImmutableStack<>), typeof(IImmutableDictionary<,>) }
                .Select(host.Type).OfType<ISymbol>(),
            .. host.Members(
                "T:System.Collections.Frozen.FrozenSet`1", "T:System.Collections.Frozen.FrozenDictionary`2", "T:LanguageExt.Seq`1", "T:LanguageExt.Arr`1", "T:LanguageExt.Lst`1",
                "T:LanguageExt.Set`1", "T:LanguageExt.HashSet`1", "T:LanguageExt.Map`2", "T:LanguageExt.HashMap`2"),
        ];

        private readonly ImmutableArray<ISymbol> _reorders = host.Members(
            $"O:{typeof(List<>).FullName}.{nameof(List<>.Sort)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.Reverse)}",
            "O:System.Collections.Immutable.ImmutableArray`1.Builder.Sort", "O:System.Collections.Immutable.ImmutableArray`1.Builder.Reverse");

        private readonly ConcurrentDictionary<ITypeSymbol, bool> _mutable = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, ConcurrentQueue<ISymbol>> _aliases = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, byte> _given = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, byte> _kept = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, ConcurrentQueue<ISymbol>> _changes = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<(ISymbol Held, ISymbol By), byte> _repeated = new();

        // --- [EVIDENCE]

        internal void Read(OperationAnalysisContext analysis) {
            IOperation read = analysis.Operation;
            if (Constructing(read, analysis.ContainingSymbol) || Held(read) is not { } held || !ContainingSymbols(analysis.ContainingSymbol).Any(owner => IsSame(owner, held.ContainingType))) return;
            if (held is IParameterSymbol) _kept.TryAdd(held, 0);
            if (Applied(read) is { } by) _repeated.TryAdd((held, by), 0);
            if (Change(read, held) is { } through) _changes.GetOrAdd(held, static _ => new()).Enqueue(through);
        }

        internal void Store(ConcurrentQueue<(Location Site, ISymbol Stored, Derivation Source)> found, OperationAnalysisContext analysis) {
            if (Set(analysis.Operation, analysis.ContainingSymbol) is not (var stored, var value)) return;
            if (Captured(value, stored.ContainingType) is IParameterSymbol input) {
                _aliases.GetOrAdd(input, static _ => new()).Enqueue(stored);
                _given.TryAdd(stored, 0);
            }

            foreach (Derivation source in Traced(value, stored.ContainingType)) found.Enqueue((analysis.Operation.Syntax.GetLocation(), stored, source));
        }

        internal void Close(ConcurrentQueue<(Location Site, ISymbol Stored, Derivation Source)> stored, SymbolAnalysisContext end) {
            foreach ((Location site, ISymbol member, ISymbol source) in stored.Where(row => !Settable(row.Stored) && !_changes.ContainsKey(row.Stored))
                .SelectMany(row => Holders(row.Source.Held).Where(held => !IsSame(held, row.Stored) && Drifts(held, row.Source)).Select(held => (row.Site, row.Stored, Held: held)))
                .GroupBy(static row => row.Site).Select(static rows => rows.OrderBy(static row => row.Held.Name, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.StoredCollectionView, site, member.Name, source.Name));
        }

        private static ISymbol? Held(IOperation read)
            => read switch {
                IFieldReferenceOperation { Field: { IsStatic: false, OriginalDefinition: var field } } => field,
                IPropertyReferenceOperation { Property: { IsStatic: false, OriginalDefinition: var property } } => property,
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor }, OriginalDefinition: var parameter } } => parameter,
                _ => null,
            };

        private ISymbol? Change(IOperation read, ISymbol held)
            => IsWrite(read) ? held : read.Parent switch {
                IConversionOperation conversion => Change(conversion, held),
                IInvocationOperation { Instance: var subject, TargetMethod: var method } when subject == read && _mutations.Mutates(method) => method.OriginalDefinition,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { Instance: null, TargetMethod: var method } } when _mutations.Mutates(method)
                    => method.OriginalDefinition,
                IMemberReferenceOperation { Instance: var subject, Member: var member } reference when subject == read && IsWrite(reference) => member.OriginalDefinition,
                IArrayElementReferenceOperation { ArrayReference: var array } element when array == read && IsWrite(element) => array.Type,
                _ => null,
            };

        private IEnumerable<ISymbol> Holders(ISymbol held)
            => held is not IParameterSymbol parameter ? [held] : [
                .. parameter.ContainingType.IsRecord ? parameter.ContainingType.GetMembers(parameter.Name).OfType<IPropertySymbol>() : [],
                .. _kept.ContainsKey(parameter) ? [parameter] : ImmutableArray<ISymbol>.Empty,
                .. _aliases.TryGetValue(parameter, out ConcurrentQueue<ISymbol>? members) ? members.ToImmutableArray() : [],
            ];

        // --- [DRIFT]

        private bool Drifts(ISymbol held, Derivation source) {
            ImmutableArray<ISymbol> changes = _changes.TryGetValue(held, out ConcurrentQueue<ISymbol>? found) ? [.. found] : [];
            return source switch {
                { View: true } => changes.Any(through => IsSame(through, held)),
                { By: { } by } => !_repeated.ContainsKey((held, by)) && changes.Any(through => Affects(through, by)),
                _ => Mutable(MemberType(held)) && (Shared(held) || !changes.IsEmpty),
            };
        }

        private bool Affects(ISymbol through, ISymbol by)
            => (through, by) switch {
                (IFieldSymbol or IParameterSymbol or IPropertySymbol { IsIndexer: false }, _) => IsSame(through, by),
                (IMethodSymbol, IPropertySymbol { IsIndexer: false }) => !IsOneOf(through, _reorders),
                (_, IPropertySymbol { IsIndexer: false }) => false,
                _ => true,
            };

        private bool Shared(ISymbol held) => held is IParameterSymbol || held.DeclaredAccessibility is not Accessibility.Private || _given.ContainsKey(held) || IsOneOf(MemberType(held), _concurrent);

        private bool Mutable(ITypeSymbol? type)
            => type is IArrayTypeSymbol || (type is not null && _mutable.GetOrAdd(type.OriginalDefinition, held => IsOneOf(held, _concurrent)
                || BaseTypesAndSelf(held).Concat(held.TypeKind is TypeKind.Interface ? held.AllInterfaces.CastArray<ITypeSymbol>() : []).SelectMany(static owner => owner.GetMembers())
                    .Any(member => member.DeclaredAccessibility is Accessibility.Public && _mutations.Mutates(member))));

        // --- [SOURCES]

        private IEnumerable<Derivation> Traced(IOperation value, INamedTypeSymbol owner)
            => SkipConversions(value) switch {
                IInvocationOperation call when IsOneOf(call.Type, _memories) && Receiver(call) is { } viewed => Carried(viewed, view: true, owner),
                IInvocationOperation call when Copies(call) && Receiver(call) is { } copied => Carried(copied, view: false, owner),
                IInvocationOperation { TargetMethod: { IsExtensionMethod: true } method, Type: { } made } call when !IsInSource(method) && Keeps(made) => Reads(call, owner),
                IObjectCreationOperation { Type: var made, Arguments: var given }
                    when IsOneOf(made, _memories) && given.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var source } => Carried(source, view: true, owner),
                IConversionOperation { OperatorMethod: not null, Type: var made, Operand: var source } when IsOneOf(made, _memories) => Carried(source, view: true, owner),
                ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var spread }] } => Carried(spread, view: false, owner),
                { Type: { } type } read when type.IsUnmanagedType || type.SpecialType is SpecialType.System_String => Reads(read, owner),
                _ => [],
            };

        private IEnumerable<Derivation> Carried(IOperation source, bool view, INamedTypeSymbol owner)
            => Captured(source, owner) is { } held ? [new(held, By: null, view)]
                : Traced(source, owner).ToImmutableArray() is { IsEmpty: false } inner ? inner.Select(row => row with { View = row.View && view })
                : view ? [] : Reads(source, owner);

        private bool Copies(IInvocationOperation call)
            => call is { TargetMethod: var method, Type: { } made } && !IsInSource(method) && !_mutations.Mutates(method) && Keeps(made)
            && Receiver(call)?.Type is { } source && Element(source) is { } element && SymbolEqualityComparer.Default.Equals(Element(made), element);

        private bool Keeps(ITypeSymbol type) => Mutable(type) || IsOneOf(type, _persistent) || type.AllInterfaces.Any(face => IsOneOf(face, _persistent));
    }
}
