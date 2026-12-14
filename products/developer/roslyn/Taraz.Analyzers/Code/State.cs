using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CapturedWriteRule() : RuleSource(Descriptors.s_capturedWrite) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ControlFlow flow = ControlFlow.For(compilation);
        Mutations mutations = Mutations.For(compilation);
        static bool Combinator(IInvocationOperation call)
            => call.TargetMethod.Name switch {
                "Switch" => true,
                "Iter" or "IfSome" or "IfSucc" or "IfFail" or "IfNone" or "Do" or "ForEach" or "Traverse" or "TraverseM" or "Map" or "Select" or "Bind" or "SelectMany"
                    or "Filter" or "Where" or "Choose" or "Fold" or "Match" => !call.Arguments.Where(static argument => !argument.IsImplicit).Skip(2).Any(),
                _ => false,
            };
        IEnumerable<Diagnostic> Captured(IEnumerable<IOperation> operations, SemanticModel model, CancellationToken token) {
            ILookup<ISymbol?, IOperation> bodies = operations.ToLookup(static operation => Ancestor<IOperation>(operation, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation function => function.Symbol,
                ILocalFunctionOperation function => function.Symbol,
                _ => null,
            }, SymbolEqualityComparer.Default);
            ISymbol? Symbol(IOperation operation) => operation switch {
                { Syntax: IdentifierNameSyntax name } when name.FirstAncestorOrSelf<QueryExpressionSyntax>() is not null && model.GetSymbolInfo(name, token).Symbol is IRangeVariableSymbol range => range,
                IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation } field => field.Field,
                _ => Variable(operation),
            };
            ImmutableArray<(ISymbol? Symbol, IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> uses = [..
                ControlFlow.Trace(
                    new (ISymbol? Function, ImmutableArray<IInvocationOperation> Calls, ImmutableHashSet<ISymbol> Seen)[] { (null, [], [with(SymbolEqualityComparer.Default)]) },
                    step => (
                        from argument in bodies[step.Function].OfType<IArgumentOperation>().Reverse()
                        where argument.Parameter?.Type.TypeKind is TypeKind.Delegate || argument.Value.DescendantsAndSelf().Any(static held => held is IAnonymousFunctionOperation)
                        from calls in argument.Parent switch {
                            IInvocationOperation call when Combinator(call) => new[] { step.Calls.Add(call) },
                            IInvocationOperation call when mutations.Suspended(call) => [step.Calls],
                            _ => [],
                        }
                        from target in flow.Targets(ControlFlow.At(argument.Value), token)
                        let function = target.OriginalDefinition
                        where bodies.Contains(function) && !step.Seen.Contains(function)
                        select ((ISymbol?)function, calls, step.Seen.Add(function)),
                        from operation in bodies[step.Function]
                        from use in operation switch {
                            IAnonymousFunctionOperation or ILocalFunctionOperation => [],
                            IVariableDeclaratorOperation { Initializer.Value: { } initializer } variable => new[] { (Symbol: (ISymbol?)variable.Symbol, Source: operation, Value: initializer) },
                            IInvocationOperation call when mutations.Mutates(call.TargetMethod) && Receiver(call) is { } receiver => [(null, call, Stripped(receiver))],
                            IArrayElementReferenceOperation element when Written(element) => [(null, element, Stripped(element.ArrayReference))],
                            IPropertyReferenceOperation { Instance: { } receiver } reference when Written(reference) && mutations.Mutates(reference.Property) => [(null, reference, Stripped(receiver))],
                            { Parent: { } writer } when Written(operation) && Symbol(operation) is { } symbol => [(symbol, writer, operation)],
                            _ when Symbol(operation) is { } symbol => [(symbol, operation, operation)],
                            _ => [],
                        }
                        select (use.Symbol, use.Source, use.Value, step.Calls)),
                    depthFirst: true, token)];
            ImmutableArray<(ISymbol? Symbol, IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> writes = [.. uses.Where(static use => !use.Calls.IsEmpty && use.Source != use.Value && use.Source is not IVariableDeclaratorOperation)];
            ConcurrentDictionary<(IOperation Value, ImmutableArray<IInvocationOperation> Calls), ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)>> origins = [];
            ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)> Origins(IOperation source, ImmutableArray<IInvocationOperation> calls) => origins.GetOrAdd((source, calls), _ => [..
                ControlFlow.Trace<ControlFlow.Value, (SyntaxTree Tree, TextSpan Span)>([ControlFlow.At(source)], current => {
                    IOperation value = Stripped(current.Operation);
                    ISymbol? symbol = Symbol(value);
                    ImmutableArray<Optional<ControlFlow.Value>> definitions = (value, symbol) switch {
                        (IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } conversion, _) => [current.With(conversion.Operand)],
                        (IConditionalAccessInstanceOperation conditional, _) when Ancestor<IConditionalAccessOperation>(conditional, access => access.Operation.Syntax == conditional.Syntax) is { Operation: var receiver } => [current.With(receiver)],
                        (_, IRangeVariableSymbol range) when range.DeclaringSyntaxReferences[0].GetSyntax(token) is LetClauseSyntax let && model.GetOperation(let.Expression, token) is { } aliased && Symbol(Stripped(aliased)) is not null => [ControlFlow.At(aliased)],
                        (ILocalReferenceOperation or IParameterReferenceOperation, not IRangeVariableSymbol) => flow.Values(current.With(value), calls, token),
                        (IFlowCaptureReferenceOperation, _) => [.. flow.Values(current.With(value), token).Where(static definition => definition.HasValue)],
                        _ => [default],
                    };
                    return (definitions.Where(static definition => definition.HasValue).Select(static definition => definition.Value),
                        definitions.Where(static definition => !definition.HasValue).SelectMany(_ => symbol?.DeclaringSyntaxReferences.Select(static declaration => (declaration.SyntaxTree, declaration.Span)) ?? [(value.Syntax.SyntaxTree, value.Syntax.Span)]));
                }, depthFirst: true, token)]);
            IEnumerable<(IOperation Value, IOperation Origin, IOperation Within, ImmutableArray<IInvocationOperation> Calls)> Bindings(
                IGrouping<ISymbol?, (ISymbol? Symbol, IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> uses)
                => uses.Key is IRangeVariableSymbol range
                && range.DeclaringSyntaxReferences[0].GetSyntax(token) is QueryClauseSyntax clause
                && (clause switch { FromClauseSyntax drawn => drawn.Expression, LetClauseSyntax alias => alias.Expression, _ => null }) is { } expression
                && model.GetOperation(expression, token) is { } source
                && clause.FirstAncestorOrSelf<QueryExpressionSyntax>() is { } query && model.GetOperation(query, token) is { } within && uses.First() is var first
                    ? [(source, first.Value, within, [.. first.Calls.TakeWhile(held => !query.Span.Contains(held.Syntax.Span))])]
                    : from use in uses
                      where use.Source is IVariableDeclaratorOperation or ISimpleAssignmentOperation { Target: ILocalReferenceOperation }
                      let value = (use.Source as ISimpleAssignmentOperation)?.Value ?? use.Value
                      select (value, value, value, use.Calls);

            return writes.IsEmpty ? [] : (
                from named in uses.GroupBy(static use => use.Symbol, SymbolEqualityComparer.Default)
                where (
                    from bound in Bindings(named)
                    let captured = (
                        from write in writes
                        where bound.Calls.Length < write.Calls.Length && bound.Calls.SequenceEqual(write.Calls.Take(bound.Calls.Length)) && flow.Precedes(bound.Value, write.Calls[bound.Calls.Length], bound.Within, token)
                            && (write.Symbol is null ? Origins(bound.Origin, bound.Calls).Overlaps(Origins(write.Value, write.Calls)) : Same(write.Symbol, named.Key))
                        select write).ToImmutableArray()
                    where !captured.IsEmpty && uses.Any(read => read.Source == read.Value
                        && captured.Any(write => write.Value != read.Value
                            && ((write.Symbol is { } written && Same(written, read.Symbol))
                                || (write.Symbol is null && Origins(bound.Origin, bound.Calls).Overlaps(Origins(read.Value, read.Calls))))
                            && flow.Precedes(write.Calls[bound.Calls.Length], read.Calls.ElementAtOrDefault(bound.Calls.Length) ?? read.Value, bound.Within, token)))
                    select bound).Any()
                select named.Key).OfType<ISymbol>().Select(static symbol => Diagnostic.Create(Descriptors.s_capturedWrite, symbol.Locations[0], symbol.Name));
        }

        return [new BlockRule(block =>
            block.OperationBlocks is [{ SemanticModel: { } model }, ..] blocks && blocks.SelectMany(static root => root.DescendantsAndSelf()) is var operations
            && operations.Any(static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation)
                ? Captured(operations, model, block.CancellationToken)
                : [])];
    }
}

