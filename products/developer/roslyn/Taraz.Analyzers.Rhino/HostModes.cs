using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class MacGuardRule() : RuleSource(Descriptors.s_macGuard) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        const string Guard = "guard it with `!OperatingSystem.IsMacOS()`";
        ImmutableDictionary<ISymbol, (string Fact, string Remedy)> broken = new[] {
            (Members: sdk.AspectRestores, Fact: "asserts and aborts Rhino when a docked target's aspect differs from its named view's", Remedy: Guard),
            (Members: sdk.FloatingViews, Fact: "destroys a floated view in place of docking it", Remedy: Guard),
            (Members: host.Compilation.Options.OutputKind is OutputKind.DynamicallyLinkedLibrary ? sdk.CommandLines : [],
                Fact: "returns only Rhino's .NET startup assembly", Remedy: "read `NSProcessInfo.ProcessInfo.Arguments`"),
            (Members: sdk.DocumentOpens, Fact: "can return null before the document window opens", Remedy: "wait for document readiness before treating null as a failure"),
        }.SelectMany(static row => row.Members.Select(member => (Member: Declaration(member), row.Fact, row.Remedy)))
            .ToImmutableDictionary(static row => row.Member, static row => (row.Fact, row.Remedy), SymbolEqualityComparer.Default);

        bool Excluding(ISymbol container)
            => container.GetAttributes() is var marks
            && (marks.Any(mark => Same(mark.AttributeClass, sdk.Unsupported) && mark.ConstructorArguments is [{ Value: string platform }]
                    && (string.Equals(platform, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(platform, "osx", StringComparison.OrdinalIgnoreCase)))
                || (marks.Where(mark => Same(mark.AttributeClass, sdk.Supported)).ToImmutableArray() is { IsEmpty: false } allowed
                    && allowed.All(static mark => mark.ConstructorArguments is [{ Value: string platform }]
                        && !platform.StartsWith("macos", StringComparison.OrdinalIgnoreCase) && !platform.StartsWith("osx", StringComparison.OrdinalIgnoreCase))));

        ImmutableArray<ISymbol> platforms = host.Members("M:System.Runtime.InteropServices.RuntimeInformation.IsOSPlatform(System.Runtime.InteropServices.OSPlatform)");
        ImmutableArray<ISymbol> mac = host.Members("P:System.Runtime.InteropServices.OSPlatform.OSX");
        ImmutableArray<ISymbol> others = host.Members(
            "P:System.Runtime.InteropServices.OSPlatform.Windows", "P:System.Runtime.InteropServices.OSPlatform.Linux", "P:System.Runtime.InteropServices.OSPlatform.FreeBSD");
        ImmutableArray<ISymbol> named = host.Members("M:System.OperatingSystem.IsOSPlatform(System.String)");

        bool ExcludesMac(IOperation condition, bool outcome)
            => Stripped(condition) switch {
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, platforms)
                    => Among(Target(Stripped(argument.Value)), outcome ? others : mac),
                IInvocationOperation { Arguments: [{ Value.ConstantValue: { HasValue: true, Value: string name } }] } call when Among(call.TargetMethod, named)
                    => outcome != (string.Equals(name, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(name, "osx", StringComparison.OrdinalIgnoreCase)),
                var test => Among(Target(test), outcome ? sdk.OtherTests : sdk.MacTests),
            };

        bool Failed(IOperation read) {
            static bool Throws(IOperation? arm) => arm is IBlockOperation { Operations: [var only] } ? Throws(only) : arm is not null && Stripped(arm) is IThrowOperation;
            IOperation? test = Consumer(read) is IArgumentOperation argument ? argument.Parent : Consumer(read);
            return test switch {
                ICoalesceOperation { Value: var opened, WhenNull: var fallback } => Stripped(opened) == read && Throws(fallback),
                IIsPatternOperation { Parent: IConditionalOperation choice, Pattern: var pattern } when choice.Condition == test
                    => (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern) is IConstantPatternOperation { Value: var constant }
                        && Null(constant) && Throws(pattern is INegatedPatternOperation ? choice.WhenFalse : choice.WhenTrue),
                { Parent: IConditionalOperation choice } when choice.Condition == test
                    && Documents.Compared(test, sdk.ReferenceComparison) is (var left, var right) && (Null(left) || Null(right))
                    => Throws(test is IBinaryOperation { OperatorKind: BinaryOperatorKind.NotEquals } ? choice.WhenFalse : choice.WhenTrue),
                _ => false,
            };
        }

        return [
            new Rule.Call([.. broken.Keys], (found, analysis) => {
                if (Target(found) is { } member && broken.TryGetValue(Declaration(member), out (string Fact, string Remedy) row)
                    && !Containers(analysis.ContainingSymbol).Any(Excluding)
                    && (found switch {
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } when write.Target == found => write,
                        IPropertyReferenceOperation => null,
                        _ => found,
                    }) is { } site && host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (!Among(member, sdk.DocumentOpens) || (site is IInvocationOperation && HostFlow.Copies(flow, site).Any(read =>
                        Extent(read) == Extent(site) && Failed(read) && flow.Origins(read) is [var opened] && opened.Syntax == site.Syntax
                            && !flow.Guarded(read, ExcludesMac))))
                    && (site is not ISimpleAssignmentOperation assignment || (flow.Origins(assignment.Value) is { IsEmpty: false } values
                        && values.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })))
                    && !flow.Guarded(site, ExcludesMac))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_macGuard, site.Syntax.GetLocation(), site.Syntax, row.Fact, row.Remedy));
            }),
        ];
    }
}

