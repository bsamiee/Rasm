using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;
using Taraz.Analyzers.Thinktecture;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CapturedWriteRule() : CompilationStartAnalyzer(Descriptors.CapturedWrite) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Callbacks callbacks = host.Table(static held => new Callbacks(held));
        return [
            new AnalyzerAction.MemberReference(callbacks.Combinators, (found, analysis) => {
                if (found is IInvocationOperation call && !call.Arguments.Where(static argument => !argument.IsImplicit).Skip(2).Any()) callbacks.Report(call, analysis);
            }),
            new AnalyzerAction.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod: var method } call
                    && Among(method, callbacks.Thinktecture.Switches(method.ContainingType))) callbacks.Report(call, analysis);
            }),
            new AnalyzerAction.SyntaxNode([SyntaxKind.QueryExpression], (node, analysis) => {
                foreach ((IInvocationOperation call, IRangeVariableSymbol range) in callbacks
                    .Ranged((QueryExpressionSyntax)node, analysis.SemanticModel, analysis.CancellationToken))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CapturedWrite, call.Syntax.GetLocation(), range.Name));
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

    private sealed record Callbacks(CompilationStart Host) {
        private static readonly ImmutableArray<string> s_names = [
            "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold",
            "Match",
        ];

        private readonly Mutations _mutations = Host.Table(static held => new Mutations(held));

        private readonly LanguageExtSymbols _package = Host.Table(static held => new LanguageExtSymbols(held));

        private ImmutableArray<IMethodSymbol> Recoveries => field.IsDefault ? field = _package.Methods("Catch", "catch", "MapFail", "IfFail", "Finally") : field;

        internal ThinktectureSymbols Thinktecture { get; } = Host.Table(static held => new ThinktectureSymbols(held));

        internal ImmutableArray<ISymbol> Combinators { get; } = [
            .. Host.Table(static held => new LanguageExtSymbols(held)).Methods(s_names)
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
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CapturedWrite, write.Syntax.GetLocation(), held.Name));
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
                ? [target] : Host.Flow(argument, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(argument.Value))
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
                    && Callers(method, token).Any(caller
                        => caller.Arguments.FirstOrDefault(argument => Same(argument.Parameter, parameter)) is { } given
                        && Cell(Stripped(given.Value)) is { } passed && Recovering(Root(caller), passed))));

        private bool Recovering(IOperation root, ISymbol cell) => root.Descendants().Any(held => Same(Cell(held), cell) && Recovers(held));

        private bool Recovers(IOperation read)
            => Chain(read.Parent, static held => held.Parent).OfType<IArgumentOperation>().Any(argument => argument.Parent is IInvocationOperation call
                && argument.Value != Receiver(call)
                && (Among(call.TargetMethod, Recoveries)
                    || (Among(call.TargetMethod, _package.Uses) && argument.Parameter?.Ordinal is 1)
                    || (Among(call.TargetMethod, Host.Releases) && call.Arguments is [.., var last] && last == argument)));

        private bool Stateful(ISymbol held, IOperation call, CancellationToken token)
            => held is IFieldSymbol field && (field.DeclaredAccessibility is not Accessibility.Private
                || (call.Syntax.FirstAncestorOrSelf<MemberDeclarationSyntax>() is { } writer
                    && field.ContainingType.DeclaringSyntaxReferences.Any(reference => reference.GetSyntax(token) is var declared
                        && Host.Model(declared.SyntaxTree) is var read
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
                    .SelectMany(local => Host.Flow(local, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(local)))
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

        private IEnumerable<IInvocationOperation> Callers(IMethodSymbol method, CancellationToken token)
            => (from reference in method.ContainingType.DeclaringSyntaxReferences
                from node in reference.GetSyntax(token).DescendantNodes().OfType<InvocationExpressionSyntax>()
                where string.Equals(
                    (node.Expression switch { MemberAccessExpressionSyntax access => access.Name, var named => named as SimpleNameSyntax })?.Identifier.ValueText,
                    method.Name,
                    StringComparison.Ordinal)
                select Host.Operation(node, token))
                .OfType<IInvocationOperation>()
                .Where(found => Same(found.TargetMethod, method));

        private bool Aliased(IOperation receiver, IOperation read, OperationAnalysisContext analysis) => ReachingDefinitions(receiver, analysis).Overlaps(ReachingDefinitions(read, analysis));

        private ImmutableHashSet<object> ReachingDefinitions(IOperation value, OperationAnalysisContext analysis)
            => [.. Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Append(value).Select(static origin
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutableStateRule() : CompilationStartAnalyzer(Descriptors.MutableState) {
    private const string Built = "`init`, `readonly`, or `required` `{ get; init; }`, and implement a host interface setter explicitly";

    private const string StaticStorage = "`static readonly` immutable values, return next state from each operation, or share an `Atom` its owner creates once";

    private const string Collection = "an `init` accessor and expose an immutable collection";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Collections collections = host.Table(static held => new Collections(held));
        return [
            new AnalyzerAction.Symbol([SymbolKind.Property, SymbolKind.Field, SymbolKind.Event, SymbolKind.NamedType], (symbol, analysis) => {
                if (IsInSource(symbol) && Changed(symbol, collections, analysis.CancellationToken) is (var holder, var scope, var remedy))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MutableState, symbol.Locations.FirstOrDefault(), holder, scope, remedy));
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
    private sealed class Collections(CompilationStart host) {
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SelfNestingStateRule() : CompilationStartAnalyzer(Descriptors.SelfNestingState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<IMethodSymbol> equalities = [
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. Members(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
        ];
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (creation, analysis) => {
                if (Consumer(creation) is { } consumer && (consumer switch {
                        IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declared } => declared.Symbol,
                        ISimpleAssignmentOperation assignment => Holder(assignment.Target),
                        _ => null,
                    }) is { } next
                    && Chain(consumer.Parent, static held => held.Parent).TakeWhile(held => Extent(held) == Extent(creation))
                        .OfType<ILoopOperation>().FirstOrDefault() is { LoopKind: not LoopKind.ForEach } loop
                    && Feedback(loop, creation, next, equalities) is { } state)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.SelfNestingState, creation.Syntax.GetLocation(), state.Name));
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
