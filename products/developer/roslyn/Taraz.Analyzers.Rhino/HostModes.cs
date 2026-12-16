using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostConditions {
    internal static bool Covered(Flow flow, IOperation use, ImmutableArray<ISymbol> probes, bool expected, SyntaxNode? scope)
        => !probes.IsEmpty && flow.Guarded(use, (condition, outcome)
            => outcome == expected && scope?.Span.Contains(condition.Syntax.Span) is not false && Among(Target(Stripped(condition)), probes));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class MacGuardRule() : RuleSource(Descriptors.s_macGuard) {
    private const string Guard = "guard it with `!OperatingSystem.IsMacOS()`";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        ImmutableDictionary<ISymbol, (string Fact, string Remedy)> broken = new[] {
            (Members: sdk.AspectRestores, Fact: "asserts and aborts Rhino when a docked target's aspect differs from its named view's", Remedy: Guard),
            (Members: sdk.FloatingViews, Fact: "destroys a floated view in place of docking it", Remedy: Guard),
            (Members: host.Compilation.Options.OutputKind is OutputKind.DynamicallyLinkedLibrary ? sdk.CommandLines : [],
                Fact: "returns only Rhino's .NET startup assembly", Remedy: "read `NSProcessInfo.ProcessInfo.Arguments`"),
            (Members: sdk.DocumentOpens, Fact: "can return null before the document window opens", Remedy: "wait for document readiness before treating null as a failure"),
        }.SelectMany(static row => row.Members.Select(member => (Member: Declaration(member), row.Fact, row.Remedy)))
            .ToImmutableDictionary(static row => row.Member, static row => (row.Fact, row.Remedy), SymbolEqualityComparer.Default);

        bool Platform(ISymbol test, bool held) => (held && Among(test, sdk.OtherTests)) || (!held && Among(test, sdk.MacTests));

        bool Excluding(ISymbol container)
            => container.GetAttributes() is var marks
            && (marks.Any(mark => Same(mark.AttributeClass, sdk.Unsupported) && mark.ConstructorArguments is [{ Value: string platform }] && Mac(platform, exact: true))
                || (marks.Where(mark => Same(mark.AttributeClass, sdk.Supported)).ToImmutableArray() is { IsEmpty: false } allowed
                    && !allowed.Any(static mark => mark.ConstructorArguments is [{ Value: string platform }] && Mac(platform, exact: false))));

        return [
            new Rule.Call([.. broken.Keys], (found, analysis) => {
                IOperation site = found is IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } && assignment.Target == found ? assignment : found;
                if (Target(found) is { } member && broken.TryGetValue(Declaration(member), out (string Fact, string Remedy) row)
                    && (!Among(member, sdk.DocumentOpens) || Failed(found)) && !Containers(analysis.ContainingSymbol).Any(Excluding)
                    && host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && Breaks(found, flow)
                    && !flow.Guarded(site, (condition, outcome) => Target(Stripped(condition)) is { } test && Platform(test, outcome)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_macGuard, site.Syntax.GetLocation(), site.Syntax, row.Fact, row.Remedy));
            }),
        ];
    }

    private static bool Mac(string platform, bool exact)
        => exact
            ? string.Equals(platform, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(platform, "osx", StringComparison.OrdinalIgnoreCase)
            : platform.StartsWith("macos", StringComparison.OrdinalIgnoreCase) || platform.StartsWith("osx", StringComparison.OrdinalIgnoreCase);

    private static bool Breaks(IOperation found, Flow flow)
        => found is not IPropertyReferenceOperation
        || (found.Parent is ISimpleAssignmentOperation { Value: var value } assignment && assignment.Target == found
            && flow.Origins(value) is { IsEmpty: false } origins && origins.All(static origin => origin.ConstantValue is { HasValue: true, Value: false }));

    private static bool Failed(IOperation found)
        => Consumer(found) is ICoalesceOperation { Value: var opened, WhenNull: var absent } && Stripped(opened) == found && Stripped(absent) is IThrowOperation;
}

public sealed class HostModeRule() : RuleSource(Descriptors.s_mainThreadDispatch, Descriptors.s_unattendedDialog) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        return [
            new Rule.Call(sdk.Dispatchers, (found, analysis) => {
                if (found is IInvocationOperation call && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Ancestor<IAnonymousFunctionOperation>(call, static _ => true)?.Syntax is var scope
                    && (HostConditions.Covered(flow, call, sdk.InvokeRequired, expected: true, scope)
                        || (Among(call.TargetMethod, sdk.AppDispatchers) && HostConditions.Covered(flow, call, sdk.IsOnMainThread, expected: false, scope)))
                    && !HostConditions.Covered(flow, call, sdk.RunningInside, expected: false, scope))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mainThreadDispatch, call.Syntax.GetLocation(), Label(call.TargetMethod)));
            }),
            new Rule.Call(sdk.Modals, (found, analysis) => {
                if (found is IInvocationOperation { SemanticModel: { } model } call && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && HostConditions.Covered(flow, call, [.. sdk.PartlyUnattended, .. sdk.Unattended], expected: false, scope: null)
                    && sdk.PartlyUnattended.Where(mode => HostConditions.Covered(flow, call, [mode, .. sdk.Unattended], expected: false, scope: null)).ToImmutableArray() is var covering
                    && covering.Length < sdk.PartlyUnattended.Length)
                    analysis.ReportDiagnostic(Descriptors.s_unattendedDialog.With(
                        call.Syntax.GetLocation(), model, Unattended(sdk, Root(call)), analysis.CancellationToken,
                        Label(call.TargetMethod), Label(covering.FirstOrDefault() ?? sdk.PartlyUnattended[0])));
            }),
        ];
    }

    private static ImmutableArray<Edit> Unattended(RhinoSdk sdk, IOperation member)
        => (member.Descendants().Where(held => Among(Target(held), sdk.PartlyUnattended)).ToImmutableArray(), sdk.Unattended) is ([var probe], [IPropertySymbol unattended])
            ? [
                probe.Syntax is MemberAccessExpressionSyntax { Expression: var owner }
                    ? Edits.Replace(probe.Syntax, $"{owner}.{unattended}")
                    : Edits.Replace(probe.Syntax, $"{unattended}"),
            ]
            : [];
}

