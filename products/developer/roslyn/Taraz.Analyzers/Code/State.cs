using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CapturedWriteRule() : RuleSource(Descriptors.s_capturedWrite) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Callbacks callbacks = host.Table(static held => new Callbacks(held));
        return [
            new Rule.Call(callbacks.Combinators, (found, analysis) => {
                if (found is IInvocationOperation call && !call.Arguments.Where(static argument => !argument.IsImplicit).Skip(2).Any()) callbacks.Report(call, analysis);
            }),
            new Rule.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod: var method } call
                    && Among(method, callbacks.Thinktecture.Switches(method.ContainingType))) callbacks.Report(call, analysis);
            }),
            new Rule.Syntax([SyntaxKind.QueryExpression], (node, analysis) => {
                foreach ((IInvocationOperation call, IRangeVariableSymbol range) in callbacks
                    .Ranged((QueryExpressionSyntax)node, analysis.SemanticModel, analysis.CancellationToken))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_capturedWrite, call.Syntax.GetLocation(), range.Name));
            }),
        ];
    }

    private static bool Calling(IMethodSymbol method) => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate);

    private static IEnumerable<IOperation> Functions(IOperation operation)
        => Chain(operation.Parent, static held => held.Parent).Where(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation);

    private static IOperation Anchor(IOperation operation, IOperation? scope)
        => Chain(operation, static held => held.Parent).TakeWhile(held
            => held != scope).LastOrDefault(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation)
            ?? operation;

    private static IMethodSymbol? Function(IOperation operation)
        => operation switch {
            IAnonymousFunctionOperation function => function.Symbol,
            ILocalFunctionOperation function => function.Symbol,
            _ => null,
        };

    private static ISymbol? Cell(IOperation operation)
        => Variable(operation) ?? operation switch {
            IFieldReferenceOperation reference => reference.Field,
            IPropertyReferenceOperation { Property: { ContainingType.IsAnonymousType: true } carried } => carried,
            _ => null,
        };

    private static IEnumerable<(IOperation Write, ISymbol Held, IOperation? Receiver)> Collected(IOperation write, IOperation receiver)
        => Chain(Stripped(receiver), static held => held is IConversionOperation { OperatorMethod: null } conversion ? conversion.Operand : null).Last() switch {
            IFieldReferenceOperation { Field: { IsReadOnly: true } field, Instance: null or IInstanceReferenceOperation } => [(write, field, null)],
            var held when Variable(held) is { } variable => [(write, variable, receiver)],
            _ => [],
        };

    // --- [TABLES]

    private sealed record Callbacks(Host Host) {
        private static readonly ImmutableArray<string> s_names = [
            "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold",
            "Match",
        ];

        private readonly Mutations _mutations = Host.Table(static held => new Mutations(held));

        private readonly LanguageExtTypes _package = Host.Table(static held => new LanguageExtTypes(held));

        private ImmutableArray<IMethodSymbol> Recoveries => field.IsDefault ? field = _package.Methods("Catch", "catch", "MapFail", "IfFail", "Finally") : field;

        internal Generated Thinktecture { get; } = Host.Table(static held => new Generated(held));

        internal ImmutableArray<ISymbol> Combinators { get; } = [
            .. Host.Table(static held => new LanguageExtTypes(held)).Methods(s_names)
                .Concat(Host.Members(
                    $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.SelectMany)}",
                    $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.ForEach)}",
                    $"O:{typeof(Array).FullName}.{nameof(Array.ForEach)}").OfType<IMethodSymbol>())
                .Where(Calling),
        ];

        internal IEnumerable<(IInvocationOperation Call, IRangeVariableSymbol Range)> Ranged(QueryExpressionSyntax query, SemanticModel model, CancellationToken token)
            => query.DescendantNodes(node => node == query || node is not QueryExpressionSyntax).OfType<InvocationExpressionSyntax>()
                .Select(invocation => model.GetOperation(invocation, token) is IInvocationOperation call && _mutations.Mutates(call.TargetMethod)
                    && !Functions(call).Any(function => query.Span.Contains(function.Syntax.Span) && !function.IsImplicit && !Suspended(function))
                    && Receiver(call) is { Syntax: var receiver } && model.GetSymbolInfo(receiver, token).Symbol is IRangeVariableSymbol range
                    && invocation.FirstAncestorOrSelf<QueryClauseSyntax>() is { } clause && query.DescendantNodes().OfType<IdentifierNameSyntax>()
                        .Any(name => name.SpanStart >= clause.Span.End && SymbolEqualityComparer.Default.Equals(model.GetSymbolInfo(name, token).Symbol, range)
                            && model.GetOperation(name, token) is { } use && ReadsValue(use) && !Rewritten(use))
                        ? (Call: call, Range: range)
                        : default((IInvocationOperation Call, IRangeVariableSymbol Range)?))
                .OfType<(IInvocationOperation Call, IRangeVariableSymbol Range)>();

        internal void Report(IInvocationOperation call, OperationAnalysisContext analysis) {
            foreach ((IOperation write, ISymbol held) in Passed(call, analysis))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_capturedWrite, write.Syntax.GetLocation(), held.Name));
        }

        private IEnumerable<(IOperation Write, ISymbol Held)> Passed(IInvocationOperation call, OperationAnalysisContext analysis)
            => (from argument in call.Arguments
                where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
                from callback in Bodies(argument, call, analysis)
                from written in Writes(callback).GroupBy(static row => row.Held, SymbolEqualityComparer.Default).Select(static rows => rows.First())
                where Read(written, callback, call, analysis) && !Journaled(written, call, analysis.CancellationToken) && !Stateful(written.Held, call, analysis.CancellationToken)
                    && !Membered(written.Held, callback, call, analysis)
                select (written.Write, written.Held))
                .GroupBy(static row => row.Held, SymbolEqualityComparer.Default).Select(static rows => rows.OrderBy(static row => row.Write.Syntax.SpanStart).First());

        private IEnumerable<IOperation> Bodies(IArgumentOperation argument, IInvocationOperation call, OperationAnalysisContext analysis)
            => (Stripped(argument.Value) is IDelegateCreationOperation { Target: var target }
                ? [target] : Host.Flow(argument, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(argument.Value))
                .SelectMany(origin => origin switch {
                    IAnonymousFunctionOperation => [origin],
                    IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } local }
                        => Root(call).Descendants().Where(held => held is ILocalFunctionOperation function && Same(function.Symbol, local)),
                    _ => [],
                });

        private IEnumerable<(IOperation Write, ISymbol Held, IOperation? Receiver)> Writes(IOperation callback)
            => from held in callback.Descendants()
               where Owner(held) == callback
               from write in Changed(held)
               where !Containers(write.Held).Any(scope => Same(scope, Function(callback)))
               select write;

        private IEnumerable<(IOperation Write, ISymbol Held, IOperation? Receiver)> Changed(IOperation held)
            => held switch {
                IInvocationOperation call when _mutations.Mutates(call.TargetMethod) && Receiver(call) is { } receiver => Collected(held, receiver),
                IArrayElementReferenceOperation { ArrayReference: var receiver } when Written(held) => Collected(held, receiver),
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property } when Written(held) && _mutations.Mutates(property) => Collected(held, receiver),
                IVariableDeclaratorOperation => [],
                _ => Assigned(held).Select(variable => (held, variable, (IOperation?)null)),
            };

        private bool ReadsValue(IOperation use) => Consumer(use) is not IInvocationOperation call || _mutations.Mutated(call) != use;

        private bool Read((IOperation Write, ISymbol Held, IOperation? Receiver) written, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => Root(call).DescendantsAndSelf().Any(held
                => !callback.Syntax.Span.Contains(held.Syntax.Span) && !Overwritten(held) && !Rewritten(held) && !Inside<INameOfOperation>(held)
                && (written.Receiver is null
                    ? Same(Cell(held), written.Held)
                    : Variable(held) is ILocalSymbol { Type.IsValueType: false } or IParameterSymbol { Type.IsValueType: false })
                && ReadsValue(held) && Follows(held, call, analysis) && (written.Receiver is not { } receiver || Aliased(receiver, held, analysis)));

        private bool Rewritten(IOperation? reference)
            => Chain(reference?.Parent, static held => held is IConversionOperation ? held.Parent : null).LastOrDefault() is IInvocationOperation call
                && _mutations.Mutates(call.TargetMethod) && Receiver(call) is { } receiver && Stripped(receiver) == reference;

        private bool Journaled((IOperation Write, ISymbol Held, IOperation? Receiver) written, IInvocationOperation call, CancellationToken token)
            => (written.Receiver is { } receiver ? Stripped(receiver).Type : written.Held is IFieldSymbol or IPropertySymbol ? Typed(written.Held) : null)
                is INamedTypeSymbol { OriginalDefinition: var cell } && Among(cell, _package.Atoms)
            && (Recovering(Root(call), written.Held)
                || (written.Held is IParameterSymbol { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary } method } parameter
                    && call.SemanticModel is { } model && Callers(method, model, token).Any(caller
                        => caller.Arguments.FirstOrDefault(argument => Same(argument.Parameter, parameter)) is { } given
                        && Cell(Stripped(given.Value)) is { } passed && Recovering(Root(caller), passed))));

        private bool Recovering(IOperation root, ISymbol cell) => root.Descendants().Any(held => Same(Cell(held), cell) && Recovers(held));

        private bool Recovers(IOperation read)
            => Chain(read.Parent, static held => held.Parent).OfType<IArgumentOperation>().Any(argument => argument.Parent is IInvocationOperation call
                && argument.Value != Receiver(call)
                && (Among(call.TargetMethod, Recoveries)
                    || (Among(call.TargetMethod, _package.Uses) && argument.Parameter?.Ordinal is 1)
                    || (Among(call.TargetMethod, Host.Releases) && call.Arguments is [.., var last] && last == argument)));

        private static bool Stateful(ISymbol held, IOperation call, CancellationToken token)
            => held is IFieldSymbol field && (field.DeclaredAccessibility is not Accessibility.Private
                || (call.SemanticModel is { } model && call.Syntax.FirstAncestorOrSelf<MemberDeclarationSyntax>() is { } writer
                    && field.ContainingType.DeclaringSyntaxReferences.Any(reference => reference.GetSyntax(token) is var declared
                        && (declared.SyntaxTree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(declared.SyntaxTree)) is var read
                        && declared.DescendantNodes().OfType<IdentifierNameSyntax>().Any(name => string.Equals(name.Identifier.ValueText, field.Name, StringComparison.Ordinal)
                            && !(name.SyntaxTree == writer.SyntaxTree && writer.Span.Contains(name.Span))
                            && Same(read.GetSymbolInfo(name, token).Symbol, field)))));

        private bool Membered(ISymbol held, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => held is ILocalSymbol { Type: INamedTypeSymbol { OriginalDefinition: var cell } } && Among(cell, _package.Atoms)
            && Root(call).Descendants().OfType<IReturnOperation>().Any(exit => Parts(exit.ReturnedValue).Select(part => Reach(part, analysis)).ToImmutableArray() is var reaches
                && reaches.Any(reach => Covers(reach, callback))
                && Root(call).Descendants().Any(read => Same(Cell(read), held) && !callback.Syntax.Span.Contains(read.Syntax.Span)
                    && reaches.Any(reach => Covers(reach, read) && !Covers(reach, callback))));

        private ImmutableArray<SyntaxNode> Reach(IOperation part, OperationAnalysisContext analysis)
            => [.. Reached([part], held => held.DescendantsAndSelf().OfType<ILocalReferenceOperation>()
                    .SelectMany(local => Host.Flow(local, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(local)))
                .Select(static held => held.Syntax)];

        private static IEnumerable<IOperation> Parts(IOperation? returned)
            => (returned is null ? null : Stripped(returned)) switch {
                IObjectCreationOperation made => [.. made.Arguments.Select(static argument => argument.Value), .. Assignments(made.Initializer?.Initializers ?? [])],
                IWithOperation copied => Assignments(copied.Initializer.Initializers),
                IAnonymousObjectCreationOperation made => Assignments(made.Initializers),
                _ => [],
            };

        private static IEnumerable<IOperation> Assignments(ImmutableArray<IOperation> initializers)
            => initializers.Select(static member => member is IAssignmentOperation { Value: var value } ? value : member);

        private static bool Covers(ImmutableArray<SyntaxNode> reach, IOperation held)
            => reach.Any(node => node.SyntaxTree == held.Syntax.SyntaxTree && node.Span.Contains(held.Syntax.Span));

        private static IEnumerable<IInvocationOperation> Callers(IMethodSymbol method, SemanticModel model, CancellationToken token)
            => (from reference in method.ContainingType.DeclaringSyntaxReferences
                from node in reference.GetSyntax(token).DescendantNodes().OfType<InvocationExpressionSyntax>()
                where string.Equals(
                    (node.Expression switch { MemberAccessExpressionSyntax access => access.Name, var named => named as SimpleNameSyntax })?.Identifier.ValueText,
                    method.Name,
                    StringComparison.Ordinal)
                select (node.SyntaxTree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(node.SyntaxTree)).GetOperation(node, token))
                .OfType<IInvocationOperation>()
                .Where(found => Same(found.TargetMethod, method));

        private bool Aliased(IOperation receiver, IOperation read, OperationAnalysisContext analysis) => Origins(receiver, analysis).Overlaps(Origins(read, analysis));

        private ImmutableHashSet<object> Origins(IOperation value, OperationAnalysisContext analysis)
            => [.. Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value).Append(value).Select(static origin
                => Variable(Stripped(origin)) ?? (object)origin.Syntax)];

        private bool Follows(IOperation read, IOperation call, OperationAnalysisContext analysis)
            => Functions(call).FirstOrDefault(function => Functions(read).Contains(function)) is var scope
            && Anchor(call, scope) is var start && Anchor(read, scope) is var end
            && Host.Flow(end, analysis.GetControlFlowGraph(), analysis.CancellationToken).Before(end, held => held.Syntax == start.Syntax
                || (start is ILocalFunctionOperation { Symbol: var local } && Target(held) is { } target && Same(target, local))).Nearest is { IsEmpty: false };

        private IOperation? Owner(IOperation operation) => Functions(operation).FirstOrDefault(function => !Suspended(function));

        private bool Suspended(IOperation function)
            => Chain(function.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IDelegateCreationOperation or IConversionOperation))
                is IArgumentOperation { Parent: IInvocationOperation call }
            && _mutations.Suspended(call);
    }
}