public sealed class HostModeRule() : RuleSource(Descriptors.s_mainThreadDispatch, Descriptors.s_unattendedDialog) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));

        bool Worker(Flow flow, IInvocationOperation call) {
            IOperation body = Extent(call);
            bool Probe(IOperation held) => Among(Target(held), sdk.InvokeRequired) || Among(Target(held), sdk.IsOnMainThread);
            return flow.Guarded(call, (condition, outcome) => body.Syntax.Span.Contains(condition.Syntax.Span)
                    && Among(Target(Stripped(condition)), outcome ? sdk.InvokeRequired : sdk.IsOnMainThread))
                && flow.Before(call, held => held is IAwaitOperation || Probe(held)) is ( { IsEmpty: false } nearest, false)
                && nearest.All(Probe);
        }

        ISymbol? Partial(Flow flow, IInvocationOperation call) {
            bool Covered(ISymbol mode) => flow.Guarded(call, (condition, outcome) => !outcome && Target(Stripped(condition)) is { } test
                && (Same(test, mode) || Among(test, sdk.Unattended)));
            return sdk.PartlyUnattended is [_, _] && sdk.PartlyUnattended.Where(Covered).ToImmutableArray() is [var only] ? only : null;
        }

        static IOperation? Step(IOperation operation)
            => operation switch {
                IBlockOperation { Operations: [var only] } => Step(only),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                _ => operation,
            };

        ImmutableArray<Edit> Unattended(IInvocationOperation call, ISymbol mode)
            => sdk.Unattended is [IPropertySymbol unattended]
                && Extent(call).Descendants().Where(held => Among(Target(held), sdk.PartlyUnattended)).Take(2).ToImmutableArray() is [var probe]
                && Same(Target(probe), mode) && !Quoted(probe, host)
                && Ancestor<IConditionalOperation>(probe, static _ => true) is { WhenFalse: null } guard
                && guard.Condition.Syntax.Span.Contains(probe.Syntax.Span)
                && guard.Condition.DescendantsAndSelf().All(held => held == probe || held is ILiteralOperation
                    or IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null }
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null }
                    or IIsPatternOperation or IConstantPatternOperation)
                && (Step(guard.WhenTrue) == call || (Step(guard.WhenTrue) is IReturnOperation { ReturnedValue: null }
                    && guard.Parent is IBlockOperation { Operations: [.., var penultimate, var last] } && penultimate == guard && Step(last) == call))
                ? [probe.Syntax is MemberAccessExpressionSyntax { Expression: var owner }
                    ? Edits.Replace(probe.Syntax, $"{owner}.{unattended}")
                    : Edits.Replace(probe.Syntax, $"{unattended}")]
                : [];

        return [
            new Rule.Call(sdk.ThreadBound, (found, analysis) => {
                if (found is IInvocationOperation call && Worker(host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mainThreadDispatch, call.Syntax.GetLocation(), Label(call.TargetMethod)));
            }),
            new Rule.Call(sdk.Modals, (found, analysis) => {
                if (found is IInvocationOperation { SemanticModel: { } model } call
                    && Partial(host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), call) is { } mode)
                    analysis.ReportDiagnostic(Descriptors.s_unattendedDialog.With(
                        call.Syntax.GetLocation(), model, Unattended(call, mode), analysis.CancellationToken, Label(call.TargetMethod), Label(mode)));
            }),
        ];
    }
}

