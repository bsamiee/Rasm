using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostFlow {
    internal static (IOperation Value, bool Active)? UndoState(IOperation condition, bool outcome)
        => Stripped(condition) switch {
            IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                => (left.ConstantValue.Value, kind, right.ConstantValue.Value) switch {
                    (_, BinaryOperatorKind.Equals or BinaryOperatorKind.LessThanOrEqual, 0u or 0)
                        or (_, BinaryOperatorKind.LessThan, 1u or 1) => (left, !outcome),
                    (_, BinaryOperatorKind.NotEquals or BinaryOperatorKind.GreaterThan, 0u or 0)
                        or (_, BinaryOperatorKind.GreaterThanOrEqual, 1u or 1) => (left, outcome),
                    (0u or 0, BinaryOperatorKind.Equals or BinaryOperatorKind.GreaterThanOrEqual, _)
                        or (1u or 1, BinaryOperatorKind.GreaterThan, _) => (right, !outcome),
                    (0u or 0, BinaryOperatorKind.NotEquals or BinaryOperatorKind.LessThan, _)
                        or (1u or 1, BinaryOperatorKind.LessThanOrEqual, _) => (right, outcome),
                    _ => null,
                },
            IIsPatternOperation { Value: var tested, Pattern: var pattern }
                when (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern)
                    is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0u or 0 } }
                => (tested, outcome == (pattern is INegatedPatternOperation)),
            _ => null,
        };

    internal static IEnumerable<IOperation> Copies(Flow flow, IOperation source)
        => Reached([source], value => Consumer(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declaration } => flow.Reads(declaration),
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } assignment
                when assignment.Value == value || Stripped(assignment.Value) == value
                => flow.Reads(assignment),
            _ when value is IArgumentOperation { Parameter.RefKind: RefKind.Out } => flow.Reads(value),
            _ => [],
        });

    internal static bool SameOrigin(Flow flow, IOperation? first, IOperation? second, Func<IPropertySymbol, bool> stable) {
        static IOperation? ReceiverOf(IOperation held)
            => held is IConditionalAccessInstanceOperation ? Ancestor<IConditionalAccessOperation>(held, static _ => true)?.Operation : null;

        return (first, second) switch {
            (null, null) => true,
            ( { } left, { } right) when (flow.Origins(left, ReceiverOf), flow.Origins(right, ReceiverOf)) is ([var a], [var b]) => (a, b) switch {
                (IPropertyReferenceOperation { Arguments.IsEmpty: true } x, IPropertyReferenceOperation y) when Same(x.Property, y.Property) && stable(x.Property)
                    => SameOrigin(flow, x.Instance, y.Instance, stable),
                (IFieldReferenceOperation { Field.IsReadOnly: true } x, IFieldReferenceOperation y) when Same(x.Field, y.Field)
                    => SameOrigin(flow, x.Instance, y.Instance, stable),
                _ => a.Syntax == b.Syntax || SameValue(a, b),
            },
            _ => false,
        };
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class DisplayModeOverrideRule() : RuleSource(Descriptors.s_displayModeOverride) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Call(host.Table(static held => new RhinoSdk(held)).ModeOverrides, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 0) is { } mode
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(mode) is { IsEmpty: false } values
                    && values.All(Null))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_displayModeOverride, call.Syntax.GetLocation(), call.Syntax));
            }),
        ];
}

public sealed class LocationBeforeTwoPointRule() : RuleSource(Descriptors.s_locationBeforeTwoPoint) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        bool Unrestored(Flow flow, IInvocationOperation projection, IOperation camera) {
            bool Locates(IOperation held)
                => held is IInvocationOperation { Instance: { } aimed } call && Among(call.TargetMethod, sdk.CameraLocations)
                && HostFlow.SameOrigin(flow, camera, aimed, property => Among(property, sdk.MainViewport));

            return flow.Before(projection, Locates) is ( { IsEmpty: false }, false) && flow.Exits(projection, Locates);
        }

        return [
            new Rule.Call(sdk.TwoPointProjections, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } camera } projection
                    && Unrestored(host.Flow(projection, analysis.GetControlFlowGraph(), analysis.CancellationToken), projection, camera))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_locationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax));
            }),
        ];
    }
}

