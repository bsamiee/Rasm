using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostFlow {
    internal static bool Alike(Flow flow, IOperation? first, IOperation? second, Func<IPropertySymbol, bool> stable)
        => (first, second) switch {
            (null, null) => true,
            ( { } left, { } right) => (flow.Origins(left), flow.Origins(right)) is ([var held], [var other]) && Aligned(flow, held, other, stable),
            _ => false,
        };

    internal static bool Conditioned(IOperation held)
        => Ancestor<IConditionalOperation>(held, condition => condition.Condition.Syntax.Span.Contains(held.Syntax.Span)) is not null;

    internal static bool Tested(Flow flow, IOperation held, IOperation open)
        => Variable(held) is not null && Conditioned(held) && flow.Origins(held, Unwrapped).Any(origin => origin.Syntax == open.Syntax);

    internal static IOperation? Unwrapped(IOperation held)
        => held switch {
            IPropertyReferenceOperation { Instance: { } inner, Property.ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } => inner,
            IInvocationOperation { Instance: { } inner, TargetMethod.ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } => inner,
            _ => null,
        };

    private static bool Aligned(Flow flow, IOperation held, IOperation other, Func<IPropertySymbol, bool> stable)
        => (held, other) switch {
            (IParameterReferenceOperation left, IParameterReferenceOperation right) => Same(left.Parameter, right.Parameter),
            (IInstanceReferenceOperation left, IInstanceReferenceOperation right) => left.ReferenceKind == right.ReferenceKind,
            (IFieldReferenceOperation { Field.IsReadOnly: true } left, IFieldReferenceOperation right) when Same(left.Field, right.Field)
                => Alike(flow, left.Instance, right.Instance, stable),
            (IPropertyReferenceOperation { Arguments.IsEmpty: true } left, IPropertyReferenceOperation right) when Same(left.Property, right.Property) && stable(left.Property)
                => Alike(flow, left.Instance, right.Instance, stable),
            _ => held.Syntax == other.Syntax,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class DisplayModeOverrideRule() : RuleSource(Descriptors.s_displayModeOverride) {
    internal override IEnumerable<Rule> Rules(Host host)
        => [
            new Rule.Call(host.Table(static held => new RhinoSdk(held)).ModeOverrides, static (found, analysis) => {
                if (found is IInvocationOperation call && !Discarded(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_displayModeOverride, call.Syntax.GetLocation(), call.Syntax));
            }),
        ];
}

public sealed class LocationBeforeTwoPointRule() : RuleSource(Descriptors.s_locationBeforeTwoPoint) {
    internal override IEnumerable<Rule> Rules(Host host) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        bool Locates(Flow flow, IOperation camera, IOperation held)
            => held is IInvocationOperation { Instance: { } aimed } call && Among(call.TargetMethod, sdk.CameraLocations)
            && HostFlow.Alike(flow, camera, aimed, property => Among(property, sdk.MainViewport));

        return [
            new Rule.Call(sdk.TwoPointProjections, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } camera } projection && host.Flow(projection, analysis.GetControlFlowGraph()) is var flow
                    && flow.Before(projection, held => Locates(flow, camera, held)) is ({ IsEmpty: false }, false)
                    && flow.Escapes(projection, held => Locates(flow, camera, held) || HostFlow.Tested(flow, held, projection)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_locationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax));
            }),
        ];
    }
}

public sealed class OpenHostStateRule() : RuleSource(Descriptors.s_openHostState) {
    internal override IEnumerable<Rule> Rules(Host host) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        EffectSdk effects = host.Table(static held => new EffectSdk(held));
        ImmutableArray<ISymbol> pipelines = host.Members("P:Rhino.Display.DisplayPipeline.DisplayPipelineAttributes");

        ImmutableArray<ISymbol> Closing(ISymbol open) => sdk.Closes.TryGetValue(Declaration(open), out ImmutableArray<ISymbol> closes) ? closes : [];

        bool Sequenced(IOperation operand) => Stripped(operand) is IBinaryOperation { OperatorMethod: var method } && Among(method, effects.Sequences);