public sealed class MutableStateRule() : RuleSource(Descriptors.s_mutableState) {
    private const string Built = "`init`, `readonly`, or `required` `{ get; init; }`, and implement a host interface setter explicitly";

    private const string Shared = "`static readonly` immutable values, return next state from each operation, or share an `Atom` its owner creates once";

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? collection = types.Resolved(typeof(ICollection));
        INamedTypeSymbol? immutable = types.Resolved(typeof(IImmutableList<>));
        static bool Owner(INamedTypeSymbol type) => type is { TypeKind: TypeKind.Class or TypeKind.Struct, IsRefLikeType: false };
        static bool Hidden(IMethodSymbol setter, INamedTypeSymbol type)
            => (setter.DeclaredAccessibility, type) switch {
                (Accessibility.Private, { TypeKind: TypeKind.Class }) => true,
                (Accessibility.Internal, { TypeKind: TypeKind.Class, BaseType.SpecialType: not SpecialType.System_Object }) => true,
                (Accessibility.Internal, { TypeKind: TypeKind.Class, Interfaces.IsEmpty: false }) => true,
                _ => false,
            };
        bool Collection(ITypeSymbol type)
            => (type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } ? held : type) is var stored
            && collection is not null && stored.AllInterfaces.Any(held => Same(held, collection)) && !SymbolEqualityComparer.Default.Equals(stored.ContainingNamespace, immutable?.ContainingNamespace);
        (string Holder, string Scope, string Remedy)? Changed(ISymbol member)
            => member switch {
                IFieldSymbol { IsStatic: true, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false } field when !Exposed(field) => (field.Name, "static", Shared),
                IEventSymbol { IsStatic: true, AddMethod.IsImplicitlyDeclared: true } notification => (notification.Name, "static", Shared),
                IPropertySymbol { IsStatic: true, IsAbstract: false, SetMethod.IsInitOnly: false } property => (property.Name, "static", Shared),
                IPropertySymbol { IsStatic: false, IsOverride: false, IsImplicitlyDeclared: false, ExplicitInterfaceImplementations.IsEmpty: true, SetMethod: { IsInitOnly: false } setter, ContainingType: var type } property
                    when Owner(type) && !Hidden(setter, type) && !(Exposed(property) && Collection(property.Type)) => (type.Name, "instance", Built),
                IFieldSymbol { IsStatic: false, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false, ContainingType: var type } field
                    when Owner(type) && !Exposed(field)
                    && (field.IsRequired
                        ? field.DeclaringSyntaxReferences.All(static held => held.GetSyntax() is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1 } })
                        : type.IsRecord || field.DeclaredAccessibility is not Accessibility.Private) => (type.Name, "instance", Built),
                INamedTypeSymbol { IsRecord: true, IsValueType: true, IsReadOnly: false } record
                    when record.InstanceConstructors.Any(static constructor => constructor.Parameters.Any() && constructor.DeclaringSyntaxReferences.Any(static held => held.GetSyntax() is RecordDeclarationSyntax)) =>
                    (record.Name, "instance", Built),
                _ => null,
            };
        return [new SymbolRule([SymbolKind.Property, SymbolKind.Field, SymbolKind.Event, SymbolKind.NamedType], (symbol, _) =>
            Sourced(symbol) && Changed(symbol) is { } changed
                ? [Diagnostic.Create(Descriptors.s_mutableState, symbol.Locations.FirstOrDefault(), changed.Holder, changed.Scope, changed.Remedy)]
                : [])];
    }
}