public sealed class OpenHostStateRule() : RuleSource(Descriptors.s_openHostState) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        EffectSdk effects = host.Table(static held => new EffectSdk(held));

        ImmutableHashSet<ISymbol> closings = [with(SymbolEqualityComparer.Default), .. sdk.Closes.Values];

        static bool SameReceiver(Flow flow, IOperation? left, IOperation? right)
            => HostFlow.SameOrigin(flow, left, right, static property => !Sourced(property));

        static bool Restores(Flow flow, ISimpleAssignmentOperation open, IPropertyReferenceOperation property, ISimpleAssignmentOperation write) {
            bool Matches(IOperation value) => value is IPropertyReferenceOperation read && Same(property.Property, read.Property)
                && SameReceiver(flow, property.Instance, read.Instance);
            return Matches(write.Target) && flow.Origins(write.Value) is { IsEmpty: false } origins
                && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: true }
                    ? flow.Guarded(open, (condition, enabled) => enabled && Matches(condition))
                    : Matches(origin) && flow.Before(open, held => held.Syntax == origin.Syntax) is ( { IsEmpty: false }, false));
        }

        bool Leaks(Flow flow, IOperation open, ISymbol close) {
            bool undo = open is IInvocationOperation record && Among(record.TargetMethod, sdk.UndoRecords);
            bool Serial(IOperation value) => flow.Origins(value) is [var source] && source.Syntax == open.Syntax;
            bool Rejected(IOperation condition, bool outcome)
                => HostFlow.UndoState(condition, outcome) is (var value, false) && Serial(value);
            bool Nested(IOperation held)
                => open is IInvocationOperation start && held is IInvocationOperation next
                    && sdk.Closes.TryGetValue(Declaration(next.TargetMethod), out ISymbol? release) && Same(close, release)
                    && SameReceiver(flow, start.Instance, next.Instance);
            bool Closed(IOperation held)
                => (open, held) switch {
                    (ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property } assignment, ISimpleAssignmentOperation write)
                        => Restores(flow, assignment, property, write),
                    (IInvocationOperation start, IInvocationOperation end) when Same(end.TargetMethod, close)
                        => SameReceiver(flow, start.Instance, end.Instance)
                        && (!undo || (Argument(end, 0) is { } serial && Serial(serial))),
                    _ => false,
                };

            return undo ? flow.Escapes(open, Closed, rejected: Rejected)
                : Among(close.ContainingType, sdk.Streams) ? flow.Exits(open, Closed, Nested)
                : flow.Escapes(open, Closed, open is IInvocationOperation ? Nested : null);
        }

        bool Deferred(IOperation found, ISymbol close)
            => Ancestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is IAnonymousFunctionOperation lambda
            && Consumer(lambda) is IDelegateCreationOperation made && Consumer(made) is IArgumentOperation { Parent: IInvocationOperation taker } argument
            && (Among(taker.TargetMethod, effects.Lifts)
                || taker.Arguments.Any(other => other != argument && other.Parameter is { } parameter
                    && (effects.Releasing(taker, parameter) || Stripped(other.Value) is IDelegateCreationOperation)
                    && other.Value.DescendantsAndSelf().Any(operation => Same(Target(operation), close))));

        bool Drawing(IOperation found, ISymbol container, Flow flow, ImmutableArray<ISymbol> callbacks)
            => container is IMethodSymbol { IsOverride: true } method && Overridden(method).Any(held => Among(held, callbacks))
            && found is IInvocationOperation { Instance: { } pipeline } && !Inside<IAnonymousFunctionOperation>(found) && !Inside<ILocalFunctionOperation>(found)
            && flow.Origins(pipeline) is [IPropertyReferenceOperation { Instance: { } receiver } property]
            && Among(property.Property, sdk.DrawPipeline) && flow.Origins(receiver) is [IParameterReferenceOperation argument]
            && Same(argument.Parameter.ContainingSymbol, method);

        static Diagnostic Missing(IOperation open, ISymbol member, ISymbol close)
            => Diagnostic.Create(Descriptors.s_openHostState, open.Syntax.GetLocation(), Label(member), Label(close));

        IEnumerable<IMethodSymbol> Lifted(Flow flow, IOperation source)
            => (from lift in flow.Origins(source).OfType<IInvocationOperation>()
                where Among(lift.TargetMethod, effects.Lifts) && lift.Arguments.Length is 1
                from target in flow.Origins(lift.Arguments[0].Value)
                select target switch {
                    IMethodReferenceOperation reference => reference.Method,
                    IAnonymousFunctionOperation function when Sole(function.Body) is IInvocationOperation call => call.TargetMethod,
                    _ => null,
                }).OfType<IMethodSymbol>();

        IEnumerable<Diagnostic> Separated(Flow flow, IBinaryOperation sequence) {
            IOperation start = Chain(sequence.LeftOperand, operand => Stripped(operand) is IBinaryOperation binary
                && Among(binary.OperatorMethod, effects.Sequences) ? binary.LeftOperand : null).Last();
            return (from open in Lifted(flow, start)
                    let close = sdk.Closes.GetValueOrDefault(Declaration(open))
                    from release in flow.Origins(sequence.RightOperand).OfType<IInvocationOperation>()
                    where release.Arguments.Any(argument => argument.Parameter is { } parameter && effects.Releasing(release, parameter)
                            && Lifted(flow, argument.Value).Any(lifted => Same(lifted, close)))
                        || (start != sequence.LeftOperand && Lifted(flow, release).Any(lifted => Same(lifted, close)))
                    select close is null ? null : Missing(release, open, close)).OfType<Diagnostic>();
        }

        return [
            new Rule.Call([.. sdk.Closes.Keys], (found, analysis) => {
                if (Target(found) is { } member && sdk.Closes.TryGetValue(Declaration(member), out ISymbol? close)
                    && (found is IInvocationOperation || (found.Parent is ISimpleAssignmentOperation write && write.Target == found))
                    && !Deferred(found, close) && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (found switch {
                        IInvocationOperation call when !Drawing(call, analysis.ContainingSymbol, flow, sdk.BeforeDraw) => (IOperation)call,
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation set } when flow.Origins(set.Value) is { IsEmpty: false } origins
                            && origins.All(static held => held.ConstantValue is { HasValue: true, Value: false }) => set,
                        _ => null,
                    }) is { } open && ((open is IInvocationOperation undo && Among(member, sdk.UndoRecords) && Discarded(undo)) || Leaks(flow, open, close)))
                    analysis.ReportDiagnostic(Missing(open, member, close));
            }),
            new Rule.Type(scope => {
                if (scope.Symbol is INamedTypeSymbol owner && sdk.Conduit is { } conduit && Derives(owner, conduit)) {
                    ConcurrentBag<(ISymbol Close, Diagnostic Finding)> opened = [];
                    ConcurrentBag<ISymbol> closed = [];
                    scope.RegisterOperationAction(analysis => {
                        if (analysis.Operation is IInvocationOperation call && Same(analysis.ContainingSymbol.ContainingType, owner)
                            && analysis.ContainingSymbol is IMethodSymbol { IsOverride: true }
                            && (sdk.Closes.ContainsKey(Declaration(call.TargetMethod)) || closings.Contains(Declaration(call.TargetMethod)))
                            && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow) {
                            if (sdk.Closes.TryGetValue(Declaration(call.TargetMethod), out ISymbol? close)
                                && Drawing(call, analysis.ContainingSymbol, flow, sdk.BeforeDraw) && Leaks(flow, call, close))
                                opened.Add((close, Missing(call, call.TargetMethod, close)));
                            if (closings.Contains(Declaration(call.TargetMethod)) && Drawing(call, analysis.ContainingSymbol, flow, sdk.AfterDraw))
                                closed.Add(Declaration(call.TargetMethod));
                        }
                    }, OperationKind.Invocation);
                    scope.RegisterSymbolEndAction(end => {
                        ILookup<ISymbol, ISymbol> pops = closed.ToLookup(static held => held, SymbolEqualityComparer.Default);
                        foreach (Diagnostic finding in opened.GroupBy(static row => row.Close, SymbolEqualityComparer.Default)
                            .SelectMany(group => group.OrderByDescending(static row => row.Finding.Location.SourceSpan.Start)
                                .Skip(pops[group.Key].Count()).Select(static row => row.Finding)))
                            end.ReportDiagnostic(finding);
                    });
                }
            }),
            new Rule.Call(effects.Sequences, (found, analysis) => {
                if (found is IBinaryOperation sequence)
                    foreach (Diagnostic finding in Separated(host.Flow(sequence, analysis.GetControlFlowGraph(), analysis.CancellationToken), sequence))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }
}