public sealed class MutableStateRule() : RuleSource(Descriptors.s_mutableState) {
    private const string Built = "`init`, `readonly`, or `required` `{ get; init; }`, and implement a host interface setter explicitly";

    private const string StaticStorage = "`static readonly` immutable values, return next state from each operation, or share an `Atom` its owner creates once";

    private const string Collection = "an `init` accessor and expose an immutable collection";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Collections collections = host.Table(static held => new Collections(held));
        return [
            new Rule.Symbol([SymbolKind.Property, SymbolKind.Field, SymbolKind.Event, SymbolKind.NamedType], (symbol, analysis) => {
                if (Sourced(symbol) && Changed(symbol, collections, analysis.CancellationToken) is (var holder, var scope, var remedy))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mutableState, symbol.Locations.FirstOrDefault(), holder, scope, remedy));
            }),
        ];
    }

    private static (string Holder, string Scope, string Remedy)? Changed(ISymbol member, Collections collections, CancellationToken token)
        => member switch {
            IFieldSymbol { IsStatic: true, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false } field when !Exposed(field) => (field.Name, "static", StaticStorage),
            IEventSymbol { IsStatic: true, AddMethod.IsImplicitlyDeclared: true } notification => (notification.Name, "static", StaticStorage),
            IPropertySymbol { IsStatic: true, IsAbstract: false, SetMethod.IsInitOnly: false } property => (property.Name, "static", StaticStorage),
            IPropertySymbol {
                IsStatic: false, IsOverride: false, IsImplicitlyDeclared: false,
                ExplicitInterfaceImplementations.IsEmpty: true, SetMethod: { IsInitOnly: false } setter, ContainingType: var type,
            } property when Owner(type) && !Hidden(setter, type)
                => (type.Name, "instance", Exposed(property) && collections.Mutable(property.Type) ? Collection : Built),
            IFieldSymbol { IsStatic: false, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false, ContainingType: var type } field
                when Owner(type) && !Exposed(field)
                && (field.IsRequired
                    ? field.DeclaringSyntaxReferences.All(held => held.GetSyntax(token) is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1 } })
                    : type.IsRecord || field.DeclaredAccessibility is not Accessibility.Private) => (type.Name, "instance", Built),
            INamedTypeSymbol { IsRecord: true, IsValueType: true, IsReadOnly: false } record
                when record.InstanceConstructors.Any(constructor => !constructor.Parameters.IsEmpty
                    && constructor.DeclaringSyntaxReferences.Any(held => held.GetSyntax(token) is RecordDeclarationSyntax))
                => (record.Name, "instance", Built),
            _ => null,
        };

    private static bool Owner(INamedTypeSymbol type) => type is { TypeKind: TypeKind.Class or TypeKind.Struct, IsRefLikeType: false };

    private static bool Hidden(IMethodSymbol setter, INamedTypeSymbol type)
        => (setter.DeclaredAccessibility, type) switch {
            (Accessibility.Private, { TypeKind: TypeKind.Class }) => true,
            (Accessibility.Internal, { TypeKind: TypeKind.Class, BaseType.SpecialType: not SpecialType.System_Object }) => true,
            (Accessibility.Internal, { TypeKind: TypeKind.Class, Interfaces.IsEmpty: false }) => true,
            _ => false,
        };
    private sealed class Collections(Host host) {
        private readonly ImmutableArray<INamedTypeSymbol> _collections = [
            .. new[] { typeof(System.Collections.ICollection), typeof(ICollection<>) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];
        private readonly ImmutableArray<INamedTypeSymbol> _immutable = [
            .. new[] { typeof(IImmutableList<>), typeof(IImmutableSet<>), typeof(IImmutableQueue<>), typeof(IImmutableStack<>), typeof(IImmutableDictionary<,>) }
                .Select(host.Type).OfType<INamedTypeSymbol>(),
        ];

        internal bool Mutable(ITypeSymbol type)
            => (type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } ? held : type) is var stored
            && (Among(stored, _collections) || stored.AllInterfaces.Any(face => Among(face, _collections)))
            && !Among(stored, _immutable) && !stored.AllInterfaces.Any(face => Among(face, _immutable));
    }
}