public sealed class SelfNestingStateRule() : RuleSource(Descriptors.s_selfNestingState) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<IMethodSymbol> equalities = [
            .. Members(compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. Members(WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
        ];
        static ISymbol? Held(IOperation value) => Variable(Stripped(value)) ?? (Stripped(value) as IMemberReferenceOperation)?.Member;
        static IEnumerable<IOperation> Scope(IOperation operation)
            => Chain(operation.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation or IMethodBodyBaseOperation));
        bool Equality(ISymbol member) => Among(member, equalities);
        bool Tested(ILoopOperation loop, ISymbol state)
            => loop.Descendants().Any(held => held switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } =>
                    (Held(left), Held(right)) is ( { } first, { } second) && (Same(first, state) || Same(second, state)),
                IInvocationOperation call when Fulfills(call.TargetMethod, Equality) => (call.Instance is { } instance && Same(Held(instance), state)) || call.Arguments.Any(argument => Same(Held(argument.Value), state)),
                _ => false,
            });
        static bool Wrapped(IOperation creation, ISymbol state)
            => creation.ChildOperations.OfType<IArgumentOperation>().Any(argument => Same(Held(argument.Value), state)
                || (Stripped(argument.Value) is ICollectionExpressionOperation { Elements: var elements } && elements.Any(element => Same(Held(element), state))));
        static ISymbol? State(IOperation creation, IEnumerable<IOperation> scope)
            => Consumer(creation) switch {
                ISimpleAssignmentOperation { Target: var target } => Held(target),
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var next } } =>
                    scope.OfType<ILoopOperation>().SelectMany(static loop => loop.Descendants().OfType<ISimpleAssignmentOperation>())
                        .Where(assignment => Same(Held(assignment.Value), next)).Select(static assignment => Held(assignment.Target)).FirstOrDefault(static held => held is not null),
                _ => null,
            };
        return [new Rule.Operations<IOperation>([OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (creation, _) =>
            Scope(creation).ToImmutableArray() is var scope && State(creation, scope) is { } state && Wrapped(creation, state)
            && scope.OfType<ILoopOperation>().Any(loop => loop.LoopKind is not LoopKind.ForEach && Tested(loop, state))
                ? [Diagnostic.Create(Descriptors.s_selfNestingState, creation.Syntax.GetLocation(), state.Name)]
                : [])];
    }
}