public sealed class BlockedReleaseRule() : RuleSource(Descriptors.s_blockedRelease) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        EffectSdk effects = host.Table(static host => new EffectSdk(host));
        ImmutableArray<ISymbol> completion = host.Members(
            "P:System.Threading.Tasks.Task.IsCompleted", "P:System.Threading.Tasks.Task.IsCompletedSuccessfully",
            "P:System.Threading.Tasks.Task.IsFaulted", "P:System.Threading.Tasks.Task.IsCanceled");
        INamedTypeSymbol? duration = host.Type(typeof(TimeSpan));
        ImmutableArray<ISymbol> infinite = host.Members("F:System.Threading.Timeout.InfiniteTimeSpan");

        string? Release(IOperation found, ISymbol container)
            => Ancestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation lambda when Consumer(lambda) is IDelegateCreationOperation made
                    && Consumer(made) is IArgumentOperation { Parent: IInvocationOperation taker, Parameter: { } parameter }
                    && effects.Releasing(taker, parameter) => $"the release passed to `{taker.TargetMethod.Name}`",
                null when container is IMethodSymbol { MethodKind: MethodKind.Destructor } => "a finalizer",
                null when container is IMethodSymbol method && Fulfills(method, held => Among(held, sdk.Disposals)) => $"`{method.Name}`",
                _ => null,
            };

        IOperation? TaskSource(IOperation value)
            => value is IInvocationOperation { Instance: { } task } call && Among(call.TargetMethod, sdk.Awaiters) ? task : null;

        bool Pending(Flow flow, IOperation wait, IOperation task)
            => flow.Origins(task, TaskSource) is { IsEmpty: false } posts
            && posts.All(origin => origin is IInvocationOperation call && Among(call.TargetMethod, sdk.Posting))
            && !flow.Guarded(wait, (condition, outcome) => outcome && Stripped(condition) is IPropertyReferenceOperation { Instance: { } instance } property
                && Among(property.Property, completion) && flow.Origins(instance) is [var completed] && posts is [var posted] && completed.Syntax == posted.Syntax)
            && flow.Before(wait, held => held is IAwaitOperation awaited && flow.Origins(awaited.Operation, TaskSource) is [var done]
                && posts is [var posted] && done.Syntax == posted.Syntax).FromEntry;

        bool Unlimited(IArgumentOperation argument)
            => argument.Parameter?.Type.SpecialType is SpecialType.System_Int32
                ? argument.Value.ConstantValue is { HasValue: true, Value: Timeout.Infinite }
                : !Same(argument.Parameter?.Type, duration) || Among(Target(argument.Value), infinite);

        return [
            new Rule.Call(sdk.Waits, (found, analysis) => {
                if ((found switch {
                        IInvocationOperation { Instance: { } held } call when call.Arguments.All(Unlimited) => held,
                        IPropertyReferenceOperation { Instance: { } held } => held,
                        _ => null,
                    }) is { } waited && Release(found, analysis.ContainingSymbol) is { } release
                    && Pending(host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), found, waited))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_blockedRelease, found.Syntax.GetLocation(), found.Syntax, release));
            }),
            new Rule.Call(sdk.Blocking, static (found, analysis) => {
                if (found is IInvocationOperation call && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Destructor }
                    && !Inside<IAnonymousFunctionOperation>(call) && !Inside<ILocalFunctionOperation>(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_blockedRelease, Named(call), Label(call.TargetMethod), "a finalizer"));
            }),
        ];
    }
}

