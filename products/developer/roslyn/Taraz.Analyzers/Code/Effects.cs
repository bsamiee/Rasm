using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class LiftedContinuationRule() : RuleSource(Descriptors.s_liftedContinuation) {
    private sealed record Mapping(LambdaExpressionSyntax Continuation, ExpressionSyntax Lifted, MemberAccessExpressionSyntax Access, ITypeSymbol Bound, bool Inferred) {
        internal string Head => Continuation.ToString()[..(Lifted.SpanStart - Continuation.SpanStart)];

        private SyntaxNode Parameters => Continuation.ChildNodes().First(static node => node is ParameterSyntax or ParameterListSyntax);

        internal Edit Replaced(SyntaxNode bind, IMethodSymbol map, TypeArgumentListSyntax? types, ExpressionSyntax body)
            => (Continuation.Modifiers.Any(SyntaxKind.StaticKeyword), types) switch {
                (true, null) => Edits.Replace(bind, $"{Access.Expression}.{map}(static {Parameters} => {body})"),
                (false, null) => Edits.Replace(bind, $"{Access.Expression}.{map}({Parameters} => {body})"),
                (true, { } stated) => Edits.Replace(bind, $"{Access.Expression}.{map}{stated}(static {Parameters} => {body})"),
                (false, { } stated) => Edits.Replace(bind, $"{Access.Expression}.{map}{stated}({Parameters} => {body})"),
            };
    }

    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<IMethodSymbol> lifts = Members(package.IOModule, "lift");
        ImmutableArray<IMethodSymbol> binds = Members(package.IO, "Bind");
        ImmutableArray<IMethodSymbol> pures = [.. Members(package.IOModule, "pure"), .. Members(package.Prelude, "Pure")];
        ImmutableArray<IMethodSymbol> continuations = [.. binds, .. Members(package.IO, "SelectMany")];
        IMethodSymbol? map = Members(package.IO, "Map").FirstOrDefault(static method => method.Parameters is [{ Type.TypeKind: TypeKind.Delegate }]);
        ImmutableArray<ITypeSymbol> values = [
            .. lifts.SelectMany(static lift
                => lift.Parameters is [{ Type: { TypeKind: not TypeKind.Delegate } accepted }] ? [accepted.OriginalDefinition] : Enumerable.Empty<ITypeSymbol>()),
        ];
        bool Valued(ITypeSymbol type) => values.Contains(type.OriginalDefinition, SymbolEqualityComparer.Default);
        static ITypeSymbol Produced(IInvocationOperation step)
            => step.TargetMethod.OriginalDefinition.Parameters[0].Type switch {
                INamedTypeSymbol { DelegateInvokeMethod: { } invoke } => invoke.ReturnType,
                var accepted => accepted,
            };
        static bool Projected(IOperation body)
            => !body.DescendantsAndSelf().Any(static operation => operation is IInvocationOperation or IDynamicInvocationOperation or IAssignmentOperation
                or IIncrementOrDecrementOperation or IEventAssignmentOperation or IRaiseEventOperation or IDynamicObjectCreationOperation
                or ITypeParameterObjectCreationOperation or IObjectCreationOperation);
        (IOperation Body, ExpressionSyntax Syntax)? Lifted(IInvocationOperation step)
            => (step.Arguments is [var argument] ? Lambda(argument.Value) : null) switch {
                { Syntax: LambdaExpressionSyntax { ExpressionBody: { } thunked } and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null } } thunk
                    when !thunk.Body.Descendants().OfType<IParameterReferenceOperation>().Any(reference => Same(reference.Parameter.ContainingSymbol, thunk.Symbol))
                    => Among(step.TargetMethod, lifts) && Sole(thunk.Body) is { } body ? (body, thunked) : null,
                _ => Among(step.TargetMethod, pures) && step.Arguments is [{ Value: { Syntax: ExpressionSyntax given } value }] ? (Stripped(value), given) : null,
            };
        (IAnonymousFunctionOperation Outer, IInvocationOperation Bind)? Continued(IInvocationOperation step)
            => Consumer(step) is IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation outer } } && Sole(outer.Body) == step
            && Consumer(outer) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation bind }
            && Among(bind.TargetMethod, continuations)
                ? (outer, bind)
                : null;
        Mapping? Mapped(IOperation body, IAnonymousFunctionOperation outer, IInvocationOperation bind)
            => outer.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: { } lifted } continuation
                and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
            && Among(bind.TargetMethod, binds) && bind.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }
            && bind.TargetMethod.TypeArguments is [var bound]
                ? new(continuation, lifted, access, bound, SymbolEqualityComparer.Default.Equals(body.Type, bound))
                : null;
        (string Text, Location Location, ImmutableArray<Edit> Edits)? Written(
            IInvocationOperation step, IOperation body, ExpressionSyntax syntax, IAnonymousFunctionOperation outer, IInvocationOperation bind, IMethodSymbol map)
            => (Produced(step), Projected(body), step.Syntax.Parent, Mapped(body, outer, bind), step.Syntax) switch {
                (ITypeParameterSymbol, true, FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause, _, _)
                    when !Among(bind.TargetMethod, binds) && SymbolEqualityComparer.Default.Equals(body.Type, step.TargetMethod.TypeArguments[0])
                    => (FormattableString.Invariant($"let {clause.Identifier.Text} = {syntax}"), step.Syntax.GetLocation(), [Edits.Replace(clause, $"let {clause.Identifier} = {syntax}")]),
                (ITypeParameterSymbol, true, _, { Inferred: true } mapping, _)
                    when body is IParameterReferenceOperation reference && Same(reference.Parameter, outer.Symbol.Parameters.FirstOrDefault())
                    => (mapping.Access.Expression.ToString(), Named(bind), [Edits.Replace(bind.Syntax, $"{mapping.Access.Expression}")]),
                (ITypeParameterSymbol, true, _, { Inferred: true } mapping, _)
                    => (FormattableString.Invariant($"{map.Name}({mapping.Head}{syntax})"), Named(bind), [mapping.Replaced(bind.Syntax, map, types: null, syntax)]),
                (ITypeParameterSymbol, true, _, { } mapping,
                    InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: GenericNameSyntax { TypeArgumentList: var types } } })
                    => (FormattableString.Invariant($"{map.Name}{types}({mapping.Head}{syntax})"), Named(bind), [mapping.Replaced(bind.Syntax, map, types, syntax)]),
                (ITypeParameterSymbol, true, _, { } mapping, _) when step.SemanticModel is { } model
                    => (FormattableString.Invariant($"{map.Name}<{mapping.Bound.ToMinimalDisplayString(model, step.Syntax.SpanStart)}>({mapping.Head}{syntax})"), Named(bind), []),
                (INamedTypeSymbol produced, _, _, _, InvocationExpressionSyntax { Expression: var lift, ArgumentList.Arguments: [{ NameColon: null }] })
                    when Valued(produced) && Variable(body) is { } value
                    && !References(step, value).Any(static reference
                        => Semantics.Written(reference) || reference.Parent is IAddressOfOperation || reference.Syntax.Parent is RefExpressionSyntax)
                    && lifts.FirstOrDefault(held => held.Parameters is [{ Type: var accepted }] && Same(accepted, produced)) is { } direct
                    => (FormattableString.Invariant($"{lift}({syntax})"), step.Syntax.GetLocation(), [
                        lift is MemberAccessExpressionSyntax { Expression: var owner }
                            ? Edits.Replace(step.Syntax, $"{owner}.{direct}({syntax})")
                            : Edits.Replace(step.Syntax, $"{direct}({syntax})"),
                    ]),
                _ => null,
            };
        return map is null || lifts.IsEmpty ? [] : [new Rule.Call([.. lifts, .. pures], (found, analysis) => {
            if (found is IInvocationOperation { SemanticModel: { } model } step && Lifted(step) is { } lifted && Continued(step) is { } continued
                && Written(step, lifted.Body, lifted.Syntax, continued.Outer, continued.Bind, map) is { } written)
                analysis.ReportDiagnostic(Descriptors.s_liftedContinuation.With(
                    written.Location, model, written.Edits, analysis.CancellationToken, continued.Bind.TargetMethod.Name, step.Syntax, written.Text));
        })];
    }
}