public sealed class StoredCollectionViewRule() : RuleSource(Descriptors.s_storedCollectionView) {
    private static readonly ImmutableArray<string> s_copies = ["ToArray", "AsMemory", "AsSpan", "ToImmutableArray", "ToList", "ToSeq", "ToArr", "ToLst", "Strict"];

    private static readonly ImmutableArray<string> s_memories = ["System.Memory`1", "System.ReadOnlyMemory`1"];

    private static readonly ImmutableArray<string> s_owners = [
        "System.Linq.Enumerable", "System.MemoryExtensions", "System.Collections.Immutable.ImmutableArray", "System.Collections.Immutable.ImmutableArray`1", "System.Collections.Immutable.ImmutableArray`1+Builder",
        "System.Collections.Generic.List`1", "System.Collections.Generic.Queue`1", "System.Collections.Generic.Stack`1", "System.Collections.Concurrent.ConcurrentBag`1",
        "System.Collections.Concurrent.ConcurrentQueue`1", "System.Collections.Concurrent.ConcurrentStack`1", "System.Collections.Concurrent.BlockingCollection`1",
        "System.Runtime.InteropServices.CollectionsMarshal", "System.ArraySegment`1", "System.Span`1", "System.ReadOnlySpan`1", .. s_memories,
    ];

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> memories = types.Present(s_memories);
        ImmutableArray<IMethodSymbol> copies = [.. types.Present(s_owners).SelectMany(static owner => Members(owner, s_copies)), .. LanguageExtTypes.For(compilation).Methods(s_copies)];
        static ISymbol? Held(IOperation value, INamedTypeSymbol owner)
            => Stripped(value) switch {
                IMemberReferenceOperation { Member: IFieldSymbol or IPropertySymbol, Member.IsStatic: false, Instance: null or IInstanceReferenceOperation } reference when Same(reference.Member.ContainingType, owner) => reference.Member,
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } constructor } parameter }
                    when Same(constructor.ContainingType, owner) && constructor.DeclaringSyntaxReferences.Any(static held => held.GetSyntax() is TypeDeclarationSyntax) => parameter,
                _ => null,
            };
        ISymbol? Copied(IOperation value, INamedTypeSymbol owner)
            => Stripped(value) switch {
                IInvocationOperation call when Among(call.TargetMethod, copies) && Receiver(call) is { } receiver => Held(receiver, owner) ?? Copied(receiver, owner),
                ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var spread }] } => Held(spread, owner),
                IObjectCreationOperation { Type: { } created, Arguments: [var first, ..] } when Among(created.OriginalDefinition, memories) => Held(first.Value, owner) ?? Copied(first.Value, owner),
                _ => null,
            };
        static bool Kept(IParameterSymbol parameter, ISymbol stored, SemanticModel model, CancellationToken token)
            => parameter.ContainingType.IsRecord
                ? !string.Equals(parameter.Name, stored.Name, StringComparison.Ordinal)
                : parameter.DeclaringSyntaxReferences.Select(held => held.GetSyntax(token).FirstAncestorOrSelf<TypeDeclarationSyntax>()).OfType<TypeDeclarationSyntax>()
                    .SelectMany(static type => type.Members).SelectMany(static member => member.DescendantNodes(static node => node is not EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or VariableDeclaratorSyntax { Parent.Parent: BaseFieldDeclarationSyntax } })).OfType<IdentifierNameSyntax>()
                    .Any(name => string.Equals(name.Identifier.ValueText, parameter.Name, StringComparison.Ordinal) && Same(model.GetSymbolInfo(name, token).Symbol, parameter));
        return [new Rule.Operations<IOperation>([OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.SimpleAssignment], (operation, analysis) =>
            (operation switch {
                IFieldInitializerOperation { InitializedFields: [{ IsStatic: false, IsConst: false, ContainingType: var owner } field], Value: var value } => (Stored: (ISymbol?)field, Held: Copied(value, owner)),
                IPropertyInitializerOperation { InitializedProperties: [{ IsStatic: false, ContainingType: var owner } property], Value: var value } => (Stored: property, Held: Copied(value, owner)),
                ISimpleAssignmentOperation { Target: var target, Value: var value } when analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner }
                    && Held(target, owner) is IFieldSymbol or IPropertySymbol => (Stored: Held(target, owner), Held: Copied(value, owner)),
                _ => (Stored: null, Held: null),
            }) is ({ } stored, { } held) && (held is not IParameterSymbol parameter || Kept(parameter, stored, operation.SemanticModel!, analysis.CancellationToken))
                ? [Diagnostic.Create(Descriptors.s_storedCollectionView, operation.Syntax.GetLocation(), stored.Name, held.Name)]
                : [])];
    }
}