public sealed class SelfNestingStateRule() : RuleSource(Descriptors.s_selfNestingState) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<IMethodSymbol> equalities = [
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. Members(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
        ];
        return [
            new Rule.Operation([OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (creation, analysis) => {
                if (Consumer(creation) is { } consumer && (consumer switch {
                        IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declared } => declared.Symbol,
                        ISimpleAssignmentOperation assignment => Holder(assignment.Target),
                        _ => null,
                    }) is { } next
                    && Chain(consumer.Parent, static held => held.Parent).TakeWhile(held => Extent(held) == Extent(creation))
                        .OfType<ILoopOperation>().FirstOrDefault() is { LoopKind: not LoopKind.ForEach } loop
                    && Feedback(loop, creation, next, equalities) is { } state)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_selfNestingState, creation.Syntax.GetLocation(), state.Name));
            }),
        ];
    }

    private static ISymbol? Feedback(ILoopOperation loop, IOperation creation, ISymbol next, ImmutableArray<IMethodSymbol> equalities) {
        ImmutableArray<IOperation> steps = [.. loop.Descendants().Where(held => Extent(held) == Extent(loop))];
        bool Compared(ISymbol previous)
            => steps.Any(held => held switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary
                    => Pair(binary.LeftOperand, binary.RightOperand, previous),
                IInvocationOperation call when Fulfills(call.TargetMethod, member => Among(member, equalities))
                    => call.Arguments.Select(static argument => (IOperation?)argument.Value).Prepend(call.Instance).OfType<IOperation>().ToImmutableArray()
                        is [var left, var right] && Pair(left, right, previous),
                _ => false,
            });
        bool Pair(IOperation left, IOperation right, ISymbol previous)
            => (Same(Holder(left), next) && Same(Holder(right), previous)) || (Same(Holder(right), next) && Same(Holder(left), previous));
        IEnumerable<ISymbol> Wrapped()
            => creation.ChildOperations.OfType<IArgumentOperation>().SelectMany(static argument =>
                Stripped(argument.Value) is ICollectionExpressionOperation collection ? collection.Elements : [argument.Value])
                .Select(Holder).OfType<ISymbol>();
        IEnumerable<ISymbol> snapshots = (
            from step in steps
            where step.Syntax.Span.End <= creation.Syntax.SpanStart
            select step switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } declared when Same(Holder(value), next) => declared.Symbol,
                ISimpleAssignmentOperation write when Same(Holder(write.Value), next) => Holder(write.Target),
                _ => null,
            }).OfType<ISymbol>();
        return Wrapped().FirstOrDefault(previous => Same(previous, next)
            ? snapshots.Any(Compared)
            : Compared(previous) && (snapshots.Any(saved => Same(saved, previous))
                || steps.OfType<ISimpleAssignmentOperation>().Any(write => Same(Holder(write.Target), previous) && Same(Holder(write.Value), next))));
    }
}

