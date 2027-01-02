using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EffectCalls(CompilationStart host) {
    private readonly INamedTypeSymbol? _io = host.Type("T:LanguageExt.IO`1");
    private readonly ImmutableArray<ISymbol> _runs = host.Members("O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.Run",
        "O:LanguageExt.IOExtensions.RunAsync", "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");
    private readonly ImmutableArray<ISymbol> _lifts = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");
    private readonly ImmutableArray<ISymbol> _actions = host.Members("O:LanguageExt.IOExtensions.Action", "O:LanguageExt.MonadExtensions.Action");
    internal ImmutableArray<ISymbol> Forwards { get; } = host.Members("O:LanguageExt.IO`1.Map", "O:LanguageExt.IO`1.MapFail", "O:LanguageExt.IO`1.Select",
        "M:LanguageExt.IO`1.Bracket", "M:LanguageExt.IO`1.BracketFail");
    internal ImmutableArray<ISymbol> Binds { get; } = host.Members("O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.SelectMany",
        "O:LanguageExt.IOExtensions.SelectMany", "O:LanguageExt.MonadExtensions.Bind", "O:LanguageExt.MonadExtensions.SelectMany");

    internal static IOperation? Continuation(IInvocationOperation call)
        => call.TargetMethod.Parameters.FirstOrDefault(static parameter => parameter.OriginalDefinition.Type.TypeKind is TypeKind.Delegate)
            is { } slot ? Argument(call, slot.Ordinal) : null;

    private bool BuildsEffect(IInvocationOperation call)
        => IsOneOf(call.TargetMethod, _lifts) || IsOneOf(call.TargetMethod, Forwards)
        || (IsOneOf(call.TargetMethod, Binds) && (IsSame(call.Type, _io) || IsSame(Receiver(call)?.Type, _io)));

    internal IEnumerable<CallGraph.Edge> Edges(IOperation operation, OperationAnalysisContext analysis, bool includeDeferred = false) {
        IEnumerable<CallGraph.Edge> edges = CallGraph.Edges(host, operation, analysis);
        if (_io is null || operation is not IInvocationOperation call) return edges;
        if (BuildsEffect(call)) return includeDeferred
            ? edges.Select(static edge => edge.Taker is null ? edge : edge with { Deferred = true })
            : edges.Where(static edge => edge.Taker is null);
        if (!IsOneOf(call.TargetMethod, _runs) || Receiver(call) is not { } source) return edges;

        DataFlow flow = host.Flow(analysis);
        IEnumerable<IOperation> Origins(IOperation value)
            => Root(value) == Root(operation) ? flow.ReachingDefinitions(value)
                : [SkipConversions(value) is ITranslatedQueryOperation query ? query.Operation : SkipConversions(value)];

        IEnumerable<IOperation> Inputs(IOperation item)
            => item switch {
                IInvocationOperation transform when BuildsEffect(transform) && Receiver(transform) is { } input && !IsOneOf(transform.TargetMethod, _lifts)
                    => IsOneOf(transform.TargetMethod, Binds) && Continuation(transform) is { } continuation && Lambda(continuation) is { } lambda
                        ? [input, .. lambda.Body.Descendants(InSameFunction).OfType<IReturnOperation>().Select(static exit => exit.ReturnedValue).OfType<IOperation>()]
                        : [input],
                IInvocationOperation action when IsOneOf(action.TargetMethod, _actions) => action.Arguments.Select(static argument => argument.Value),
                IBinaryOperation binary when IsSame(binary.Type, _io) => [binary.LeftOperand, binary.RightOperand],
                _ when (TargetSymbol(item) is IPropertySymbol property ? property.GetMethod : TargetSymbol(item)) is IMethodSymbol method
                    && IsNonVirtual(method) && IsInSource(method) && method.DeclaringSyntaxReferences is [var reference]
                    && host.Operation(reference.GetSyntax(analysis.CancellationToken), analysis.CancellationToken) is IMethodBodyOperation body
                    && (body.BlockBody ?? body.ExpressionBody) is { } block && SingleOperation(block) is { } returned => [returned],
                _ => [],
            };

        return edges.Concat(from producer in TraverseBreadthFirst(Origins(source), item => Inputs(item).SelectMany(Origins)).OfType<IInvocationOperation>()
                            where BuildsEffect(producer)
                            from edge in CallGraph.Edges(host, producer, analysis)
                            where edge.Taker is not null
                            select edge with { Caller = CallGraph.Caller(call, analysis), Site = call.Syntax.GetLocation() });
    }
}