public sealed class RetriedEffectRule() : RuleSource(Descriptors.s_retriedEffect) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        Mutations mutations = Mutations.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        INamedTypeSymbol? unit = LanguageExtTypes.For(compilation).Unit;
        INamedTypeSymbol? task = types.Resolved(typeof(Task));
        INamedTypeSymbol? imported = types.GetOrCreateTypeByMetadataName("System.Runtime.InteropServices.LibraryImportAttribute");
        ImmutableArray<INamedTypeSymbol> disposables = [compilation.GetSpecialType(SpecialType.System_IDisposable), .. types.Present("System.IAsyncDisposable")];
        bool Disposable(ITypeSymbol? type) => type is not null && !Bases(type).Contains(task, SymbolEqualityComparer.Default) && disposables.Any(face => type.AllInterfaces.Contains(face, SymbolEqualityComparer.Default) || SymbolEqualityComparer.Default.Equals(type, face));
        static IEnumerable<INamedTypeSymbol> Bases(ITypeSymbol type) => type.BaseType is { } parent ? [parent, .. Bases(parent)] : [];
        bool Creates(IOperation step)
            => step switch {
                IObjectCreationOperation creation => Disposable(creation.Type),
                IInvocationOperation { TargetMethod: var method } => Disposable(method.ReturnType)
                    || ((method.GetDllImportData() is not null || Marked(method, imported) is not null) && method.ReturnType.SpecialType is SpecialType.System_IntPtr),
                _ => false,
            };
        static bool Owned(IOperation? target, ISymbol owner)
            => target is not null && (Stripped(target) switch {
                IDeclarationExpressionOperation declared => Owned(declared.Expression, owner),
                ITupleOperation tuple => tuple.Elements.All(element => Owned(element, owner)),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => true,
                var held => Variable(held) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol) and { } variable
                    && Containers(variable).Skip(1).Any(scope => Same(scope, owner)),
            });
        bool Effect(IOperation step, ISymbol owner, CancellationToken token)
            => step switch {
                IInvocationOperation { TargetMethod: { ReturnsByRef: false, ReturnsByRefReadonly: false } } call when call.Arguments.Any(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out && !Owned(argument.Value, owner)) => true,
                IExpressionStatementOperation { Operation: IInvocationOperation call } => (call.TargetMethod.IsExtensionMethod ? Receiver(call) : call.Instance) is { } receiver ? Outside(receiver, owner, token)
                    : !call.Arguments.Any(argument => argument.Parameter is { RefKind: RefKind.Ref or RefKind.Out } or { Type.TypeKind: TypeKind.Array } && !Outside(argument.Value, owner, token)),
                IExpressionStatementOperation { Operation: IAssignmentOperation assignment } => !Owned(assignment.Target, owner),
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation changed } => !Owned(changed.Target, owner),
                IAssignmentOperation { Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation) } assignment => !Owned(assignment.Target, owner),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var declared } => Stripped(value) is IInvocationOperation or IAwaitOperation && (declared.Name is "_" || Same(declared.Type, unit)),
                _ => false,
            };
        bool Outside(IOperation? receiver, ISymbol owner, CancellationToken token)
            => !Owned(receiver, owner) || (receiver is not null && flow.Origins(ControlFlow.At(receiver), token).Any(origin => origin.Operation switch {
                IFieldReferenceOperation or IPropertyReferenceOperation => true,
                ILocalReferenceOperation or IParameterReferenceOperation => !Owned(origin.Operation, owner),
                _ => false,
            }));
        static bool Followed(IOperation step, Func<ISymbol, ImmutableArray<IOperation>> bodies)
            => step is IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: { IsStatic: true } method } } && !bodies(method.OriginalDefinition).IsEmpty;
        static IEnumerable<IOperation> Run(IOperation value)
            => value.ChildOperations.Where(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).SelectMany(Run).Prepend(value);
        static IEnumerable<(IOperation Body, ISymbol Owner)> Declarations(ISymbol method, IOperation scope, Func<ISymbol, ImmutableArray<IOperation>> bodies)
            => method is IMethodSymbol { MethodKind: MethodKind.LocalFunction or MethodKind.AnonymousFunction }
                ? from function in Root(scope).DescendantsAndSelf()
                  from body in function switch {
                      ILocalFunctionOperation local when Same(local.Symbol, method) && local.Body is { } owned => [owned],
                      IAnonymousFunctionOperation anonymous when Same(anonymous.Symbol, method) => [anonymous.Body],
                      _ => Array.Empty<IBlockOperation>(),
                  }
                  select ((IOperation)body, method)
                : bodies(method).Select(body => (body, method.OriginalDefinition));
        static bool Contingent(IArgumentOperation argument)
            => argument.Parent is IInvocationOperation { TargetMethod: var method }
            && (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type) || method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate));
        IEnumerable<IOperation> Retried(IArgumentOperation argument, Func<ISymbol, ImmutableArray<IOperation>> bodies, CancellationToken token)
            => argument.Parameter?.Type.TypeKind switch {
                TypeKind.Delegate => ControlFlow.Trace(
                    flow.Targets(ControlFlow.At(argument.Value), token).SelectMany(target => Declarations(target, argument, bodies)),
                    root => {
                        ImmutableArray<IOperation> steps = [.. Run(root.Body)];
                        return (steps.OfType<IInvocationOperation>().Where(static call => FixedDispatch(call.TargetMethod))
                            .SelectMany(call => Declarations(call.TargetMethod, call, bodies)),
                            steps.Where(step => Creates(step) || (!Followed(step, bodies) && Effect(step, root.Owner, token))));
                    }, depthFirst: false, token),
                _ when Contingent(argument) => Run(argument.Value).Where(Creates),
                _ => [],
            };
        return [new Rule.Census<(IArgumentOperation Argument, ISymbol Called)>(
            [OperationKind.Invocation, OperationKind.ObjectCreation], (operation, _) =>
            Target(operation) is { } called
                ? (from argument in (operation switch {
                           IInvocationOperation call when mutations.Transition(call) is not null => call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate),
                           _ => [],
                       }).Concat(mutations.Factories(operation)).Distinct()
                   select (called.OriginalDefinition, (argument, called)))
                : [],
            static _ => [],
            (ledger, end) =>
                from candidate in ledger.Seen.Values.SelectMany(static held => held)
                from found in Retried(candidate.Argument, ledger.Bodies, end.CancellationToken).Take(1)
                select Diagnostic.Create(Descriptors.s_retriedEffect, candidate.Argument.Syntax.GetLocation(), Label(candidate.Called), found.Syntax))];
    }
}

