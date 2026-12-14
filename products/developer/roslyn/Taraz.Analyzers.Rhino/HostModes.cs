using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostConditions {
    internal static bool Implies(ControlFlow flow, ControlFlow.Value tested, bool branch, Func<ISymbol, bool, bool> accepted, CancellationToken token)
        => ControlFlow.Trace<(ControlFlow.Value Test, bool Holds), bool>([(tested, branch)], current =>
            (current.Test.Operation, Target(current.Test.Operation)) switch {
                (IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null } negated, _) =>
                    ([(current.Test.With(negated.Operand), !current.Holds)], []),
                (IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool literal } } }, _) =>
                    ([(current.Test.With(value), current.Holds == literal)], []),
                (IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } pair, _) =>
                    (pair.LeftOperand, pair.RightOperand) switch {
                        (var value, { ConstantValue: { HasValue: true, Value: bool literal } }) =>
                            ([(current.Test.With(value), current.Holds == (pair.OperatorKind is BinaryOperatorKind.Equals) == literal)], []),
                        ( { ConstantValue: { HasValue: true, Value: bool literal } }, var value) =>
                            ([(current.Test.With(value), current.Holds == (pair.OperatorKind is BinaryOperatorKind.Equals) == literal)], []),
                        _ => ([], [false]),
                    },
                (_, { } member) => ([], [accepted(member, current.Holds)]),
                _ when flow.Sources(current.Test, token) is { IsEmpty: false } sources && sources.All(static source => source.HasValue) =>
                    (sources.Select(source => (source.Value, current.Holds)), []),
                _ => ([], [false]),
            }, depthFirst: false, token).DefaultIfEmpty(defaultValue: false).All(static proven => proven);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class HostModeRule() : RuleSource(Descriptors.s_mainThreadDispatch, Descriptors.s_unattendedDialog) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<ISymbol> requiresFrame = Declared(compilation, "P:Rhino.RhinoApp.InvokeRequired");
        ImmutableArray<ISymbol> mainThread = Declared(compilation, "P:Rhino.RhinoApp.IsOnMainThread");
        ImmutableArray<ISymbol> inside = Declared(compilation, "P:Rhino.Runtime.HostUtils.RunningAsRhinoInside");
        ImmutableArray<ISymbol> headless = Declared(compilation, "P:Rhino.RhinoApp.IsRunningHeadless");
        ImmutableArray<ISymbol> batch = Declared(compilation, "P:Rhino.RhinoApp.IsRunningBatchMode");
        ImmutableArray<ISymbol> unattended = Declared(compilation, "P:Rhino.RhinoApp.IsRunningUnattended");
        ImmutableArray<ISymbol> barsHeadless = [.. headless, .. unattended];
        ImmutableArray<ISymbol> barsBatch = [.. batch, .. unattended];
        ImmutableArray<ISymbol> oneMode = [.. headless, .. batch];
        ImmutableArray<ISymbol> barsEither = [.. oneMode, .. unattended];
        ImmutableArray<IMethodSymbol> rhinoDispatchers = Members(host.RhinoApp, "InvokeOnUiThread", "InvokeAndWait");
        ImmutableArray<IMethodSymbol> etoDispatchers = Members(types.GetOrCreateTypeByMetadataName("Eto.Forms.Application"), "Invoke", "AsyncInvoke", "InvokeAsync");
        ImmutableArray<IMethodSymbol> dialogs = [
            .. types.Present("Eto.Forms.Dialog", "Eto.Forms.Dialog`1", "Grasshopper2.UI.ErrorFeedback.Error")
                .SelectMany(static type => Members(type, "ShowModal", "ShowModalAsync")),
            .. Members(types.GetOrCreateTypeByMetadataName("Eto.Forms.CommonDialog"), "ShowDialog"),
            .. Members(types.GetOrCreateTypeByMetadataName("Eto.Forms.MessageBox"), "Show"),
        ];

        return host.RhinoApp is null ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) => {
            bool nativeDispatch = Among(call.TargetMethod, rhinoDispatchers);
            bool dispatch = nativeDispatch || Among(call.TargetMethod, etoDispatchers);
            bool modal = Among(call.TargetMethod, dialogs) || (call.TargetMethod.IsOverride && Overridden(call.TargetMethod.OverriddenMethod).Any(method => Among(method, dialogs)));
            CancellationToken token = analysis.CancellationToken;
            return (dispatch || modal) && flow.Find(call, token) is { } scope
                && scope.Located(call).Select(static position => position.Block).Distinct().ToImmutableArray() is { IsEmpty: false } blocks
                && (dispatch, modal) switch {
                    (true, _) => (Covered(requiresFrame, expected: true) || (nativeDispatch && Covered(mainThread, expected: false)))
                        && !Covered(inside, expected: false),
                    (_, true) => Covered(barsEither, expected: false)
                        && !(Covered(barsHeadless, expected: false) && Covered(barsBatch, expected: false)),
                    _ => false,
                }
                && (dispatch ? Descriptors.s_mainThreadDispatch : Descriptors.s_unattendedDialog) is var descriptor
                && (modal ? Root(call).Descendants().Where(probe => Target(probe) is { } read && Among(read, oneMode)).ToImmutableArray() : []) is var probes
                ? [Edit.Report(descriptor, call.Syntax.GetLocation(),
                    [.. probes.Where(_ => probes.Length is 1).Select(probe => (probe.Syntax.GetLocation(), (FormattableString)$"{host.RhinoApp}.IsRunningUnattended"))], Label(call.TargetMethod))]
                : [];

            bool Covered(ImmutableArray<ISymbol> probes, bool expected)
                => !probes.IsEmpty && !scope.Open((value, branch) => HostConditions.Implies(flow, value, branch,
                    (member, held) => held == expected && Among(member, probes),
                    token), token).Overlaps(blocks);
        })];
    }
}