public sealed class CatchPredicateRule() : RuleSource(Descriptors.s_catchPredicate) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        static bool Testing(ITypeSymbol? type) => type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean };
        IMethodSymbol? recovery = Members(package.Prelude, "catch").FirstOrDefault(method
            => method is { Arity: 2, Parameters: [{ Type: var tested }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var handled } }] }
            && Testing(tested) && Same(handled, package.Kind));
        ImmutableArray<IMethodSymbol> caught = [.. Members(package.IO, "Catch").Where(static method => method.Parameters.Any(static parameter => Testing(parameter.Type)))];
        ImmutableArray<IMethodSymbol> suspended = [
            .. Members(package.IOModule, "pure"),
            .. Members(package.IOModule, "lift", "liftAsync", "liftVAsync")
                .Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
            .. Members(package.IO, "Uninterruptible", "Timeout", "ApplyBack"),
        ];
        ImmutableArray<IMethodSymbol> recoveries = Members(package.IO, "Catch", "IfFail", "Match", "Combine");
        bool Recovering(IParameterSymbol? parameter)
            => parameter?.OriginalDefinition.Type is INamedTypeSymbol type
            && (Same(type, package.IO) || (type.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned && (Same(returned, package.IO) || Same(returned, package.Kind))));
        IEnumerable<IOperation> Handlers(IOperation end)
            => end is IInvocationOperation call && Among(call.TargetMethod, recoveries)
                ? call.Arguments.Where(argument => Recovering(argument.Parameter)).Select(static argument => argument.Value)
                : [];
        IOperation? Moved(IOperation held)
            => held switch {
                IAnonymousFunctionOperation function => Sole(function.Body),
                IInvocationOperation call when Among(call.TargetMethod, suspended) || Among(call.TargetMethod, recoveries) => null,
                IInvocationOperation { Instance: { } receiver } call when Same(call.TargetMethod.ContainingType, package.IO) => receiver,
                _ => package.Narrowed(held),
            };
        bool Deferred(IOperation end)
            => end switch {
                IConversionOperation { OperatorMethod.ContainingType: { } owner } => Same(owner, package.IO),
                IInvocationOperation call => Among(call.TargetMethod, suspended) || Among(call.TargetMethod, recoveries),
                _ => false,
            };
        return recovery is null || caught.IsEmpty ? [] : [new Rule.Call([.. caught], (found, analysis) => {
            if (found is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access, ArgumentList: var list },
                    Instance: { } source,
                    SemanticModel: { } model,
                } call
                && call.Arguments.FirstOrDefault(static argument => Testing(argument.Parameter?.Type)) is { Value: var predicate }
                && !(Lambda(predicate) is { } function && Sole(function.Body)?.ConstantValue is { HasValue: true, Value: true })
                && host.Flow(call, analysis.GetControlFlowGraph()) is var flow
                && Reached(flow.Origins(source, Moved), end => Handlers(end).SelectMany(handler => flow.Origins(handler, Moved))).Any(end => !Deferred(end)))
                analysis.ReportDiagnostic(Descriptors.s_catchPredicate.With(
                    call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{access.Expression} | {recovery}{list}")], analysis.CancellationToken));
        })];
    }
}