public sealed class TeardownConstructionRule() : RuleSource(Descriptors.s_teardownConstruction) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<IMethodSymbol> releases = [
            .. Members(compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)), .. Members(types.GetOrCreateTypeByMetadataName("System.IAsyncDisposable"), "DisposeAsync"),
        ];
        ImmutableArray<ISymbol> created = Declared(compilation, "P:System.Lazy`1.Value", "P:System.Threading.ThreadLocal`1.Value");
        ImmutableArray<ISymbol> tests = Declared(compilation, "P:System.Lazy`1.IsValueCreated", "P:System.Threading.ThreadLocal`1.IsValueCreated");
        bool Release(ISymbol member)
            => member is IMethodSymbol { MethodKind: MethodKind.Destructor } or IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
            || (member is IMethodSymbol method && Fulfills(method, held => Among(held, releases)));
        static string? Stored(IPropertySymbol property, CancellationToken token)
            => property.GetMethod?.DeclaringSyntaxReferences is [var declared]
                ? declared.GetSyntax(token).DescendantNodes().OfType<AssignmentExpressionSyntax>().Where(static assigned => assigned.IsKind(SyntaxKind.CoalesceAssignmentExpression))
                    .Select(static assigned => assigned.Left.GetLastToken().ValueText).FirstOrDefault()
                : null;
        string? Guard(IPropertyReferenceOperation read, CancellationToken token)
            => Among(read.Property, created)
                ? Root(read).DescendantsAndSelf().OfType<IPropertyReferenceOperation>().Any(test => Among(test.Property, tests)) ? null : "test `IsValueCreated` first"
                : !Written(read) && Stored(read.Property, token) is { } field && !Root(read).Syntax.DescendantTokens().Any(token => token.IsKind(SyntaxKind.IdentifierToken) && string.Equals(token.ValueText, field, StringComparison.Ordinal))
                    ? field is "field" ? "keep the value in a field the release can test" : $"release `{field}` where it is set"
                    : null;
        return [new Rule.Operations<IPropertyReferenceOperation>([OperationKind.PropertyReference], (read, analysis) =>
            (Among(read.Property, created) || Sourced(read.Property)) && Release(analysis.ContainingSymbol) && Guard(read, analysis.CancellationToken) is { } guard
                ? [Diagnostic.Create(Descriptors.s_teardownConstruction, read.Syntax.GetLocation(), read.Syntax, Label(analysis.ContainingSymbol), guard)]
                : [])];
    }
}

