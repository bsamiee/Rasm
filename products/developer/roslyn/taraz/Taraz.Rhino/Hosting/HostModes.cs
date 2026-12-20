using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Hosting;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class HostModeRule() : CompilationStartAnalyzer(Descriptors.UnattendedDialog, Descriptors.AbsentHostRead, Descriptors.HeadlessEvent) {
    private static readonly ImmutableArray<string> s_nativeStates = [
        "SdkVersion", "SdkServiceRelease", "ExeVersion", "ExeServiceRelease", "BuildDate", "VersionControlRevision", "SerialNumber", "LicenseUserName",
        "LicenseUserOrganization", "InstallationTypeString", "Name", "NodeType", "InstallationType", "SchemeName", "CheckNewObject", "Rhino2Id", "Rhino3Id",
        "Rhino4Id", "Rhino5Id", "Rhino6Id", "Rhino7Id", "CurrentRhinoId", "IsParentDesktop", "IsRunningAutomated", "IsRunningHeadless", "IsRunningBatchMode",
        "IsRunningUnattended", "IsSafeModeEnabled", "IsSkinned", "CommandWindowCaptureEnabled", "SendWriteToConsole", "InCommand", "CommandPrompt",
        "CommandHistoryWindowText", "LicenseExpires", "IsEvaluation", "IsPreRelease", "IsLicenseValidated", "IsCloudZooNode", "IsInternetAccessAllowed",
        "IsRhinoMCPAllowed", "IsRhinoAIToolsAllowed", "IsOnMainThread", "CanSave", "UpdatesAndStatisticsStatus", "ValidationGracePeriodDaysLeft",
        "DaysUntilExpiration", "IsClosing", "IsExiting", "InvokeRequired",
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.App is null && sdk.Document is null) return [];

        ImmutableArray<ISymbol> runningInRhino = host.Members("P:Rhino.Runtime.HostUtils.RunningInRhino");
        INamedTypeSymbol? missingLibrary = host.Type(typeof(DllNotFoundException));
        ImmutableArray<ISymbol> nativeStates = host.Members([.. s_nativeStates.Select(static state => $"P:Rhino.RhinoApp.{state}")]);
        ImmutableArray<ISymbol> partlyUnattended = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningBatchMode");
        ImmutableArray<ISymbol> unattendedModes = host.Members("P:Rhino.RhinoApp.IsRunningUnattended");
        ImmutableArray<ISymbol> modals = [
            .. host.Members(
                "O:Eto.Forms.Dialog.ShowModal", "O:Eto.Forms.Dialog.ShowModalAsync", "O:Eto.Forms.Dialog`1.ShowModal", "O:Eto.Forms.Dialog`1.ShowModalAsync",
                "O:Eto.Forms.CommonDialog.ShowDialog", "O:Eto.Forms.MessageBox.Show",
                "O:Grasshopper2.UI.ErrorFeedback.Error.ShowModal", "O:Rhino.Runtime.Notifications.Notification.ShowModal"),
            .. host.Type("T:Rhino.UI.Dialogs")?.GetMembers().Where(static member =>
                member is IMethodSymbol { MethodKind: MethodKind.Ordinary } && member.Name.StartsWith("Show", StringComparison.Ordinal)) ?? [],
        ];
        ConditionalWeakTable<IOperation, ILookup<bool, IPropertyReferenceOperation>> tests = new();
        bool IsHostTest(IOperation operation) => IsOneOf(TargetSymbol(operation), runningInRhino);

        ILookup<bool, IPropertyReferenceOperation> Inspect(IOperation body)
            => body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IPropertyReferenceOperation>()
                .Where(step => IsHostTest(step) || IsOneOf(step.Property, partlyUnattended)).ToLookup(IsHostTest);

        bool RunsWithoutHost(IOperation read)
            => tests.GetValue(ContainingBody(read), Inspect)[true].Any(static test => ExplicitParent(test) is not IArgumentOperation)
            && FirstAncestor<ITryOperation>(read, attempt => attempt.Body.Syntax.Span.Contains(read.Syntax.Span)
                && attempt.Catches.Any(handler => handler.Filter is null && (handler.ExceptionType is null
                    || BaseTypesAndSelf(missingLibrary).Any(type => IsSame(type, handler.ExceptionType))))) is null;

        ISymbol? OnlyExcludedMode(IOperation call, DataFlow flow)
            => partlyUnattended.RemoveAll(mode => !flow.Guarded(call, (condition, outcome)
                => !outcome && TargetSymbol(SkipConversions(condition)) is { } test && (IsSame(test, mode) || IsOneOf(test, unattendedModes)))) is [var only] ? only : null;

        static IOperation OnlyStep(IOperation operation)
            => operation switch {
                IBlockOperation { Operations: [var only] } => OnlyStep(only),
                IExpressionStatementOperation statement => SkipConversions(statement.Operation),
                _ => operation,
            };

        ImmutableArray<Edit> UnattendedTest(IOperation call, ISymbol mode)
            => unattendedModes is [IPropertySymbol unattended]
                && tests.GetValue(ContainingBody(call), Inspect)[false].Take(2).ToImmutableArray() is [var test]
                && IsSame(TargetSymbol(test), mode) && !IsCapturedAsSyntax(test, host)
                && FirstAncestor<IConditionalOperation>(test) is { WhenFalse: null } guard
                && guard.Condition.Syntax.Span.Contains(test.Syntax.Span)
                && guard.Condition.DescendantsAndSelf().All(part => part == test || part is ILiteralOperation
                    or IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null }
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null }
                    or IIsPatternOperation or IConstantPatternOperation)
                && (OnlyStep(guard.WhenTrue) == call || (OnlyStep(guard.WhenTrue) is IReturnOperation { ReturnedValue: null }
                    && guard.Parent is IBlockOperation {
                        Parent: IMethodBodyOperation or IConstructorBodyOperation or IAnonymousFunctionOperation or ILocalFunctionOperation,
                        Operations: [.., var penultimate, var last],
                    } && penultimate == guard && OnlyStep(last) == call))
                ? [test.Syntax is MemberAccessExpressionSyntax { Expression: var owner }
                    ? Edits.Replace(test.Syntax, $"{owner}.{unattended}")
                    : Edits.Replace(test.Syntax, $"{unattended}")]
                : [];

        return [
            new AnalyzerAction.MemberReference(nativeStates, (read, analysis)
                => !runningInRhino.IsEmpty && TargetSymbol(read) is { } state && RunsWithoutHost(read) && !host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    .Guarded(read, (condition, outcome) => outcome && IsHostTest(SkipConversions(condition)))
                    ? [Diagnostic.Create(Descriptors.AbsentHostRead, read.Syntax.GetLocation(), DisplayName(state))]
                    : []),
            new AnalyzerAction.MemberReference(modals, (operation, analysis)
                => operation is IInvocationOperation { SemanticModel: { } model } call && partlyUnattended is [_, _]
                    && tests.GetValue(ContainingBody(call), Inspect).Contains(false)
                    && OnlyExcludedMode(call, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } mode
                    ? [Descriptors.UnattendedDialog.With(
                        call.Syntax.GetLocation(), model, UnattendedTest(call, mode), analysis.CancellationToken, DisplayName(call.TargetMethod), DisplayName(mode))]
                    : []),
            Subscriptions(host, sdk),
        ];
    }

    // --- [EVENTS]

    private static AnalyzerAction.MemberReference Subscriptions(CompilationStart host, RhinoCommonSymbols sdk) {
        ImmutableArray<ISymbol> watchedEvents = [
            .. from raised in sdk.Document?.GetMembers().OfType<IEventSymbol>() ?? []
               where raised.IsStatic
                   && sdk.Watchers.OfType<IEventSymbol>().Any(watcher => string.Equals(watcher.Name, raised.Name, StringComparison.Ordinal) && IsSame(watcher.Type, raised.Type))
               select raised,
        ];
        ImmutableArray<IPropertySymbol> eventProperties = [
            .. sdk.Watchers.OfType<IEventSymbol>()
                .Select(static raised => (raised.Type as INamedTypeSymbol)?.DelegateInvokeMethod?.Parameters.LastOrDefault()?.Type)
                .OfType<ITypeSymbol>().SelectMany(BaseTypesAndSelf).Distinct<ITypeSymbol>(SymbolEqualityComparer.Default)
                .SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>()
                .Where(static property => property is { IsStatic: false, IsIndexer: false }),
        ];
        ImmutableArray<ISymbol> eventDocuments = [
            .. eventProperties.Where(property => IsSame(property.Type, sdk.Document)
                || (property.Type.SpecialType is SpecialType.System_UInt32 && string.Equals(property.Name, "DocumentSerialNumber", StringComparison.Ordinal))),
        ];
        ImmutableArray<ISymbol> eventObjects = [.. eventProperties.Where(property => InheritsFrom(property.Type, sdk.RhinoObject))];
        ISymbol? objectDocument = host.Members("P:Rhino.DocObjects.RhinoObject.Document").FirstOrDefault();

        ImmutableArray<IOperation> Documents(IOperation operand, DataFlow flow)
            => flow.ReachingDefinitions(operand, value => value is IPropertyReferenceOperation { Property: var serial, Instance: var document } && IsOneOf(serial, sdk.Serials) ? document : null);

        bool IsEventDocument(IOperation operand, IMethodSymbol callback, DataFlow flow)
            => Documents(operand, flow) is [IPropertyReferenceOperation { Property: var member, Instance: { } owner }]
            && (IsOneOf(member, eventDocuments) ? owner
                : IsSame(member, objectDocument)
                    && flow.ReachingDefinitions(owner) is [IPropertyReferenceOperation { Property: var property, Instance: { } source }] && IsOneOf(property, eventObjects)
                    ? source : null) is { } arguments
            && flow.ReachingDefinitions(arguments) is [IParameterReferenceOperation { Parameter: var parameter }] && IsSame(parameter.ContainingSymbol, callback);

        static IEnumerable<(IMethodSymbol Method, IBlockOperation Body)> Callbacks(IOperation handler, DataFlow flow)
            => flow.ReachingDefinitions(handler).SelectMany(IEnumerable<(IMethodSymbol, IBlockOperation)> (origin) => origin switch {
                IAnonymousFunctionOperation lambda => [(lambda.Symbol, lambda.Body)],
                IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } method }
                    => Root(handler).Descendants().OfType<ILocalFunctionOperation>().SelectMany(
                        IEnumerable<(IMethodSymbol, IBlockOperation)> (function) => IsSame(method, function.Symbol) && function.Body is { } body ? [(function.Symbol, body)] : []),
                _ => [],
            });

        IInvocationOperation? ComparedDocument(IOperation condition, IMethodSymbol callback, DataFlow flow)
            => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, _)
                && (IsEventDocument(left, callback, flow) ? right : IsEventDocument(right, callback, flow) ? left : null) is { } operand
                && Documents(operand, flow) is [IInvocationOperation creation] && IsOneOf(creation.TargetMethod, sdk.Headless) ? creation : null;

        bool ExcludesHeadless(IEventReferenceOperation source, DataFlow flow)
            => source.Event.IsStatic || (source.Instance is { } watcher
                && flow.ReachingDefinitions(watcher) is { IsEmpty: false } origins
                && origins.All(origin => origin is IObjectCreationOperation { Type: { } type, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: false } }] }
                    && IsSame(type, source.Event.ContainingType)));

        return new([.. watchedEvents, .. sdk.Watchers], (reference, analysis)
            => reference is IEventReferenceOperation { Parent: IEventAssignmentOperation { Adds: true, HandlerValue: var handler } operation } source
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && ExcludesHeadless(source, flow)
                ? (from callback in Callbacks(handler, flow)
                   let steps = callback.Body.Descendants(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).ToImmutableArray()
                   from creation in steps.Select(step => ComparedDocument(step, callback.Method, flow)).OfType<IInvocationOperation>().Distinct()
                   where steps.Any(work => work is IInvocationOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                       && flow.Guarded(work, (condition, outcome) => DataFlow.Compared(condition, sdk.Equalities) is (_, _, var equal)
                           && equal == outcome && ComparedDocument(condition, callback.Method, flow)?.Syntax == creation.Syntax))
                   select Diagnostic.Create(Descriptors.HeadlessEvent, operation.Syntax.GetLocation(), DisplayName(source.Event), DisplayName(creation.TargetMethod))).Take(1)
                : []);
    }
}