public sealed class AtomUnderLockRule() : RuleSource(Descriptors.s_atomUnderLock) {
    internal override IEnumerable<Rule> Rules(Host host) {
        Mutations mutations = host.Table(static held => new Mutations(held));
        INamedTypeSymbol? gate = host.Type("T:System.Threading.Lock");
        INamedTypeSymbol? monitor = host.Type(typeof(Monitor));
        ImmutableArray<IMethodSymbol> scopes = Members(gate, "EnterScope");
        ImmutableArray<IMethodSymbol> enters = Members(monitor, nameof(Monitor.Enter));
        ImmutableArray<IMethodSymbol> exits = Members(monitor, nameof(Monitor.Exit));
        bool Fresh(IOperation value)
            => Stripped(value) is IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: { } held }
            && (held.SpecialType is SpecialType.System_Object || Same(held, gate));
        bool Unshared(IOperation value, int sites, CancellationToken token)
            => Fresh(value)
            || (Stripped(value) is ILocalReferenceOperation { Local: { RefKind: RefKind.None, DeclaringSyntaxReferences: [var declared] } local, SemanticModel: { } model }
                && model.GetOperation(declared.GetSyntax(token), token) is IVariableDeclaratorOperation { Initializer.Value: var initializer }
                && Fresh(initializer)
                && References(value, local).Take(sites + 1).Count() == sites);
        IOperation? Scoped(IOperation resource)
            => (resource is IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Initializer.Value: var initial }] }] } ? initial : resource)
                is IInvocationOperation { Instance: { } receiver } call && Among(call.TargetMethod, scopes)
                ? receiver
                : null;
        (IOperation Gate, int Sites, IEnumerable<IOperation> Body)? Protected(IOperation operation)
            => operation switch {
                ILockOperation locked => (locked.LockedValue, 1, [locked.Body]),
                IUsingOperation used when Scoped(used.Resources) is { } held => (held, 1, [used.Body]),
                IUsingDeclarationOperation { DeclarationGroup: var declaration, Parent: IBlockOperation block } used when Scoped(declaration) is { } held
                    => (held, 1, block.Operations.SkipWhile(step => step != used).Skip(1)),
                ITryOperation {
                    Catches.IsEmpty: true, Finally.Operations: [IExpressionStatementOperation { Operation: IInvocationOperation { Arguments: [var released] } exit }],
                    Parent: IBlockOperation block,
                } guarded
                    when Among(exit.TargetMethod, exits) && Stripped(released.Value) is ILocalReferenceOperation { Local: var held }
                    && block.Operations.TakeWhile(step => step != guarded).LastOrDefault()
                        is IExpressionStatementOperation { Operation: IInvocationOperation { Arguments: [var acquired] } enter }
                    && Among(enter.TargetMethod, enters) && Same(Variable(Stripped(acquired.Value)), held) => (released.Value, 2, [guarded.Body]),
                _ => null,
            };
        return host.Table(static held => new LanguageExtTypes(held)).Atoms.IsEmpty ? [] : [new Rule.Operation(
            [OperationKind.Lock, OperationKind.Using, OperationKind.UsingDeclaration, OperationKind.Try], (operation, analysis) => {
                if (Protected(operation) is (var held, var sites, var body) && Unshared(held, sites, analysis.CancellationToken)
                    && Reached(body, static step => step.ChildOperations.Where(static child => child is not (ILocalFunctionOperation or IAnonymousFunctionOperation)))
                        .OfType<IInvocationOperation>().FirstOrDefault(step => mutations.Mutated(step) is not null) is { } call)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_atomUnderLock, call.Syntax.GetLocation(), [operation.Syntax.GetLocation()], call.Syntax));
            })];
    }
}