public sealed class DisposablePropertyRule() : RuleSource(Descriptors.s_disposableProperty) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? task = types.Resolved(typeof(Task));
        ImmutableArray<INamedTypeSymbol> disposables = [compilation.GetSpecialType(SpecialType.System_IDisposable), .. types.Present("System.IAsyncDisposable")];
        static IEnumerable<IOperation> Outcomes(IOperation value)
            => Stripped(value) switch {
                IConditionalOperation { WhenFalse: { } otherwise } chosen => [.. Outcomes(chosen.WhenTrue), .. Outcomes(otherwise)],
                ICoalesceOperation fallback => [.. Outcomes(fallback.Value), .. Outcomes(fallback.WhenNull)],
                ISwitchExpressionOperation switched => switched.Arms.SelectMany(static arm => Outcomes(arm.Value)),
                var result => [result],
            };
        return [new BlockRule(block =>
            block.OwningSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsOverride: false, DeclaredAccessibility: not Accessibility.Private } property }
                ? from returned in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf()).OfType<IReturnOperation>()
                  where returned.ReturnedValue is not null && !Inside<IAnonymousFunctionOperation>(returned)
                  from made in Outcomes(returned.ReturnedValue!).OfType<IObjectCreationOperation>()
                  where made.Type is { } type && type.AllInterfaces.Any(face => Among(face, disposables)) && !Bases(type).Any(held => Same(held, task)) && !Contracted(property)
                  select Diagnostic.Create(Descriptors.s_disposableProperty, made.Syntax.GetLocation(), Label(property), made.Type!.ToDisplayString(s_shown))
                : [])];
    }
}