public sealed class LoadedPlugInIdRule() : RuleSource(Descriptors.s_loadedPlugInId) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        INamedTypeSymbol? fin = host.Type("T:LanguageExt.Fin`1");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> empty = guid?.GetMembers(nameof(Guid.Empty)) ?? [];
        ImmutableArray<ISymbol> equality = guid?.GetMembers(nameof(Guid.Equals)) ?? [];

        bool Success(IOperation value) => Among(Target(Stripped(value)), sdk.PlugInSuccesses);

        bool Empty(IOperation value)
            => Stripped(value) is var held && Same(held.Type, guid)
            && (held is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } || Among(Target(held), empty));

        bool Returned(IOperation read)
            => Consumer(Chain(read, value => Consumer(value) switch {
                IConversionOperation { IsImplicit: true, OperatorMethod.ContainingType: { } declaring } wrapped when Same(declaring, fin) => wrapped,
                IConditionalOperation { Type: not null } choice when Stripped(choice.Condition) != value => choice,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when Stripped(arm.Value) == value => expression,
                _ => null,
            }).Last()) is IReturnOperation;

        bool Compared(Flow flow, IOperation condition, IOperation source, Func<IOperation, bool> expected, BinaryOperatorKind relation) {
            bool From(IOperation value) => flow.Origins(value) is [var origin] && origin.Syntax == source.Syntax;
            bool Pair(IOperation left, IOperation right) => (expected(left) && From(right)) || (expected(right) && From(left));
            return Stripped(condition) switch {
                IBinaryOperation comparison when comparison.OperatorKind == relation => Pair(comparison.LeftOperand, comparison.RightOperand),
                IInvocationOperation { Instance: { } instance, Arguments: [var argument] } call when relation is BinaryOperatorKind.Equals
                    && Among(call.TargetMethod, equality) => Pair(instance, argument.Value),
                IIsPatternOperation test => From(test.Value) && Matches(test.Pattern, expected, relation),
                _ => false,
            };
        }

        return sdk.PlugInSuccesses.IsEmpty ? [] : [
            new Rule.Call(sdk.PlugInLoads, (found, analysis) => {
                if (found is IInvocationOperation load && host.Flow(load, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from output in load.Arguments
                        where output.Parameter?.RefKind is RefKind.Out
                        from read in HostFlow.Copies(flow, output)
                        where Variable(read) is not null && Returned(read) && flow.Origins(read) is [var origin] && origin.Syntax == output.Syntax
                            && flow.Guarded(read,
                                (condition, outcome) => Compared(flow, condition, load, Success, outcome ? BinaryOperatorKind.Equals : BinaryOperatorKind.NotEquals))
                            && !flow.Guarded(read,
                                (condition, outcome) => Compared(flow, condition, output, Empty, outcome ? BinaryOperatorKind.NotEquals : BinaryOperatorKind.Equals))
                        select Diagnostic.Create(Descriptors.s_loadedPlugInId, read.Syntax.GetLocation(), read.Syntax))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static bool Matches(IPatternOperation pattern, Func<IOperation, bool> expected, BinaryOperatorKind relation)
        => pattern switch {
            IConstantPatternOperation constant => relation is BinaryOperatorKind.Equals && expected(constant.Value),
            INegatedPatternOperation negated
                => Matches(negated.Pattern, expected, relation is BinaryOperatorKind.Equals ? BinaryOperatorKind.NotEquals : BinaryOperatorKind.Equals),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when relation is BinaryOperatorKind.Equals
                => Matches(either.LeftPattern, expected, relation) && Matches(either.RightPattern, expected, relation),
            _ => false,
        };
}