public sealed class FinInEffectRule() : RuleSource(Descriptors.s_finInEffect) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<INamedTypeSymbol> results = [.. new[] { package.Fin, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        bool Result(ITypeSymbol type)
            => type is INamedTypeSymbol named && (Among(named, results) || (Same(named, package.Either) && Same(named.TypeArguments[0], package.Error)));
        bool Doubled(ITypeSymbol? type) => package.Effect(type) && type is INamedTypeSymbol { TypeArguments: [.., var value] } && Result(value);
        static (ITypeSymbol? Type, Location? At) Declared(ISymbol symbol)
            => symbol switch {
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsOverride: false } method when !Contracted(method) => (method.ReturnType, method.Locations.FirstOrDefault()),
                IPropertySymbol { IsOverride: false } property when !Contracted(property) => (property.Type, property.Locations.FirstOrDefault()),
                IFieldSymbol { IsImplicitlyDeclared: false } field => (field.Type, field.Locations.FirstOrDefault()),
                IParameterSymbol { ContainingSymbol: IMethodSymbol { IsOverride: false } owner } parameter when !Contracted(owner)
                    => (parameter.Type, parameter.Locations.FirstOrDefault()),
                _ => (null, null),
            };
        return results.IsEmpty ? [] : [
            new Rule.Symbol([SymbolKind.Method, SymbolKind.Property, SymbolKind.Field, SymbolKind.Parameter], (symbol, analysis) => {
                if (Declared(symbol) is ({ } type, { } at) && Doubled(type))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_finInEffect, at, type.ToDisplayString(s_shown)));
            }),
            new Rule.Operation([OperationKind.VariableDeclarator, OperationKind.Invocation], (operation, analysis) => {
                if (operation switch {
                        IVariableDeclaratorOperation { Symbol.Type: var type } => type,
                        IInvocationOperation { Type: { } type } call when call.Arguments.Any(argument => argument.Value.Type is { } value && Result(value))
                            && Consumer(call) is not (IReturnOperation or IVariableInitializerOperation) => type,
                        _ => null,
                    } is { } doubled && Doubled(doubled))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_finInEffect, operation.Syntax.GetLocation(), doubled.ToDisplayString(s_shown)));
            }),
        ];
    }
}