public sealed class VariantCastRule() : RuleSource(Descriptors.s_variantCast) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> direct = host.Members("O:Rhino.Render.RenderContent.GetParameter");
        ImmutableArray<ISymbol> slots = host.Members("O:Rhino.Render.RenderContent.GetChildSlotParameter");
        ImmutableArray<ISymbol> forwarded = host.Members("O:Rhino.Render.RenderContent.GetExtraRequirementParameter");
        bool ReadsVariant(IOperation origin)
            => origin is IInvocationOperation read && (Among(read.TargetMethod, direct) || Among(read.TargetMethod, slots)
                || (Among(read.TargetMethod, forwarded) && !slots.Any(slot => Bases(read.Instance?.Type).SelectMany(type => type.GetMembers(slot.Name))
                    .OfType<IMethodSymbol>().Any(method => method.IsOverride && Overridden(method).Any(held => Same(held, slot))))));

        return direct.IsEmpty && slots.IsEmpty && forwarded.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.Conversion], (found, analysis) => {
                if (found is IConversionOperation { IsImplicit: false, Operand: { Type.SpecialType: SpecialType.System_Object } operand } cast
                    && cast.GetConversion().IsUnboxing
                    && host.Flow(cast, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(operand) is [IInvocationOperation call, ..] origins
                    && origins.All(ReadsVariant))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_variantCast, cast.Syntax.GetLocation(), Label(call.TargetMethod), cast.Syntax));
            }),
        ];
    }
}