public sealed class StoredCollectionViewRule() : RuleSource(Descriptors.s_storedCollectionView) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Views views = host.Table(static held => new Views(held));
        ConcurrentDictionary<IParameterSymbol, bool> captured = new(SymbolEqualityComparer.Default);
        return [
            new Rule.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.SimpleAssignment], (operation, analysis) => {
                if (views.Stored(operation, analysis.ContainingSymbol) is ({ } stored, { } held)
                    && (held is not IParameterSymbol parameter || (parameter.ContainingType.IsRecord
                        ? !string.Equals(parameter.Name, stored.Name, StringComparison.Ordinal)
                        : captured.GetOrAdd(parameter, input => Kept(input, host.Compilation, analysis.CancellationToken)))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_storedCollectionView, operation.Syntax.GetLocation(), stored.Name, held.Name));
            }),
        ];
    }

    private static ISymbol? Captured(IOperation value, INamedTypeSymbol owner)
        => Stripped(value) switch {
            IMemberReferenceOperation { Member: IFieldSymbol or IPropertySymbol, Member.IsStatic: false, Instance: null or IInstanceReferenceOperation } reference
                when Same(reference.Member.ContainingType, owner) => reference.Member,
            IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } constructor } parameter }
                when Same(constructor.ContainingType, owner)
                && constructor.DeclaringSyntaxReferences.Any(held
                    => owner.DeclaringSyntaxReferences.Any(type => type.SyntaxTree == held.SyntaxTree && type.Span == held.Span)) => parameter,
            _ => null,
        };

    private static bool Kept(IParameterSymbol parameter, Compilation compilation, CancellationToken token)
        => (from declaration in parameter.ContainingType.DeclaringSyntaxReferences
            let model = compilation.GetSemanticModel(declaration.SyntaxTree)
            from type in declaration.GetSyntax(token) is TypeDeclarationSyntax source ? [source] : Enumerable.Empty<TypeDeclarationSyntax>()
            from member in type.Members
            from name in member.DescendantNodes(static node =>
                node is not EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or VariableDeclaratorSyntax { Parent.Parent: BaseFieldDeclarationSyntax } })
                .OfType<IdentifierNameSyntax>()
            where string.Equals(name.Identifier.ValueText, parameter.Name, StringComparison.Ordinal)
            select model.GetSymbolInfo(name, token).Symbol).Any(symbol => Same(symbol, parameter));

    private sealed class Views(Host host) {
        private static readonly ImmutableArray<string> s_copies = ["ToArray", "AsMemory", "AsSpan", "ToImmutableArray", "ToList", "ToSeq", "ToArr", "ToLst", "Strict"];

        private readonly ImmutableArray<INamedTypeSymbol> _memories = [.. host.Members("T:System.Memory`1", "T:System.ReadOnlyMemory`1").OfType<INamedTypeSymbol>()];

        private readonly ImmutableArray<IMethodSymbol> _copies = [
            .. new[] {
                typeof(Enumerable), typeof(ImmutableArray), typeof(ImmutableArray<>), typeof(ImmutableArray<>.Builder), typeof(List<>), typeof(Queue<>), typeof(Stack<>),
                typeof(ConcurrentBag<>), typeof(ConcurrentQueue<>), typeof(ConcurrentStack<>), typeof(BlockingCollection<>), typeof(ArraySegment<>),
            }.Select(host.Type)
                .Concat(host.Members(
                    "T:System.MemoryExtensions", "T:System.Runtime.InteropServices.CollectionsMarshal", "T:System.Span`1", "T:System.ReadOnlySpan`1", "T:System.Memory`1",
                    "T:System.ReadOnlyMemory`1").OfType<INamedTypeSymbol>())
                .SelectMany(static owner => Members(owner, s_copies)),
            .. host.Table(static held => new LanguageExtTypes(held)).Methods(s_copies),
        ];

        internal (ISymbol? Stored, ISymbol? Held) Stored(IOperation operation, ISymbol container)
            => operation switch {
                IFieldInitializerOperation { InitializedFields: [{ IsStatic: false, IsConst: false, ContainingType: var owner } field], Value: var value }
                    => (field, Copied(value, owner)),
                IPropertyInitializerOperation { InitializedProperties: [{ IsStatic: false, ContainingType: var owner } property], Value: var value }
                    => (property, Copied(value, owner)),
                ISimpleAssignmentOperation { Target: var target, Value: var value }
                    when container is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner }
                        && Captured(target, owner) is (IFieldSymbol or IPropertySymbol) and var stored
                    => (stored, Copied(value, owner)),
                _ => (null, null),
            };

        private ISymbol? Copied(IOperation value, INamedTypeSymbol owner)
            => Stripped(value) switch {
                IInvocationOperation call when Among(call.TargetMethod, _copies) && Receiver(call) is { } receiver => Captured(receiver, owner) ?? Copied(receiver, owner),
                ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var spread }] } => Captured(spread, owner),
                IObjectCreationOperation { Type: { } created } memory when Among(created, _memories)
                    && memory.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var source }
                    => Captured(source, owner) ?? Copied(source, owner),
                _ => null,
            };
    }
}