public sealed class ReadThenSwapRule() : RuleSource(Descriptors.s_readThenSwap) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        Mutations mutations = host.Table(static held => new Mutations(held));
        INamedTypeSymbol? transactional = host.Type("T:LanguageExt.Ref`1");
        static bool Stable(ISymbol member)
            => member is IFieldSymbol { IsReadOnly: true }
            || (member is IPropertySymbol { IsReadOnly: true, GetMethod: { } getter } property && FixedDispatch(getter)
                && property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property)));
        static IEnumerable<IOperation> Assigning(IOperation write)
            => write switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } => [value],
                ICompoundAssignmentOperation assignment => [assignment.Target, assignment.Value],
                IAssignmentOperation { Value: var value } => [value],
                _ => [],
            };
        bool Transacted(IInvocationOperation call, IOperation receiver)
            => Same(receiver.Type, transactional)
            && Ancestor<IOperation>(call, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation)
                is IAnonymousFunctionOperation { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation transaction } } }
            && Among(transaction.TargetMethod, package.Transactions);
        bool Shared(IOperation? first, IOperation? second, Flow flow)
            => (first is null ? null : Stripped(first), second is null ? null : Stripped(second)) switch {
                (null, null) => true,
                (IMemberReferenceOperation left, IMemberReferenceOperation right) when Same(left.Member, right.Member) && Stable(left.Member)
                    => Shared(left.Instance, right.Instance, flow),
                (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: var left },
                    IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: var right }) => Same(left, right),
                ( { } left, { } right) when Variable(left) is not null && Variable(right) is not null && flow.Origins(left) is [var origin] && flow.Origins(right) is [var target]
                    => (origin, target) switch {
                        (IParameterReferenceOperation { Parameter.RefKind: RefKind.None } source, IParameterReferenceOperation sink) => Same(source.Parameter, sink.Parameter),
                        (ILocalReferenceOperation or IParameterReferenceOperation or IFlowCaptureReferenceOperation, _) => false,
                        _ => origin.Syntax.SyntaxTree == target.Syntax.SyntaxTree && origin.Syntax.Span == target.Syntax.Span,
                    },
                _ => false,
            };
        IEnumerable<(IOperation Value, bool Earlier)> Next((IOperation Value, bool Earlier) row, IInvocationOperation call, Flow flow)
            => row.Value switch {
                ILocalFunctionOperation => [],
                IAnonymousFunctionOperation function => [(function.Body, false)],
                ILocalReferenceOperation or IParameterReferenceOperation => flow.Definitions(row.Value)
                    .SelectMany(write => Assigning(write).Select(value => (value, row.Earlier || !call.Syntax.Span.Contains(write.Syntax.Span)))),
                var held => held.ChildOperations.Select(child => (child, row.Earlier)),
            };
        IOperation? Read(IInvocationOperation call, IOperation receiver, Flow flow)
            => Reached(
                    call.Arguments.Where(argument => argument.Value != receiver)
                        .Select(static argument => (argument.Value, Earlier: true)),
                    row => Next(row, call, flow))
                .Where(static row => row.Earlier)
                .Select(static row => row.Value)
                .FirstOrDefault(value => mutations.Observed(value) is { } cell && Shared(cell, receiver, flow));
        return package.Atoms.IsEmpty ? [] : [new Rule.Operation([OperationKind.Invocation], (operation, analysis) => {
            if (operation is IInvocationOperation call && mutations.Mutated(call) is { } receiver && !Transacted(call, receiver)
                && Read(call, receiver, host.Flow(call, analysis.GetControlFlowGraph())) is { } read)
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_readThenSwap, call.Syntax.GetLocation(), [read.Syntax.GetLocation()], receiver.Syntax, read.Syntax, call.TargetMethod.Name));
        })];
    }
}

