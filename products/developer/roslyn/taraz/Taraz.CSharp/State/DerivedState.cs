using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.CSharp.Resources;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.State;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleInitializerRule() : CompilationStartAnalyzer(Descriptors.StaleInitializer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new RecordMembers(host))];

    private closed record MemberFact {
        internal sealed record With(ImmutableHashSet<ISymbol> Members) : MemberFact;

        internal sealed record Stored(ISymbol Member, ISymbol Input, bool IsCopy, bool IsInitializer, SyntaxReference Site) : MemberFact;

        internal sealed record Recomputed(ISymbol Member, ISymbol? State) : MemberFact;

        internal sealed record PassedToBase(INamedTypeSymbol Record, IParameterSymbol Parameter, ISymbol Input, SyntaxReference Site) : MemberFact;
    }

    private sealed class RecordMembers(CompilationStart host) : ScopeAnalyzer<MemberFact, CompilationAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.With, OperationKind.PropertyInitializer, OperationKind.FieldInitializer, OperationKind.SimpleAssignment, OperationKind.DeconstructionAssignment, OperationKind.Invocation];

        protected override IEnumerable<MemberFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IWithOperation { Initializer.Initializers: var initializers } => [
                    new MemberFact.With([
                        with(SymbolEqualityComparer.Default),
                        .. initializers.OfType<ISimpleAssignmentOperation>().Select(static assignment => assignment.Target).OfType<IMemberReferenceOperation>()
                            .Select(static target => target.Member.OriginalDefinition),
                    ]),
                ],
                IInvocationOperation { TargetMethod: { MethodKind: MethodKind.Constructor, ContainingType: { IsRecord: true } target }, Arguments: var arguments }
                    when analysis.ContainingSymbol.ContainingType is { IsRecord: true, OriginalDefinition: var record } && !IsSame(target, record)
                    => from argument in arguments
                       where argument.ArgumentKind is not ArgumentKind.DefaultValue
                       let site = argument.Syntax.GetReference()
                       from parameter in new[] { argument.Parameter?.OriginalDefinition }.OfType<IParameterSymbol>()
                       from input in Inputs(argument.Value)
                       select new MemberFact.PassedToBase(record, parameter, input, site),
                IDeconstructionAssignmentOperation { Target: ITupleOperation targets, Value: var value } assignment
                    when analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.PropertySet }
                    && !host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Before(Root(operation), step => step.Syntax == assignment.Syntax).FromEntry
                    => from target in targets.Descendants(static part => part is ITupleOperation).OfType<IMemberReferenceOperation>()
                       where target.Instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                       from fact in Stores(target.Member, value, assignment, analysis.ContainingSymbol)
                       select fact,
                _ => DeclaredOperations.MemberWrite(operation) is (var member, var value) ? Stores(member, value, operation, analysis.ContainingSymbol) : [],
            };

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<MemberFact> facts, CompilationAnalysisContext end) {
            ImmutableArray<ImmutableHashSet<ISymbol>> changes = [.. facts.OfType<MemberFact.With>().Select(static change => change.Members)];
            ImmutableHashSet<MemberFact.Recomputed> recomputed = [.. facts.OfType<MemberFact.Recomputed>()];
            ILookup<ISymbol, ISymbol> copies = facts.OfType<MemberFact.Stored>().Where(static stored => stored is { IsCopy: true, Member: IPropertySymbol { SetMethod: not null } })
                .ToLookup(static stored => stored.Input, static stored => stored.Member, SymbolEqualityComparer.Default);

            IEnumerable<ISymbol> States(ISymbol input) => DeclaredOperations.StoredMembers(input, copies[input]);

            bool IsLeftBehind(ISymbol member, ISymbol state) => changes.Any(change => change.Contains(state.OriginalDefinition) && !change.Contains(member.OriginalDefinition));

            bool IsStale(ISymbol member, ISymbol state)
                => state is IPropertySymbol { SetMethod: { } setter, OriginalDefinition: var property } && !IsSame(state, member)
                && !recomputed.Contains(new(member, State: null)) && !recomputed.Contains(new(member, property)) && (IsExternallyVisible(setter) || IsLeftBehind(member, property));

            return [
                .. from rows in (
                       from stored in facts.OfType<MemberFact.Stored>()
                       where !stored.IsCopy || stored.IsInitializer
                       from state in States(stored.Input)
                       where IsStale(stored.Member, state)
                       select (stored.Member, State: state, stored.Site)).GroupBy(static row => row.Member, SymbolEqualityComparer.Default)
                   let first = rows.OrderBy(static row => row.State.Name, StringComparer.Ordinal).First()
                   let model = host.Model(first.Site.SyntaxTree)
                   select Descriptors.StaleInitializer.With(
                       rows.Key.Locations[0], model, GetterEdits(rows.Key, first.Site, States, model, end.CancellationToken), end.CancellationToken, rows.Key.Name, first.State.Name),
                .. from argument in facts.OfType<MemberFact.PassedToBase>()
                   from member in BaseTypesAndSelf(argument.Parameter.ContainingType).SelectMany(type => type.GetMembers(argument.Parameter.Name)).Take(1)
                       .Concat(copies[argument.Parameter]).OfType<IPropertySymbol>()
                       .Where(property => (property.SetMethod is not null || HasBackingField(property.OriginalDefinition))
                           && BaseTypesAndSelf(argument.Record).TakeWhile(type => !IsSame(type, property.ContainingType)).All(type => type.GetMembers(property.Name).IsEmpty)).Take(1)
                   from state in States(argument.Input)
                   where IsStale(member, state) && (member.SetMethod is not null || IsLeftBehind(member, state))
                   group (Member: member, State: state) by argument.Site into rows
                   let first = rows.OrderBy(static row => row.State.Name, StringComparer.Ordinal).First()
                   select Diagnostic.Create(Descriptors.StaleInitializer, rows.Key.GetSyntax(end.CancellationToken).GetLocation(), first.Member.Name, first.State.Name),
            ];
        }

        private static IEnumerable<MemberFact> Stores(ISymbol member, IOperation value, IOperation operation, ISymbol container)
            => member is { IsStatic: false, ContainingType.IsRecord: true, OriginalDefinition: var definition } && !IsInside<IAnonymousFunctionOperation>(operation)
                ? container switch {
                    IMethodSymbol { MethodKind: MethodKind.PropertySet, AssociatedSymbol: IPropertySymbol { OriginalDefinition: var state } } => [new MemberFact.Recomputed(definition, state)],
                    IMethodSymbol { MethodKind: MethodKind.Constructor, Parameters: [{ Type: var source }], ContainingType: var record } when IsSame(source, record) && IsReset(value)
                        => [new MemberFact.Recomputed(definition, State: null)],
                    IFieldSymbol or IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Constructor } => Inputs(value).Select(input => new MemberFact.Stored(
                        definition, input, IsSame(ReferencedSymbol(value), input), operation is ISymbolInitializerOperation, operation.Syntax.GetReference())),
                    _ => [],
                }
                : [];

        private static bool IsReset(IOperation value)
            => SkipConversions(value) switch {
                IDelegateCreationOperation => true,
                IObjectCreationOperation { Arguments: var arguments, Initializer: null } => arguments.All(static argument => IsReset(argument.Value)),
                var operand => operand.ConstantValue.HasValue || operand is IDefaultValueOperation,
            };

        private static IEnumerable<ISymbol> Inputs(IOperation value)
            => value.DescendantsAndSelf().Select(static ISymbol? (read) => read switch {
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } parameter } => parameter,
                IPropertyReferenceOperation {
                    Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Property.OriginalDefinition: var property,
                } => property,
                _ => null,
            }).OfType<ISymbol>().Distinct(SymbolEqualityComparer.Default);

        private static ImmutableArray<Edit> GetterEdits(ISymbol member, SyntaxReference site, Func<ISymbol, IEnumerable<ISymbol>> states, SemanticModel model, CancellationToken token)
            => member is IPropertySymbol { Type: { IsValueType: true } or { SpecialType: SpecialType.System_String } }
                && site.GetSyntax(token) is EqualsValueClauseSyntax {
                    Value: var value, Parent: PropertyDeclarationSyntax {
                        AccessorList.Accessors: [{ AttributeLists.Count: 0, Modifiers.Count: 0, Keyword.RawKind: (int)SyntaxKind.GetKeyword }],
                    } declaration,
                }
                && model.GetOperation(value, token) is { } operation && ValueSemantics.IsTotal(operation)
                && operation.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                    .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).ToImmutableArray() is var reads
                && reads.SelectMany(read => states(read.Parameter).Where(state => !IsSame(state, member)).Take(1).Select(state => Edits.Replace(read.Syntax, $"{state}")))
                    .ToImmutableArray() is var replacements
                && replacements.Length == reads.Length
                    ? [
                        Edits.Replace(declaration, $"{Location.Create(declaration.SyntaxTree, TextSpan.FromBounds(declaration.SpanStart, declaration.Identifier.Span.End))} => {value};"),
                        .. replacements,
                    ]
                    : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnassignedMemberReadRule() : CompilationStartAnalyzer(Descriptors.UnassignedMemberRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        SourceGraph<ISymbol, ImmutableArray<ISymbol>> graph = new((member, cancellation) => {
            ImmutableArray<IOperation> reads = member is not IFieldSymbol && host.ReturnedValue(member, cancellation) is { } value
                ? [.. TraverseBreadthFirst([value], static node => node.ChildOperations.Where(static child
                    => !IsConditionallyEvaluated(child) && child is not (INameOfOperation or IAnonymousFunctionOperation or ILocalFunctionOperation)))]
                : [];
            return ([.. reads.Where(IsDereferenced).Select(OwnMember).OfType<ISymbol>()], [.. reads.Select(OwnMember).OfType<ISymbol>().Where(static symbol => symbol is not IFieldSymbol)]);
        });
        return [
            new AnalyzerAction.Operation([OperationKind.PropertyReference, OperationKind.Invocation], (read, analysis)
                => analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: { TypeKind: TypeKind.Class } type }
                    && OwnMember(read) is { } member && !IsWriteOnly(read) && !IsInside<INameOfOperation>(read) && !IsInside<ILoopOperation>(read)
                    && ContainingBody(read) is IConstructorBodyOperation body
                    && ((body.Initializer is IExpressionStatementOperation { Operation: var initializer } ? initializer : body.Initializer)
                        is not IInvocationOperation { TargetMethod: { MethodKind: MethodKind.Constructor, ContainingType: var chained } } || !IsSame(chained, type))
                    && graph.From(member, analysis.CancellationToken).SelectMany(static members => members)
                        .Where(state => IsUninitialized(state, type, analysis.CancellationToken)).Distinct(SymbolEqualityComparer.Default).ToImmutableArray() is { IsEmpty: false } candidates
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && candidates.FirstOrDefault(state => flow.Before(read, write => write switch {
                        IAssignmentOperation { Target: var target } => (target is ITupleOperation
                            ? target.Descendants().Where(static part => part is not ITupleOperation && part.Parent is ITupleOperation)
                            : [target]).Any(part => IsSame(OwnMember(part), state)),
                        IArgumentOperation { Parameter.RefKind: RefKind.Out or RefKind.Ref, Value: var target } => IsSame(OwnMember(target), state),
                        _ => false,
                    }).FromEntry) is { } unassigned
                        ? [Diagnostic.Create(Descriptors.UnassignedMemberRead, read.Syntax.GetLocation(), member.Name, unassigned.Name)]
                        : []),
        ];
    }

    private static ISymbol? OwnMember(IOperation operation)
        => operation switch {
            IInvocationOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, TargetMethod: var method }
                when IsNonVirtual(method) => method.OriginalDefinition,
            IPropertyReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Property: { GetMethod: { } getter } property }
                when IsNonVirtual(getter) => property.OriginalDefinition,
            IFieldReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Field: var field } => field.OriginalDefinition,
            _ => null,
        };

    private static bool IsUninitialized(ISymbol member, INamedTypeSymbol type, CancellationToken token)
        => IsSame(member.ContainingType, type) && MemberType(member) is { IsReferenceType: true } && member.DeclaringSyntaxReferences is [var declaration]
        && (member, declaration.GetSyntax(token)) switch {
            (IFieldSymbol { IsReadOnly: true }, VariableDeclaratorSyntax { Initializer: null }) => true,
            (IPropertySymbol { SetMethod: null or { IsInitOnly: true } }, PropertyDeclarationSyntax { Initializer: null, ExpressionBody: null, AccessorList.Accessors: var accessors })
                => accessors.All(static accessor => accessor is { Body: null, ExpressionBody: null }),
            _ => false,
        };

    private static bool IsDereferenced(IOperation read)
        => ExplicitParent(read) switch {
            IArrayElementReferenceOperation { ArrayReference: var array } => SkipConversions(array) == read,
            { } call => CallGraph.Instance(call) is { } instance && SkipConversions(instance) == read,
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RecursiveToStringRule() : CompilationStartAnalyzer(Descriptors.RecursiveToString) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Symbol([SymbolKind.Property], (symbol, analysis)
                => symbol is IPropertySymbol { IsVirtual: false, IsAbstract: false, ContainingType: { IsRecord: true } owner } property && IsPrinted(property)
                    && host.ReturnedValue(property, analysis.CancellationToken) is { } value and not IThrowOperation
                    && (CreatedType(value, owner) ?? PrintedRecord(property, analysis.CancellationToken)) is { } record && PrintsMembers(record)
                    && TraverseBreadthFirst<ITypeSymbol>([record.OriginalDefinition], type => BaseTypesAndSelf(type).TakeWhile(IsInSource)
                            .SelectMany(static ancestor => ancestor.GetMembers()).Where(IsPrinted)
                            .Select(member => PrintedRecord(member, analysis.CancellationToken)?.OriginalDefinition).OfType<ITypeSymbol>(), SymbolEqualityComparer.Default)
                        .Any(type => InheritsFrom(type, owner))
                        ? [Diagnostic.Create(Descriptors.RecursiveToString, property.Locations[0], property.Name, record.ToDisplayString(s_displayFormat))]
                        : []),
        ];

    private static ITypeSymbol? CreatedType(IOperation value, INamedTypeSymbol owner)
        => value switch {
            IObjectCreationOperation { Type: var type } => type,
            IWithOperation { Operand: IInstanceReferenceOperation } or IInstanceReferenceOperation when !owner.IsAbstract => owner,
            _ => null,
        };

    private static ITypeSymbol? PrintedRecord(ISymbol member, CancellationToken token)
        => MemberType(member) is { IsRecord: true } type && (type.IsValueType || type.NullableAnnotation is NullableAnnotation.NotAnnotated) && AlwaysPrintsMembers(type, token) ? type : null;

    private static bool AlwaysPrintsMembers(ITypeSymbol type, CancellationToken token)
        => PrintsMembers(type) && (type.IsSealed || (type.IsClosed && type.GetClosedDerivedTypeInfo(token) is { IsComplete: true, ClosedDerivedTypes: var cases }
            && cases.All(derived => AlwaysPrintsMembers(derived, token))));

    private static bool PrintsMembers(ITypeSymbol type)
        => type.IsRecord && IsSynthesized(type, nameof(ToString)) && BaseTypesAndSelf(type).TakeWhile(IsInSource).All(static ancestor => IsSynthesized(ancestor, "PrintMembers"));

    private static bool IsSynthesized(ITypeSymbol type, string name) => type.GetMembers(name).Any(static member => member.IsImplicitlyDeclared);

    private static bool IsPrinted(ISymbol member)
        => member is { IsStatic: false, DeclaredAccessibility: Accessibility.Public } and (IFieldSymbol or IPropertySymbol { IsIndexer: false, IsOverride: false, GetMethod: not null });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StoredCollectionViewRule() : CompilationStartAnalyzer(Descriptors.StoredCollectionView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Mutations collections = host.Table(static start => new Mutations(start));
        Views views = host.Table(static start => new Views(start));
        return [new AnalyzerAction.NamedType(type => type.TypeKind is TypeKind.Class or TypeKind.Struct ? new TypeState(collections, views, type) : null)];
    }

    private static bool IsConstruction(IOperation operation, ISymbol container)
        => container is IMethodSymbol { MethodKind: MethodKind.Constructor } or IFieldSymbol or IPropertySymbol
        && !IsInside<IAnonymousFunctionOperation>(operation) && !IsInside<ILocalFunctionOperation>(operation);

    private static ISymbol? StateOf(IOperation value, INamedTypeSymbol type)
        => SkipConversions(value) switch {
            IMemberReferenceOperation {
                Member: (IFieldSymbol or IPropertySymbol) and { IsStatic: false, OriginalDefinition: var member },
                Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } when IsSame(member.ContainingType, type) => member,
            IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner }, OriginalDefinition: var parameter } }
                when IsSame(owner, type) => parameter,
            _ => null,
        };

    private static ISymbol? Projection(IOperation read)
        => ExplicitParent(read) switch { IArgumentOperation { Parent: var call } => call, var parent => parent } switch {
            IInvocationOperation { TargetMethod: var method } when OverriddenMembersAndSelf(method).Last().ContainingType.SpecialType is not SpecialType.System_Object => method.OriginalDefinition,
            IPropertyReferenceOperation { Property.OriginalDefinition: var property } => property,
            IArrayElementReferenceOperation { ArrayReference.Type: var array } => array,
            _ => null,
        };

    // --- [MODELS]

    private sealed record Source(ISymbol State, ISymbol? Projection, bool IsView);

    private closed record StateFact {
        internal sealed record Store(ISymbol Member, ISymbol? Value, ImmutableArray<Source> Sources, Location Site) : StateFact;

        internal sealed record Read(ISymbol State, ISymbol? Projection, ISymbol? Change) : StateFact;
    }

    // --- [STATE]

    private sealed class TypeState(Mutations collections, Views views, INamedTypeSymbol type) : ScopeAnalyzer<StateFact, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds
            => [
                OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.ParameterReference,
                OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.SimpleAssignment,
            ];

        protected override IEnumerable<StateFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => IsConstruction(operation, analysis.ContainingSymbol)
                ? DeclaredOperations.MemberWrite(operation) is ( { IsStatic: false } member, var value) && IsSame(member.ContainingType, type)
                    ? [new StateFact.Store(member, StateOf(value, type), [.. Sources(value)], operation.Syntax.GetLocation())]
                    : []
                : StateOf(operation, type) is { } state ? [new StateFact.Read(state, Projection(operation), collections.Change(operation, state))] : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<StateFact> facts, SymbolAnalysisContext end) {
            ImmutableArray<StateFact.Store> stores = [.. facts.OfType<StateFact.Store>()];
            ILookup<ISymbol, StateFact.Read> reads = facts.OfType<StateFact.Read>().ToLookup(static read => read.State, SymbolEqualityComparer.Default);

            IEnumerable<ISymbol> Holders(ISymbol state)
                => DeclaredOperations.StoredMembers(state,
                    reads[state].Select(static read => read.State).Take(1).Concat(stores.Where(store => IsSame(store.Value, state)).Select(static store => store.Member)));

            bool Drifts(ISymbol state, Source source)
                => reads[state].Select(static read => read.Change).OfType<ISymbol>().ToImmutableArray() is var changes && source switch {
                    { IsView: true } => changes.Any(change => IsSame(change, state)),
                    { Projection: { } projection } => !reads[state].Any(read => SymbolEqualityComparer.Default.Equals(read.Projection, projection))
                        && changes.Any(change => IsSame(change, projection) || (change is not (IFieldSymbol or IParameterSymbol or IPropertySymbol { IsIndexer: false })
                            && (projection is not IPropertySymbol { IsIndexer: false } || (change is IMethodSymbol && !collections.IsReorder(change))))),
                    _ => collections.IsMutable(MemberType(state)) && (!changes.IsEmpty || state is IParameterSymbol || state.DeclaredAccessibility is not Accessibility.Private
                        || collections.IsConcurrent(MemberType(state)) || stores.Any(store => store.Value is IParameterSymbol && IsSame(store.Member, state))),
                };

            return from store in stores
                   where !IsSettable(store.Member) && reads[store.Member].All(static read => read.Change is null)
                   from state in store.Sources.SelectMany(source => Holders(source.State).Where(state => !IsSame(state, store.Member) && Drifts(state, source)))
                       .OrderBy(static state => state.Name, StringComparer.Ordinal).Take(1)
                   select Diagnostic.Create(Descriptors.StoredCollectionView, store.Site, store.Member.Name, state.Name);
        }

        private static bool IsSettable(ISymbol member)
            => member is IFieldSymbol { IsReadOnly: false, DeclaredAccessibility: not Accessibility.Private }
                or IPropertySymbol { SetMethod: { IsInitOnly: false, DeclaredAccessibility: not Accessibility.Private } };

        // --- [SOURCES]

        private IEnumerable<Source> Sources(IOperation value)
            => SkipConversions(value) switch {
                var view when views.Source(view) is { } source => CopiedSources(source, isView: true),
                IInvocationOperation call when CopiesElements(call) && Receiver(call) is { } receiver => CopiedSources(receiver, isView: false),
                IInvocationOperation { TargetMethod: { IsExtensionMethod: true } method, Type: { } result } call when !IsInSource(method) && collections.IsCollection(result) => ProjectedSources(call),
                ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var collection }] } => CopiedSources(collection, isView: false),
                { Type: { } result } read when result.IsUnmanagedType || result.SpecialType is SpecialType.System_String => ProjectedSources(read),
                _ => [],
            };

        private IEnumerable<Source> CopiedSources(IOperation collection, bool isView)
            => StateOf(collection, type) is { } state ? [new(state, Projection: null, isView)]
                : Sources(collection).ToImmutableArray() is { IsEmpty: false } sources ? sources.Select(source => source with { IsView = source.IsView && isView })
                : isView ? [] : ProjectedSources(collection);

        private IEnumerable<Source> ProjectedSources(IOperation value)
            => value.DescendantsAndSelf(static node => node is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .Select(read => read.Type is { IsReferenceType: true, SpecialType: not SpecialType.System_String }
                    && StateOf(read, type) is { } state && Projection(read) is { } projection ? new Source(state, projection, IsView: false) : null).OfType<Source>();

        private bool CopiesElements(IInvocationOperation call)
            => call is { TargetMethod: var method, Type: { } result } && !IsInSource(method) && !collections.IsMutator(method) && collections.IsCollection(result)
            && Receiver(call)?.Type is { } source && ElementType(source) is { } element && SymbolEqualityComparer.Default.Equals(ElementType(result), element);

        private static ITypeSymbol? ElementType(ITypeSymbol type)
            => type is IArrayTypeSymbol { ElementType: var element }
                ? element
                : type.AllInterfaces.CastArray<ITypeSymbol>().Add(type).OfType<INamedTypeSymbol>()
                    .FirstOrDefault(static contract => contract.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T)?.TypeArguments[0];
    }
}