public sealed class RetriedEffectRule() : RuleSource(Descriptors.s_retriedEffect) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Effects effects = host.Table(static held => new Effects(held));
        return [new Rule.Assembly(() => new Retries(effects))];
    }

    private static bool Owned(ISymbol variable, ISymbol body, ISymbol root)
        => variable is ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol && Containers(variable).Skip(1).Any(scope => Same(scope, body) || Same(scope, root));

    private static bool Retained(IOperation origin) => origin is IFieldReferenceOperation or IPropertyReferenceOperation;

    // --- [MODELS]

    private readonly record struct Effect(SyntaxReference Site, ImmutableArray<ISymbol> Variables, bool Unless) {
        internal static Effect Always(IOperation found) => new(found.Syntax.GetReference(), [], Unless: true);

        internal bool Leaves(ISymbol body, ISymbol root)
            => Unless ? !Variables.Any(variable => Owned(variable, body, root)) : Variables.Any(variable => !Owned(variable, body, root));
    }

    // --- [TABLES]

    private sealed record Effects(Host Host) {
        private readonly Runtime _runtime = Host.Table(static held => new Runtime(held));
        private readonly INamedTypeSymbol? _unit = Host.Table(static held => new LanguageExtTypes(held)).Unit;

        internal Mutations Mutations { get; } = Host.Table(static held => new Mutations(held));

        internal IEnumerable<(IArgumentOperation Argument, ISymbol Called)> Retried(IOperation found)
            => Target(found) is { } called
                ? (found is IInvocationOperation call && Mutations.Transition(call) is not null
                        ? call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                        : [])
                    .Concat(Mutations.Factories(found)).Distinct().Select(argument => (argument, called))
                : [];

        internal IEnumerable<IOperation> Eager(IArgumentOperation argument)
            => argument is { Parent: IInvocationOperation { TargetMethod: var method } }
            && (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type)
                || method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate))
                ? Evaluated(argument.Value).Where(Creates)
                : [];

        internal Effect? Classified(IOperation found, OperationAnalysisContext analysis)
            => found switch {
                _ when Creates(found) && Consumer(found) is not (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsUsing: true } }
                    or IUsingOperation) => Effect.Always(found),
                IInvocationOperation { TargetMethod: { ReturnsByRef: false, ReturnsByRefReadonly: false } } call
                    when call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out).ToImmutableArray() is { IsEmpty: false } passed
                    => Kept(found, passed.Select(static argument => argument.Value)),
                IExpressionStatementOperation { Operation: IInvocationOperation call } => (call.TargetMethod.IsExtensionMethod ? Receiver(call) : call.Instance) switch {
                    { } receiver => Outside(found, receiver, analysis),
                    null when Followed(call.TargetMethod) => null,
                    null => new Effect(found.Syntax.GetReference(), [
                        .. call.Arguments.Where(static argument => argument.Parameter is { RefKind: RefKind.Ref or RefKind.Out } or { Type.TypeKind: TypeKind.Array })
                            .Select(argument => Inner(argument.Value, analysis)).OfType<ISymbol>(),
                    ], Unless: true),
                },
                IExpressionStatementOperation { Operation: IAssignmentOperation { Target: var target } } => Kept(found, [target]),
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { Target: var target } } => Kept(found, [target]),
                IAssignmentOperation {
                    Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation), Target: var target,
                } => Kept(found, [target]),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var declared }
                    when Stripped(value) is IInvocationOperation or IAwaitOperation && (declared.Name is "_" || Same(declared.Type, _unit)) => Effect.Always(found),
                _ => null,
            };

        private static Effect Kept(IOperation found, IEnumerable<IOperation> targets)
            => targets.SelectMany(Targets).ToImmutableArray() is var held && held.Contains(null)
                ? Effect.Always(found)
                : new Effect(found.Syntax.GetReference(), [.. held.OfType<ISymbol>()], Unless: false);

        private static IEnumerable<ISymbol?> Targets(IOperation target)
            => Stripped(target) switch {
                IDeclarationExpressionOperation { Expression: var declared } => Targets(declared),
                ITupleOperation { Elements: var elements } => elements.SelectMany(Targets),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => [],
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    when Extent(member) is IConstructorBodyOperation
                        or IMethodBodyOperation { Syntax: AccessorDeclarationSyntax { RawKind: (int)SyntaxKind.InitAccessorDeclaration } } => [],
                var held => [Variable(held)],
            };

        private Effect Outside(IOperation found, IOperation receiver, OperationAnalysisContext analysis)
            => Variable(Stripped(receiver)) is { } variable && Origins(Stripped(receiver), analysis) is var origins && !origins.Any(Retained)
                ? new Effect(found.Syntax.GetReference(), [variable, .. origins.Select(Variable).OfType<ISymbol>()], Unless: false)
                : Effect.Always(found);

        private ISymbol? Inner(IOperation value, OperationAnalysisContext analysis)
            => Stripped(value) switch {
                IDeclarationExpressionOperation { Expression: var declared } => Variable(declared),
                var held when Variable(held) is { } variable && !Origins(held, analysis).Any(Retained) => variable,
                _ => null,
            };

        private ImmutableArray<IOperation> Origins(IOperation value, OperationAnalysisContext analysis)
            => value is ILocalReferenceOperation ? Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value) : [];

        private bool Creates(IOperation found)
            => found switch {
                IObjectCreationOperation { Type: var type } => _runtime.Releasing(type),
                IInvocationOperation { TargetMethod: var method } => _runtime.Releasing(method.ReturnType)
                    || (_runtime.Imported(method) && method.ReturnType.SpecialType is SpecialType.System_IntPtr),
                _ => false,
            };

        private static bool Followed(IMethodSymbol method)
            => method.IsStatic && Sourced(method) && !method.IsExtern && method is not { IsPartialDefinition: true, PartialImplementationPart: null };

        private static IEnumerable<IOperation> Evaluated(IOperation value)
            => value.ChildOperations.Where(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).SelectMany(Evaluated).Prepend(value);
    }

    // --- [SERVICES]

    private sealed record Retries(Effects Effects) : Ledger {
        private static readonly ImmutableArray<OperationKind> s_kinds = [
            .. CallGraph.s_kinds, OperationKind.ExpressionStatement, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment,
            OperationKind.DeconstructionAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.VariableDeclarator,
        ];

        private readonly CallGraph _graph = new(Effects.Host);
        private readonly ConcurrentDictionary<ISymbol, ConcurrentQueue<Effect>> _effects = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentQueue<(Location Site, string Called, ImmutableArray<IMethodSymbol> Roots)> _retried = new();
        private readonly ConcurrentQueue<(Location Site, string Called, SyntaxReference Effect)> _eager = new();

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            ImmutableArray<(IArgumentOperation Argument, ISymbol Called)> retried = [.. Effects.Retried(found)];
            if (CallGraph.s_kinds.Contains(found.Kind)) _graph.See(found, analysis);

            if (Effects.Classified(found, analysis) is { } effect) Queued(CallGraph.Caller(found, analysis)).Enqueue(effect);

            foreach ((IArgumentOperation argument, ISymbol called) in retried.Where(static row => row.Argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                _retried.Enqueue((argument.Syntax.GetLocation(), Label(called), [.. _graph.Targets(argument.Value, analysis)]));

            foreach ((IArgumentOperation argument, IOperation made, ISymbol called) in
                from row in retried
                where row.Argument.Parameter?.Type.TypeKind is not TypeKind.Delegate
                from made in Effects.Eager(row.Argument).Take(1)
                select (row.Argument, made, row.Called))
                _eager.Enqueue((argument.Syntax.GetLocation(), Label(called), made.Syntax.GetReference()));
        }

        internal override void Close(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in Findings(end.CancellationToken)) end.ReportDiagnostic(finding);
        }

        private IEnumerable<Diagnostic> Findings(CancellationToken token)
            => _eager.Select(row => Diagnostic.Create(Descriptors.s_retriedEffect, row.Site, row.Called, row.Effect.GetSyntax(token)))
                .Concat(
                    from row in _retried
                    from site in row.Roots.Select(CallGraph.Node).SelectMany(Repeated).Take(1)
                    select Diagnostic.Create(Descriptors.s_retriedEffect, row.Site, row.Called, site.GetSyntax(token)));

        private IEnumerable<SyntaxReference> Repeated(ISymbol root)
            => Queued(root).Where(effect => effect.Leaves(root, root)).Select(static effect => effect.Site).OrderBy(static site => site.Span.Start)
                .Concat(_graph.Reached([root], Sourced, Effects.Mutations.Defers)
                    .Where(row => row.Bodies.Any(body => Queued(body).Any(effect => effect.Leaves(body, root)))).Select(static row => row.Site));

        private ConcurrentQueue<Effect> Queued(ISymbol body) => _effects.GetOrAdd(body, static _ => new());
    }
}