public sealed class ThrownFailureInLiftRule() : RuleSource(Descriptors.s_thrownFailureInLift) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<ISymbol> succeeded = host.Members(
            "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Validation`2.IsSuccess");
        ImmutableArray<ISymbol> failed = host.Members(
            "P:LanguageExt.Fin`1.IsFail", "P:LanguageExt.Option`1.IsNone", "P:LanguageExt.Either`2.IsLeft", "P:LanguageExt.Validation`2.IsFail");
        INamedTypeSymbol? fallible = host.Type("T:LanguageExt.Traits.Fallible`2");
        bool Fallible(INamedTypeSymbol carrier)
            => carrier.AllInterfaces.Prepend(carrier)
                .Any(face => Same(face, package.Kind) && face.TypeArguments is [var trait, ..] && trait.AllInterfaces.Any(held => Same(held, fallible)));
        bool Throws(IInvocationOperation call, ITypeSymbol element)
            => (call.TargetMethod.AssociatedExtensionImplementation ?? call.TargetMethod) is var method && package.Unwrap(method)
                ? (method.ReducedFrom ?? method).OriginalDefinition.ReturnType.NullableAnnotation is not NullableAnnotation.Annotated
                : SymbolEqualityComparer.Default.Equals(call.Type, element)
                    && call.Arguments.Any(static argument => Lambda(argument.Value) is { } handler && Sole(handler.Body) is IThrowOperation);
        ITypeSymbol? Carried(IInvocationOperation call, INamedTypeSymbol carrier, CancellationToken token)
            => Returning(call, token) is { } returned && (package.Result(returned) || package.Effect(returned))
            && (Same(carrier, package.Option) || !Same(returned, package.Option))
                ? returned
                : Ancestor<IAnonymousFunctionOperation>(call, static _ => true) is { } thunk && Sole(thunk.Body) == call
                    && Consumer(thunk) is IDelegateCreationOperation creation
                    && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var consumer }, Parameter.Ordinal: var ordinal }
                    && consumer.ContainingType.GetMembers(consumer.Name).OfType<IMethodSymbol>().Any(sibling => sibling.Parameters.Length == consumer.Parameters.Length
                        && sibling.Parameters[ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var taken, ReturnType: var accepted } }
                        && taken.Length == thunk.Symbol.Parameters.Length && Same(accepted, carrier))
                    ? carrier
                    : call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token) is IMethodSymbol {
                        IsStatic: false, MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsOverride: false } property,
                    } && !Contracted(property)
                        ? carrier.ConstructedFrom.Construct([.. carrier.TypeArguments.Take(carrier.TypeArguments.Length - 1), property.Type])
                        : null;
        bool Proven(IInvocationOperation call, IOperation held, OperationAnalysisContext analysis)
            => Variable(Stripped(held)) is { } read && !References(call, read).Any(Written)
            && host.Flow(call, analysis.GetControlFlowGraph()).Guarded(call, (condition, holds) =>
                Stripped(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var outcome }
                && Same(Variable(Stripped(tested)), read) && Among(outcome, holds ? succeeded : failed));
        return fallible is null ? [] : [new Rule.Operation([OperationKind.Invocation], (operation, analysis) => {
            if (operation is IInvocationOperation call && Receiver(call) is { Type: INamedTypeSymbol { TypeArguments: [.., var element] } carrier } held
                && Throws(call, element) && Fallible(carrier) && Carried(call, carrier, analysis.CancellationToken) is { } carried && !Proven(call, held, analysis))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_thrownFailureInLift, call.Syntax.GetLocation(), call.Syntax, carried.ToDisplayString(s_shown), held.Syntax));
        })];
    }
}

public sealed class TriedDisposeRule() : RuleSource(Descriptors.s_triedDispose) {
    internal override IEnumerable<Rule> Rules(Host host) {
        ImmutableArray<IMethodSymbol> lifts = Members(host.Type("T:LanguageExt.Try"), "lift");
        ImmutableArray<IMethodSymbol> runs = Members(host.Type("T:LanguageExt.TryExtensions"), "Run");
        ImmutableArray<IMethodSymbol> releases = [
            .. Members(host.Type(typeof(IDisposable)), nameof(IDisposable.Dispose)),
            .. Members(host.Type("T:System.IAsyncDisposable"), "DisposeAsync"),
        ];
        IOperation? Released(IOperation value)
            => Stripped(value) switch {
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method, Instance: { } instance } }
                    when releases.Any(release => Implements(method, release)) => instance,
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation function }
                    when function.Body.Descendants().Where(static step => step is IInvocationOperation or IObjectCreationOperation).ToImmutableArray()
                        is [IInvocationOperation { Instance: { } released } called]
                    && releases.Any(release => Implements(called.TargetMethod, release)) => released,
                _ => null,
            };
        return lifts.IsEmpty || runs.IsEmpty ? [] : [new Rule.Call([.. runs], (found, analysis) => {
            if (found is IInvocationOperation run && Receiver(run) is { } tried && Stripped(tried) is IInvocationOperation { Arguments: [var argument] } lift
                && Among(lift.TargetMethod, lifts) && Released(argument.Value) is { } released)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_triedDispose, run.Syntax.GetLocation(), run.Syntax, released.Syntax));
        })];
    }
}