public sealed class UnownedTemporaryRule() : RuleSource(Descriptors.s_unownedTemporary) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol disposable = compilation.GetSpecialType(SpecialType.System_IDisposable);
        ImmutableArray<INamedTypeSymbol> managed = [.. new[] { typeof(Task), typeof(MemoryStream), typeof(StringReader), typeof(StringWriter) }.Select(types.Resolved).OfType<INamedTypeSymbol>()];
        static bool Scalar(ITypeSymbol? type) => type is { SpecialType: SpecialType.System_Void or SpecialType.System_String } or { TypeKind: TypeKind.Enum } or { IsValueType: true, SpecialType: not SpecialType.None };
        return [new Rule.Operations<IObjectCreationOperation>([OperationKind.ObjectCreation], (made, _) =>
            made.Type is { } type && type.AllInterfaces.Any(face => Same(face, disposable)) && !Bases(type).Prepend(type).Any(held => Among(held, managed))
            && Consumer(made) is { } read && (read switch { IInvocationOperation call => call.Instance, IPropertyReferenceOperation property => property.Instance, _ => null }) is { } receiver
            && Stripped(receiver) == made && Scalar(read.Type)
            && Inside<IAnonymousFunctionOperation>(made) && !Quoted(made)
                ? [Diagnostic.Create(Descriptors.s_unownedTemporary, made.Syntax.GetLocation(), type.ToDisplayString(s_shown), Target(read)!.Name)]
                : [])];
    }
}