public sealed class TeardownConstructionRule() : RuleSource(Descriptors.s_teardownConstruction) {
    private const string Test = "test `IsValueCreated` first";

    private const string Keep = "keep the value in a field the release can test";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Releases releases = host.Table(static held => new Releases(held));
        return [
            new Rule.Type(scope => {
                Teardown teardown = new(host, releases);
                scope.RegisterOperationAction(teardown.Read, OperationKind.PropertyReference);
                scope.RegisterSymbolEndAction(teardown.Close);
            }),
        ];
    }

    private static ISymbol? Present(IOperation condition, bool outcome)
        => Stripped(condition) switch {
            IIsPatternOperation { Value: var value, Pattern: var pattern } when outcome && !Admits(pattern) => Holder(value),
            IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value: var constant } } when !outcome && Absent(constant) => Holder(value),
            IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), LeftOperand: var left, RightOperand: var right }
                when outcome == (kind is BinaryOperatorKind.NotEquals) && (Absent(left) || Absent(right)) => Holder(Absent(right) ? left : right),
            _ => null,
        };

    private static bool Admits(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value: var constant } => Absent(constant),
            INegatedPatternOperation { Pattern: var negated } => !Admits(negated),
            IDeclarationPatternOperation { MatchesNull: var matches } => matches,
            ITypePatternOperation or IRecursivePatternOperation => false,
            _ => true,
        };

    private static bool Absent(IOperation value) => Null(Stripped(value));

    // --- [TABLES]

    private sealed record Releases(Host Host) {
        private readonly Runtime _runtime = Host.Table(static held => new Runtime(held));
        private readonly LanguageExtTypes _package = Host.Table(static held => new LanguageExtTypes(held));

        internal ImmutableArray<ISymbol> Created { get; } = Host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.Value)}");

        internal ImmutableArray<ISymbol> Tests { get; } = Host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.IsValueCreated)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.IsValueCreated)}");

        internal string? Release(IOperation read, ISymbol container)
            => container is IMethodSymbol { MethodKind: MethodKind.Destructor }
                or IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
                || (container is IMethodSymbol method && Fulfills(method, held => Among(held, _runtime.Releases)))
                ? Label(container)
                : Chain(read.Parent, static held => held.Parent).OfType<IArgumentOperation>()
                    .FirstOrDefault(argument => argument is { Parameter: { Ordinal: 1, Type.TypeKind: TypeKind.Delegate }, Parent: IInvocationOperation call }
                        && Among(call.TargetMethod, _package.Uses))
                    ?.Parent is IInvocationOperation use
                    ? Label(use.TargetMethod)
                    : null;
    }

    // --- [SERVICES]

    private sealed class Teardown(Host host, Releases releases) {
        private readonly ConcurrentDictionary<IPropertySymbol, ImmutableArray<IFieldSymbol>> _storage = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentQueue<(IPropertySymbol Property, Location Site, string Read, string Release, ImmutableArray<ISymbol> Tested)> _reads = new();

        internal void Read(OperationAnalysisContext analysis) {
            if (analysis.Operation is IPropertyReferenceOperation read && !Written(read) && releases.Release(read, analysis.ContainingSymbol) is { } release)
                Released(read, release, analysis);
        }

        internal void Close(SymbolAnalysisContext end) {
            foreach (Diagnostic finding in
                from read in _reads
                from field in _storage.GetOrAdd(read.Property, property => [.. Stored(property, end)])
                where !read.Tested.Any(tested => Same(tested, field))
                select Diagnostic.Create(
                    Descriptors.s_teardownConstruction, read.Site, read.Read, read.Release, field.IsImplicitlyDeclared ? Keep : $"release `{field.Name}` where it is set"))
                end.ReportDiagnostic(finding);
        }

        private void Released(IPropertyReferenceOperation read, string release, OperationAnalysisContext analysis) {
            if (Among(read.Property, releases.Created) && !Guarded(read, analysis, (condition, outcome) => outcome
                && Stripped(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var property } && Among(property, releases.Tests)
                && read.Instance is { } instance && Same(Holder(tested), Holder(instance))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_teardownConstruction, read.Syntax.GetLocation(), read.Syntax, release, Test));
            else if (Sourced(read.Property))
                _reads.Enqueue((read.Property, read.Syntax.GetLocation(), read.Syntax.ToString(), release, Tested(read, analysis)));
        }

        private ImmutableArray<ISymbol> Tested(IOperation read, OperationAnalysisContext analysis)
            => [
                .. Root(read).DescendantsAndSelf().Select(static held => Present(held, outcome: true) ?? Present(held, outcome: false)).OfType<IFieldSymbol>()
                    .Distinct<ISymbol>(SymbolEqualityComparer.Default)
                    .Where(field => Guarded(read, analysis, (condition, outcome) => Same(Present(condition, outcome), field))),
            ];

        private bool Guarded(IOperation read, OperationAnalysisContext analysis, Func<IOperation, bool, bool> proves)
            => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Guarded(read, proves);

        private static IEnumerable<IFieldSymbol> Stored(IPropertySymbol property, SymbolAnalysisContext end)
            => (property.GetMethod?.DeclaringSyntaxReferences ?? [])
                .Select(declared => declared.GetSyntax(end.CancellationToken))
                .Select(getter => end.Compilation.GetSemanticModel(getter.SyntaxTree).GetOperation(getter, end.CancellationToken))
                .Select(static root => root is IMethodBodyBaseOperation body ? body.BlockBody ?? body.ExpressionBody : root).OfType<IBlockOperation>()
                .Select(Sole).OfType<ICoalesceAssignmentOperation>()
                .Select(static assigned => assigned.Target).OfType<IFieldReferenceOperation>()
                .Where(static target => target.Instance is null or IInstanceReferenceOperation)
                .Select(static target => target.Field);
    }
}