public sealed class SkippedFinalizerRule() : RuleSource(Descriptors.s_skippedFinalizer) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<IMethodSymbol> failed = Members(package.IOModule, "fail");
        ImmutableArray<IMethodSymbol> forwarded = Members(package.IO, "Finally", "Bind", "BindAsync", "Map", "Select", "SelectMany", "Post", "Bracket", "BracketFail", "Local");
        ImmutableArray<IMethodSymbol> evaluated = [
            .. Members(package.IOModule, "lift").Where(method => method.Parameters is [{ Type: var type }] && (Same(type, package.Fin) || Same(type, package.Either))),
        ];
        ImmutableArray<IMethodSymbol> rejected = [
            .. Members(LanguageExtTypes.Module(package.Fin), "Fail"),
            .. Members(LanguageExtTypes.Module(package.Either), "Left"),
            .. Members(package.Prelude, "Left").Where(method => Same(method.ReturnType, package.Either)),
        ];
        ImmutableArray<INamedTypeSymbol> cases = [.. package.Fin?.GetTypeMembers("Fail") ?? [], .. package.Either?.GetTypeMembers("Left") ?? []];
        IOperation? Moved(IOperation held) => held is IInvocationOperation call && Among(call.TargetMethod, forwarded) ? Receiver(call) : package.Narrowed(held);
        bool Rejected(IOperation origin)
            => origin switch {
                IInvocationOperation call => Among(call.TargetMethod, rejected),
                IObjectCreationOperation creation => Among(creation.Type, cases),
                IConversionOperation { OperatorMethod: { ContainingType: var target, Parameters: [{ Type: var input }] } }
                    => Same(target, package.Fin) && Same(input, package.Error),
                _ => false,
            };
        bool Failed(IOperation origin, Flow flow)
            => origin is IInvocationOperation call
            && (Among(call.TargetMethod, failed) || (Among(call.TargetMethod, evaluated) && call.Arguments is [var argument] && flow.Origins(argument.Value).Any(Rejected)));
        return failed.IsEmpty ? [] : [new Rule.Call(package.Finalizers, (found, analysis) => {
            if (found is IInvocationOperation call && Receiver(call) is { } source && host.Flow(call, analysis.GetControlFlowGraph()) is var flow
                && flow.Origins(source, Moved).Any(origin => Failed(origin, flow)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_skippedFinalizer, Named(call)));
        })];
    }
}

public sealed class QuadraticTraversalRule() : RuleSource(Descriptors.s_quadraticTraversal) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        return package.IO is null ? [] : [new Rule.Call([.. package.Methods("TraverseM")], (found, analysis) => {
            if (found is IInvocationOperation call && Receiver(call) is { } items && Same(items.Type, package.Seq)
                && call.TargetMethod.TypeArguments.Any(type => Same(type, package.IOModule)))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_quadraticTraversal, Named(call), call.Syntax is InvocationExpressionSyntax { Expression: var called } ? called : call.Syntax));
        })];
    }
}

public sealed class EarlyRunRule() : RuleSource(Descriptors.s_earlyRun) {
    internal override IEnumerable<Rule> Rules(Host host) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        INamedTypeSymbol? token = host.Type(typeof(CancellationToken));
        bool Environed(IArgumentOperation argument)
            => argument is { ArgumentKind: not ArgumentKind.DefaultValue, Parameter.Type: var type } && (Same(type, package.EnvIO) || Same(type, token));
        IInvocationOperation? Consuming(IInvocationOperation run)
            => Ancestor<IOperation>(run, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is IAnonymousFunctionOperation function
            && Consumer(function) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation member }
            && (package.Effect(member.TargetMethod.ContainingType) || package.Effect(Receiver(member)?.Type))
                ? member
                : null;
        return [new Rule.Call(package.Runs, (found, analysis) => {
            if (found is IInvocationOperation run && !run.Arguments.Any(Environed) && Consuming(run) is { } member)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_earlyRun, run.Syntax.GetLocation(), run.Syntax, Label(member.TargetMethod)));
        })];
    }
}