        IOperation Leftmost(IOperation operand)
            => Stripped(operand) is IBinaryOperation { OperatorMethod: var method, LeftOperand: var left } && Among(method, effects.Sequences) ? Leftmost(left) : operand;

        IEnumerable<IMethodSymbol> Lifted(Flow flow, IOperation source)
            => from lift in flow.Origins(source).OfType<IInvocationOperation>()
               where Among(lift.TargetMethod, effects.Lifts) && lift.Arguments.Length is 1
               from argument in lift.Arguments
               from method in Stripped(argument.Value) switch {
                   IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method } } => [method],
                   IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } } when Sole(body) is IInvocationOperation held => [held.TargetMethod],
                   _ => Enumerable.Empty<IMethodSymbol>(),
               }
               select method;

        IEnumerable<IOperation> Released(Flow flow, IBinaryOperation sequence, ISymbol close)
            => flow.Origins(sequence.RightOperand).OfType<IInvocationOperation>()
                .Where(release => Among(release.TargetMethod, effects.Releases) && release.Arguments is [.., var last] && Lifted(flow, last.Value).Any(lifted => Same(lifted, close)))
                .Concat<IOperation>(Sequenced(sequence.LeftOperand) && Lifted(flow, sequence.RightOperand).Any(lifted => Same(lifted, close)) ? [sequence.RightOperand] : []);

        bool Deferred(IOperation found) => Ancestor<IInvocationOperation>(found, held => Among(held.TargetMethod, effects.Lifts)) is not null;

        IOperation? Opening(Flow flow, IOperation found)
            => found switch {
                IInvocationOperation { Instance: { } receiver } call when sdk.Snapshots.ContainsKey(Declaration(call.TargetMethod))
                    => flow.Origins(receiver) is [var source] && Among(Target(source), pipelines) && Amount(call) is { } amount
                        && flow.Origins(amount).Any(static origin => origin.ConstantValue is { HasValue: true, Value: float and > 0f })
                        ? call
                        : null,
                IInvocationOperation call => call,
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation { Value: var value } assignment } reference when assignment.Target == reference
                    => flow.Origins(value) is { IsEmpty: false } origins && origins.All(static origin => origin.ConstantValue is { HasValue: true, Value: false }) ? assignment : null,
                _ => null,
            };

        bool Restored(Flow flow, IInvocationOperation opened, IInvocationOperation closed, ImmutableArray<ISymbol> getters)
            => (from argument in closed.Arguments
                from origin in flow.Origins(argument.Value)
                select origin switch {
                    IInvocationOperation reading when Among(reading.TargetMethod, getters) => reading,
                    IArgumentOperation { Parameter: { RefKind: RefKind.Out, Ordinal: var ordinal }, Parent: IInvocationOperation reading }
                        when argument.Parameter?.Ordinal == ordinal && Among(reading.TargetMethod, getters) => reading,
                    _ => null,
                }).Distinct().ToImmutableArray() is [{ } snapshot]
            && HostFlow.Alike(flow, opened.Instance, snapshot.Instance, static _ => true)
            && flow.Before(opened, held => held.Syntax == snapshot.Syntax) is ( { IsEmpty: false }, false);

        bool Closed(Flow flow, IOperation open, ImmutableArray<ISymbol> closes, IOperation held)
            => (open, held) switch {
                (ISimpleAssignmentOperation { Target: IPropertyReferenceOperation opened }, ISimpleAssignmentOperation { Target: IPropertyReferenceOperation closed, Value: var value })
                    => Same(opened.Property, closed.Property) && HostFlow.Alike(flow, opened.Instance, closed.Instance, static _ => true)
                    && flow.Origins(value) is { IsEmpty: false } origins
                    && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: true } || Same(Target(origin), opened.Property)),
                (IInvocationOperation opened, IInvocationOperation closed) when Among(closed.TargetMethod, closes)
                    => sdk.Snapshots.TryGetValue(Declaration(opened.TargetMethod), out ImmutableArray<ISymbol> getters)
                        ? HostFlow.Alike(flow, opened.Instance, closed.Instance, static _ => true) && (Cleared(flow, closed) || Restored(flow, opened, closed, getters))
                        : Paired(opened.TargetMethod, closed.TargetMethod)
                            ? closed.Arguments.Any(argument => flow.Origins(argument.Value, HostFlow.Unwrapped).Any(origin => origin.Syntax == opened.Syntax))
                            : HostFlow.Alike(flow, opened.Instance, closed.Instance, static _ => true),
                _ => false,
            };

        bool Mixed(Flow flow, IOperation open)
            => open is IInvocationOperation call && sdk.Snapshots.ContainsKey(Declaration(call.TargetMethod)) && Amount(call) is { } amount
            && flow.Origins(amount).Any(static origin => origin.ConstantValue is not { HasValue: true, Value: float and > 0f });

        bool Leaks(Flow flow, IOperation open, ImmutableArray<ISymbol> closes)
            => !HostFlow.Conditioned(open) && flow.Escapes(open, held => Closed(flow, open, closes, held) || HostFlow.Tested(flow, held, open))
            && !(Mixed(flow, open) && Root(open).Descendants().Any(held => held.Syntax.SpanStart > open.Syntax.SpanStart && Closed(flow, open, closes, held)));

        return [
            new Rule.Call([.. sdk.Closes.Keys], (found, analysis) => {
                if (Target(found) is { } member && Closing(member) is [var close, ..] closes && !Deferred(found)
                    && host.Flow(found, analysis.GetControlFlowGraph()) is var flow && Opening(flow, found) is { } open
                    && (Dropped(open, closes) || (Leaks(flow, open, closes) && !Elsewhere(open, closes, analysis.ContainingSymbol, analysis.CancellationToken))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_openHostState, open.Syntax.GetLocation(), Label(member), Label(close)));
            }),
            new Rule.Call(effects.Sequences, (found, analysis) => {
                if (found is IBinaryOperation sequence && host.Flow(sequence, analysis.GetControlFlowGraph()) is var flow)
                    foreach (Diagnostic finding in
                        from open in Lifted(flow, Leftmost(sequence.LeftOperand))
                        from close in Closing(open)
                        from site in Released(flow, sequence, close)
                        select Diagnostic.Create(Descriptors.s_openHostState, site.Syntax.GetLocation(), Label(open), Label(close)))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static IOperation? Amount(IInvocationOperation call)
        => call.Arguments.FirstOrDefault(argument => Same(argument.Parameter, call.TargetMethod.Parameters.FirstOrDefault(static parameter => parameter.Type.SpecialType is SpecialType.System_Single)))?.Value;

    private static bool Cleared(Flow flow, IInvocationOperation closed)
        => Amount(closed) is { } amount && flow.Origins(amount) is { IsEmpty: false } amounts
        && amounts.All(static origin => origin.ConstantValue is { HasValue: true, Value: float and <= 0f });

    private static bool Paired(IMethodSymbol open, ISymbol close)
        => !open.ReturnsVoid && close is IMethodSymbol { Parameters: var parameters } && parameters.Any(parameter => Same(parameter.Type, open.ReturnType));

    private static bool Dropped(IOperation open, ImmutableArray<ISymbol> closes)
        => open is IInvocationOperation call && Discarded(call) && closes.Any(close => Paired(call.TargetMethod, close));

    private static bool Elsewhere(IOperation open, ImmutableArray<ISymbol> closes, ISymbol container, CancellationToken token)
        => open.SemanticModel is { } model && Enclosing(container).ContainingType is { } owner
        && owner.DeclaringSyntaxReferences.Any(reference => reference.GetSyntax(token) is var declared
            && (declared.SyntaxTree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(declared.SyntaxTree)) is var read
            && declared.DescendantNodes().OfType<SimpleNameSyntax>().Any(name =>
                (name.SyntaxTree != open.Syntax.SyntaxTree || !Root(open).Syntax.Span.Contains(name.Span))
                && closes.Any(close => string.Equals(close.Name, name.Identifier.ValueText, StringComparison.Ordinal))
                && read.GetEnclosingSymbol(name.SpanStart, token) is { } holder && Enclosing(holder) is IMethodSymbol { IsOverride: true }
                && Among(read.GetSymbolInfo(name, token).Symbol, closes)));
}