public sealed class DisposablePropertyRule() : RuleSource(Descriptors.s_disposableProperty) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Runtime runtime = host.Table(static held => new Runtime(held));
        return [new Rule.Operation([OperationKind.Return], (operation, analysis) => {
            if (operation is IReturnOperation { ReturnedValue: { } value }
                && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol property }
                && !Inside<IAnonymousFunctionOperation>(value) && !Inside<ILocalFunctionOperation>(value))
                foreach (IObjectCreationOperation made in host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    .Origins(value).OfType<IObjectCreationOperation>().Where(made => runtime.Releasing(made.Type) && Transferred(made)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_disposableProperty, made.Syntax.GetLocation(), Label(property), made.Type?.ToDisplayString(s_shown)));
        })];
    }

    private static bool Transferred(IOperation creation)
        => !Chain(creation.Parent, static held => held.Parent).Any(static held => held is
            IAssignmentOperation { Target: IMemberReferenceOperation or IArrayElementReferenceOperation }
            or IVariableDeclaratorOperation { Symbol.IsUsing: true });
}

public sealed class UnownedTemporaryRule() : RuleSource(Descriptors.s_unownedTemporary) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Runtime runtime = host.Table(static held => new Runtime(held));
        ImmutableArray<INamedTypeSymbol> tasks = [
            .. new[] { typeof(Task), typeof(Task<>) }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1").OfType<INamedTypeSymbol>(),
        ];
        ImmutableArray<INamedTypeSymbol> managed = [
            .. new[] { typeof(MemoryStream), typeof(StringReader), typeof(StringWriter) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];
        return [
            new Rule.Operation([OperationKind.ObjectCreation], (found, analysis) => {
                if (found is IObjectCreationOperation { Type: { } type } made && runtime.Releasing(type) && !Bases(type).Any(held => Among(held, managed))
                    && Consumer(made) is { } read && Target(read) is { } member
                        && (Scalar(read.Type) || (read.Type is INamedTypeSymbol task && Among(task, tasks) && task.TypeArguments.All(Scalar)))
                    && (read switch { IInvocationOperation call => call.Instance, IPropertyReferenceOperation property => property.Instance, _ => null }) is { } receiver
                    && Stripped(receiver) == made && Inside<IAnonymousFunctionOperation>(made) && !Quoted(made, host)
                    && !Fulfilled(member).Any(contract => Among(contract, runtime.Releases)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unownedTemporary, made.Syntax.GetLocation(), type.ToDisplayString(s_shown), member.Name));
            }),
        ];
    }

    private static bool Scalar(ITypeSymbol? type)
        => type is { SpecialType: SpecialType.System_Void or SpecialType.System_String } or { TypeKind: TypeKind.Enum } or { IsValueType: true, SpecialType: not SpecialType.None };
}
