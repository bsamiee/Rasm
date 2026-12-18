using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class HeadlessEventRule() : CompilationStartAnalyzer(Descriptors.HeadlessEvent) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> watched = [
            .. from direct in sdk.Document?.GetMembers().OfType<IEventSymbol>() ?? []
               where direct.IsStatic
                   && sdk.Watchers.OfType<IEventSymbol>().Any(watcher => string.Equals(watcher.Name, direct.Name, StringComparison.Ordinal) && Same(watcher.Type, direct.Type))
               select direct,
        ];
        ImmutableArray<ISymbol> eventDocuments = host.Members(
            "P:Rhino.DocumentEventArgs.Document", "P:Rhino.DocumentEventArgs.DocumentSerialNumber",
            "P:Rhino.DocObjects.RhinoReplaceObjectEventArgs.Document", "P:Rhino.DocObjects.RhinoReplaceObjectEventArgs.DocumentSerialNumber");
        ImmutableArray<ISymbol> eventObjects = host.Members(
            "P:Rhino.DocObjects.RhinoObjectEventArgs.TheObject", "P:Rhino.DocObjects.RhinoReplaceObjectEventArgs.OldRhinoObject");
        ISymbol? documentOf = host.Members("P:Rhino.DocObjects.RhinoObject.Document").FirstOrDefault();

        return watched.IsEmpty || sdk.Headless.IsEmpty || (eventDocuments.IsEmpty && documentOf is null) ? [] : [
            new AnalyzerAction.Operation([OperationKind.EventAssignment], (found, analysis) => {
                if (found is not IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var subscribed }, HandlerValue: var handler }
                    || !Among(subscribed, watched)) return;

                DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<IOperation> Sources(IOperation operand)
                    => flow.ReachingDefinitions(operand, held => held is IPropertyReferenceOperation { Property: var property, Instance: var across }
                        && Among(property, sdk.Serials) ? across : null);
                bool EventDocument(IOperation operand, IMethodSymbol callback)
                    => Sources(operand) is [IPropertyReferenceOperation { Property: var member, Instance: { } receiver }]
                    && (Among(member, eventDocuments) ? receiver
                        : Same(member, documentOf)
                            && flow.ReachingDefinitions(receiver) is [IPropertyReferenceOperation { Property: var moved, Instance: { } argument }] && Among(moved, eventObjects)
                            ? argument : null) is { } carried
                    && flow.ReachingDefinitions(carried) is [IParameterReferenceOperation { Parameter: var parameter }] && Same(parameter.ContainingSymbol, callback);
                IEnumerable<(IMethodSymbol Callback, IBlockOperation Body)> callbacks = flow.ReachingDefinitions(handler).SelectMany(origin => origin switch {
                    IAnonymousFunctionOperation lambda => new[] { (lambda.Symbol, lambda.Body) },
                    IMethodReferenceOperation { Method.MethodKind: MethodKind.LocalFunction, Method: var method }
                        => from local in Root(found).Descendants().OfType<ILocalFunctionOperation>()
                           let body = local.Body
                           where body is not null && Same(method, local.Symbol)
                           select (local.Symbol, body),
                    _ => [],
                });
                static bool Descend(IOperation operation) => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation);
                ImmutableArray<IOperation> makers = [
                    .. Root(found).Descendants().Where(held => held is IInvocationOperation { TargetMethod: var maker } && Among(maker, sdk.Headless)),
                ];
                ISymbol? missed = (
                    from callback in callbacks
                    from work in callback.Body.Descendants(Descend)
                    where work is IInvocationOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                    from made in makers
                    where flow.Guarded(work, (condition, outcome) => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == outcome
                        && ((EventDocument(left, callback.Callback) && Sources(right) is [var compared] && compared.Syntax == made.Syntax)
                            || (EventDocument(right, callback.Callback) && Sources(left) is [var swapped] && swapped.Syntax == made.Syntax)))
                    select Target(made)).FirstOrDefault();
                if (missed is not null) analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.HeadlessEvent, found.Syntax.GetLocation(), Label(subscribed), Label(missed)));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MacGuardRule() : CompilationStartAnalyzer(Descriptors.MacGuard) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        const string Guard = "guard it with `!OperatingSystem.IsMacOS()`";
        ImmutableArray<ISymbol> sizes = host.Members("P:Rhino.Display.RhinoView.Size");
        ImmutableArray<ISymbol> plugIns = host.Members("T:Rhino.PlugIns.PlugIn", "T:Grasshopper2.Framework.Plugin");
        ImmutableArray<ISymbol> headless = host.Members("P:Rhino.RhinoApp.IsRunningHeadless");
        bool loaded = host.Compilation.Options.OutputKind is OutputKind.DynamicallyLinkedLibrary;
        bool hosted = !plugIns.IsEmpty && CallGraph.Types(host.Compilation.Assembly.GlobalNamespace).Any(type => Bases(type).Any(held => Among(held, plugIns)));
        ImmutableDictionary<ISymbol, (string Fact, string Remedy)> broken = new[] {
            (Members: sdk.AspectRestores, Fact: "asserts and aborts Rhino when a docked target's aspect differs from its named view's", Remedy: Guard),
            (Members: sdk.FloatingViews, Fact: "destroys a floated view in place of docking it", Remedy: Guard),
            (Members: sizes, Fact: "resizes nothing", Remedy: Guard),
            (Members: loaded ? sdk.ActiveDocument : [], Fact: "sets a target only a headless Rhino reads",
                Remedy: "pass the document itself or guard it with `RhinoApp.IsRunningHeadless`"),
            (Members: hosted ? sdk.CommandLines : [], Fact: "returns only Rhino's .NET startup assembly",
                Remedy: host.Type("T:Foundation.NSProcessInfo") is null ? "read an environment variable or a plug-in setting" : "read `NSProcessInfo.ProcessInfo.Arguments`"),
            (Members: sdk.DocumentOpens, Fact: "can return null before the document window opens", Remedy: "wait for document readiness before treating null as a failure"),
        }.SelectMany(static row => row.Members.Select(member => (Member: Declaration(member), row.Fact, row.Remedy)))
            .ToImmutableDictionary(static row => row.Member, static row => (row.Fact, row.Remedy), SymbolEqualityComparer.Default);

        ImmutableArray<ISymbol> platforms = host.Members("M:System.Runtime.InteropServices.RuntimeInformation.IsOSPlatform(System.Runtime.InteropServices.OSPlatform)");
        ImmutableArray<ISymbol> mac = host.Members("P:System.Runtime.InteropServices.OSPlatform.OSX");
        ImmutableArray<ISymbol> others = host.Members(
            "P:System.Runtime.InteropServices.OSPlatform.Windows", "P:System.Runtime.InteropServices.OSPlatform.Linux", "P:System.Runtime.InteropServices.OSPlatform.FreeBSD");
        ImmutableArray<ISymbol> named = host.Members("M:System.OperatingSystem.IsOSPlatform(System.String)");
        ImmutableArray<ISymbol> versioned = host.Members("O:System.OperatingSystem.IsOSPlatformVersionAtLeast");
        INamedTypeSymbol? supportedGuard = host.Type("T:System.Runtime.Versioning.SupportedOSPlatformGuardAttribute");
        INamedTypeSymbol? unsupportedGuard = host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformGuardAttribute");

        static (bool Mac, bool Every) Platform(string platform)
            => platform.TrimEnd([.. "0123456789."]) switch {
                var name when string.Equals(name, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(name, "osx", StringComparison.OrdinalIgnoreCase)
                    => (true, name.Length == platform.Length),
                _ => default,
            };

        static ImmutableArray<(bool Mac, bool Every)> Stated(ISymbol marked, INamedTypeSymbol? attribute)
            => [
                .. from mark in marked.GetAttributes()
                   where Same(mark.AttributeClass, attribute)
                   let platform = mark.ConstructorArguments is [{ Value: string stated }] ? stated : ""
                   select Platform(platform),
            ];

        static bool Excluding(ISymbol marked, INamedTypeSymbol? supported, INamedTypeSymbol? unsupported)
            => Stated(marked, unsupported).Any(static platform => platform.Every)
            || (Stated(marked, supported) is { IsEmpty: false } allowed && allowed.All(static platform => !platform.Mac));

        bool ExcludesMac(IOperation condition, bool outcome)
            => Stripped(condition) switch {
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, platforms)
                    => Among(Target(Stripped(argument.Value)), outcome ? others : mac),
                IInvocationOperation call when (Among(call.TargetMethod, named) || Among(call.TargetMethod, versioned))
                    && Argument(call, 0)?.ConstantValue is { HasValue: true, Value: string name }
                    => outcome ? !Platform(name).Mac : Platform(name).Every && Among(call.TargetMethod, named),
                var test when Target(test) is { } member => Among(member, outcome ? sdk.OtherTests : sdk.MacTests)
                    || (outcome ? Excluding(member, supportedGuard, unsupportedGuard) : Stated(member, supportedGuard).Any(static platform => platform.Every)),
                _ => false,
            };

        bool Proves(ISymbol member, IOperation condition, bool outcome)
            => ExcludesMac(condition, outcome) || (outcome && Among(member, sdk.ActiveDocument) && Among(Target(Stripped(condition)), headless));

        bool Selected(ISymbol member, IOperation site)
            => Chain(site.Parent, static held => held.Parent).OfType<IArgumentOperation>().Any(passed => passed.Parent is IInvocationOperation { Arguments: var arguments }
                && arguments.Any(choice => choice != passed && Stripped(choice.Value) is { Type.SpecialType: SpecialType.System_Boolean } flag
                    && flag.DescendantsAndSelf().Any(test => Proves(member, test, outcome: true) || Proves(member, test, outcome: false))));

        bool Failed(IOperation read) {
            static bool Throws(IOperation? arm) => arm is IBlockOperation { Operations: [var only] } ? Throws(only) : arm is not null && Stripped(arm) is IThrowOperation;
            IOperation? test = Consumer(read) is IArgumentOperation argument ? argument.Parent : Consumer(read);
            return test switch {
                ICoalesceOperation { Value: var opened, WhenNull: var fallback } => Stripped(opened) == read && Throws(fallback),
                IIsPatternOperation { Parent: IConditionalOperation choice, Pattern: var pattern } when choice.Condition == test
                    => (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern) is IConstantPatternOperation { Value: var constant }
                        && Null(constant) && Throws(pattern is INegatedPatternOperation ? choice.WhenFalse : choice.WhenTrue),
                { Parent: IConditionalOperation choice } when choice.Condition == test
                    && DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && (Null(left) || Null(right))
                    => Throws(equal ? choice.WhenTrue : choice.WhenFalse),
                _ => false,
            };
        }

        return [
            new AnalyzerAction.MemberReference([.. broken.Keys], (found, analysis) => {
                if (Target(found) is { } member && broken.TryGetValue(Declaration(member), out (string Fact, string Remedy) row)
                    && !Containers(analysis.ContainingSymbol).Any(container => Excluding(container, sdk.Supported, sdk.Unsupported))
                    && (found switch {
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } when write.Target == found => write,
                        IPropertyReferenceOperation => null,
                        _ => found,
                    }) is { } site && host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (!Among(member, sdk.DocumentOpens) || (site is IInvocationOperation && flow.Copies(site).Any(read =>
                        Extent(read) == Extent(site) && Failed(read) && flow.ReachingDefinitions(read) is [var opened] && opened.Syntax == site.Syntax
                            && !flow.Guarded(read, ExcludesMac))))
                    && (site is not ISimpleAssignmentOperation assignment || !Among(member, sdk.FloatingViews) || (flow.ReachingDefinitions(assignment.Value) is { IsEmpty: false } values
                        && values.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })))
                    && !Selected(member, site) && !flow.Guarded(site, (condition, outcome) => Proves(member, condition, outcome)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MacGuard, site.Syntax.GetLocation(), site.Syntax, row.Fact, row.Remedy));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class HostModeRule() : CompilationStartAnalyzer(Descriptors.MainThreadDispatch, Descriptors.UnattendedDialog) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));

        bool Worker(DataFlow flow, IOperation call) {
            IOperation body = Extent(call);
            bool Probe(IOperation held) => Among(Target(held), sdk.InvokeRequired) || Among(Target(held), sdk.IsOnMainThread);
            return flow.Guarded(call, (condition, outcome) => body.Syntax.Span.Contains(condition.Syntax.Span)
                    && Among(Target(Stripped(condition)), outcome ? sdk.InvokeRequired : sdk.IsOnMainThread))
                && flow.Before(call, held => held is IAwaitOperation || Probe(held)) is ( { IsEmpty: false } nearest, false)
                && nearest.All(Probe);
        }

        ISymbol? Partial(DataFlow flow, IInvocationOperation call) {
            bool Covered(ISymbol mode)
                => flow.Guarded(call, (condition, outcome) => !outcome && Target(Stripped(condition)) is { } test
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
            new AnalyzerAction.MemberReference(sdk.ThreadBound, (found, analysis) => {
                if (found is not IMethodReferenceOperation && Target(found) is { } member
                    && Worker(host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), found))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MainThreadDispatch, found.Syntax.GetLocation(), Label(member)));
            }),
            new AnalyzerAction.MemberReference(sdk.Modals, (found, analysis) => {
                if (found is IInvocationOperation { SemanticModel: { } model } call
                    && Partial(host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), call) is { } mode)
                    analysis.ReportDiagnostic(Descriptors.UnattendedDialog.With(
                        call.Syntax.GetLocation(), model, Unattended(call, mode), analysis.CancellationToken, Label(call.TargetMethod), Label(mode)));
            }),
        ];
    }
}