public sealed class BlockedReleaseRule() : RuleSource(Descriptors.s_blockedRelease) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        EffectSdk effects = host.Table(static held => new EffectSdk(held));
        string? Release(IOperation found, ISymbol container)
            => Ancestor<IAnonymousFunctionOperation>(found, static _ => true) is { } function
                ? Consumer(function) is IDelegateCreationOperation made && Consumer(made) is IArgumentOperation { Parent: IInvocationOperation taker } given
                    && (Among(taker.TargetMethod, effects.Releases) || (Among(taker.TargetMethod, effects.Uses) && given.Parameter?.Ordinal is 1))
                        ? $"the release passed to `{taker.TargetMethod.Name}`"
                        : null
                : container switch {
                    IMethodSymbol { MethodKind: MethodKind.Destructor } => "a finalizer",
                    IMethodSymbol method when Fulfills(method, held => Among(held, sdk.Disposals)) => $"`{method.Name}`",
                    _ => null,
                };
        bool Posted(IOperation waited, OperationAnalysisContext analysis)
            => (waited is IInvocationOperation { TargetMethod: var awaiter, Instance: { } task } && Among(awaiter, sdk.Awaiters) ? task : waited) is var source
            && host.Flow(source, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(source)
                .Any(origin => origin is IInvocationOperation { TargetMethod: var dispatched } && Among(dispatched, sdk.Posting));
        return [
            new Rule.Call([.. sdk.Waits], (found, analysis) => {
                if ((found switch { IInvocationOperation { Instance: { } held } => held, IPropertyReferenceOperation { Instance: { } held } => held, _ => null }) is { } waited
                    && Release(found, analysis.ContainingSymbol) is { } release && Posted(Stripped(waited), analysis))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_blockedRelease, found.Syntax.GetLocation(), found.Syntax, release));
            }),
            new Rule.Call([.. sdk.Blocking], static (found, analysis) => {
                if (found is IInvocationOperation call && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Destructor }
                    && Ancestor<IAnonymousFunctionOperation>(call, static _ => true) is null)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_blockedRelease, Named(call), Label(call.TargetMethod), "a finalizer"));
            }),
        ];
    }
}

public sealed class LoadedPlugInIdRule() : RuleSource(Descriptors.s_loadedPlugInId) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        INamedTypeSymbol? fin = host.Table(static host => new EffectSdk(host)).Fin;
        ImmutableArray<ISymbol> empty = [.. host.Type(typeof(Guid))?.GetMembers(nameof(Guid.Empty)) ?? []];

        bool Success(IOperation value) => Stripped(value) is IFieldReferenceOperation field && Among(field.Field, sdk.PlugInSuccesses);

        bool Empty(IOperation value) => Stripped(value) is IDefaultValueOperation || (Stripped(value) is IFieldReferenceOperation field && Among(field.Field, empty));

        bool Returned(IOperation read)
            => Consumer(Chain(read, value => Consumer(value) switch {
                IConversionOperation { IsImplicit: true, OperatorMethod.ContainingType: { } declaring } wrapped when Same(declaring.OriginalDefinition, fin) => wrapped,
                IConditionalOperation { Type: not null } choice when Stripped(choice.Condition) != value => choice,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when Stripped(arm.Value) == value => expression,
                _ => null,
            }).Last()) is IReturnOperation;

        return sdk.PlugInSuccesses.IsEmpty ? [] : [
            new Rule.Call(sdk.PlugInLoads, (found, analysis) => {
                if (found is IInvocationOperation load && host.Flow(load, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from output in load.Arguments
                        where output.Parameter?.RefKind is RefKind.Out
                        from read in flow.Reads(output).OfType<ILocalReferenceOperation>()
                        where Returned(read)
                            && flow.Guarded(read, (condition, outcome) => Compares(condition, value => From(flow, value, load), Success, outcome))
                            && !flow.Guarded(read, (condition, outcome) => Compares(condition, value => From(flow, value, output), Empty, !outcome))
                        select Diagnostic.Create(Descriptors.s_loadedPlugInId, read.Syntax.GetLocation(), read.Local.Name))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static bool From(Flow flow, IOperation value, IOperation source)
        => flow.Origins(value) is { IsEmpty: false } origins && origins.All(origin => origin.Syntax == source.Syntax);

    private static bool Compares(IOperation condition, Func<IOperation, bool> input, Func<IOperation, bool> expected, bool equals)
        => Stripped(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, Operand: var operand } => Compares(operand, input, expected, !equals),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                => (comparison.OperatorKind is BinaryOperatorKind.Equals) == equals && ((expected(left) && input(right)) || (expected(right) && input(left))),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } => input(tested) && Matches(pattern, expected, equals),
            _ => false,
        };

    private static bool Matches(IPatternOperation pattern, Func<IOperation, bool> expected, bool equals)
        => pattern switch {
            IConstantPatternOperation { Value: var value } => equals && expected(value),
            INegatedPatternOperation { Pattern: var negated } => Matches(negated, expected, !equals),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when equals => Matches(either.LeftPattern, expected, equals) && Matches(either.RightPattern, expected, equals),
            _ => false,
        };
}
