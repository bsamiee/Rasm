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
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Watchers.IsEmpty || sdk.Headless.IsEmpty) return [];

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

        bool Matches(IOperation eventSide, IOperation documentSide, IMethodSymbol callback, IOperation creation, DataFlow flow)
            => IsEventDocument(eventSide, callback, flow) && Documents(documentSide, flow) is [var origin] && origin.Syntax == creation.Syntax;

        bool ExcludesHeadless(IEventReferenceOperation source, DataFlow flow)
            => IsOneOf(source.Event, watchedEvents)
            || (source.Instance is { } watcher && IsOneOf(source.Event, sdk.Watchers)
                && flow.ReachingDefinitions(watcher) is { IsEmpty: false } origins
                && origins.All(origin => origin is IObjectCreationOperation { Type: { } type, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: false } }] }
                    && IsSame(type, source.Event.ContainingType)));

        return eventDocuments.IsEmpty && objectDocument is null ? [] : [
            new AnalyzerAction.Operation([OperationKind.EventAssignment], (operation, analysis)
                => operation is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation source, HandlerValue: var handler }
                    && (IsOneOf(source.Event, watchedEvents) || IsOneOf(source.Event, sdk.Watchers))
                    && Root(operation).Descendants().OfType<IInvocationOperation>().Where(call => IsOneOf(call.TargetMethod, sdk.Headless)).ToImmutableArray() is { IsEmpty: false } creations
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && ExcludesHeadless(source, flow)
                    ? (from callback in Callbacks(handler, flow)
                       from work in callback.Body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                       where work is IInvocationOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                       from creation in creations
                       where flow.Guarded(work, (condition, outcome) => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == outcome
                           && (Matches(left, right, callback.Method, creation, flow) || Matches(right, left, callback.Method, creation, flow)))
                       select Diagnostic.Create(Descriptors.HeadlessEvent, operation.Syntax.GetLocation(), DisplayName(source.Event), DisplayName(creation.TargetMethod))).Take(1)
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MacGuardRule() : CompilationStartAnalyzer(Descriptors.MacGuard) {
    private static readonly char[] s_versionChars = ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '.'];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableArray<ISymbol> plugInTypes = host.Members("T:Rhino.PlugIns.PlugIn", "T:Grasshopper2.Framework.Plugin");
        if (sdk.Document is null && plugInTypes.IsEmpty) return [];

        const string Guard = "guard it with `!OperatingSystem.IsMacOS()`";
        ImmutableArray<ISymbol> headlessTests = host.Members("P:Rhino.RhinoApp.IsRunningHeadless");
        bool isLibrary = host.Compilation.Options.OutputKind is OutputKind.DynamicallyLinkedLibrary;
        bool isPlugIn = !plugInTypes.IsEmpty
            && CallGraph.Types(host.Compilation.Assembly.GlobalNamespace).Any(type => BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, plugInTypes)));
        ImmutableDictionary<ISymbol, (string Fact, string Remedy)> limits = new[] {
            (Members: sdk.AspectRestores, Fact: "asserts and aborts Rhino when a docked target's aspect differs from its named view's", Remedy: Guard),
            (Members: sdk.FloatingViews, Fact: "destroys a floated view in place of docking it", Remedy: Guard),
            (Members: host.Members("P:Rhino.Display.RhinoView.Size"), Fact: "resizes nothing", Remedy: Guard),
            (Members: isLibrary ? sdk.ActiveDocument : [], Fact: "sets a target only a headless Rhino reads",
                Remedy: "pass the document itself or guard it with `RhinoApp.IsRunningHeadless`"),
            (Members: isPlugIn ? sdk.CommandLines : [], Fact: "returns only Rhino's .NET startup assembly",
                Remedy: host.Type("T:Foundation.NSProcessInfo") is null ? "read an environment variable or a plug-in setting" : "read `NSProcessInfo.ProcessInfo.Arguments`"),
            (Members: sdk.DocumentOpens, Fact: "can return null before the document window opens", Remedy: "wait for document readiness before treating null as a failure"),
        }.SelectMany(static row => row.Members.Select(member => (Member: OriginalDeclaration(member), row.Fact, row.Remedy)))
            .ToImmutableDictionary(static row => row.Member, static row => (row.Fact, row.Remedy), SymbolEqualityComparer.Default);
        if (limits.IsEmpty) return [];

        ImmutableArray<ISymbol> platformTests = host.Members("M:System.Runtime.InteropServices.RuntimeInformation.IsOSPlatform(System.Runtime.InteropServices.OSPlatform)");
        ImmutableArray<ISymbol> macPlatforms = host.Members("P:System.Runtime.InteropServices.OSPlatform.OSX");
        ImmutableArray<ISymbol> otherPlatforms = host.Members(
            "P:System.Runtime.InteropServices.OSPlatform.Windows", "P:System.Runtime.InteropServices.OSPlatform.Linux", "P:System.Runtime.InteropServices.OSPlatform.FreeBSD");
        ImmutableArray<ISymbol> nameTests = host.Members("M:System.OperatingSystem.IsOSPlatform(System.String)");
        ImmutableArray<ISymbol> versionTests = host.Members("O:System.OperatingSystem.IsOSPlatformVersionAtLeast");
        EffectSdk effects = host.Table(static start => new EffectSdk(start));
        ImmutableArray<ISymbol> branchWhen = host.Members("O:LanguageExt.Prelude.when");
        ImmutableArray<ISymbol> branchUnless = host.Members("O:LanguageExt.Prelude.unless");
        ImmutableArray<ISymbol> branchIf = host.Members("O:LanguageExt.Prelude.iff");
        bool hasSelectors = !branchWhen.IsEmpty || !branchUnless.IsEmpty || !branchIf.IsEmpty;
        INamedTypeSymbol? supportedGuard = host.Type("T:System.Runtime.Versioning.SupportedOSPlatformGuardAttribute");
        INamedTypeSymbol? unsupportedGuard = host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformGuardAttribute");

        static (bool IsMac, bool IsEveryMac) Platform(string platform)
            => platform.TrimEnd(s_versionChars) switch {
                var name when string.Equals(name, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(name, "osx", StringComparison.OrdinalIgnoreCase)
                    => (true, name.Length == platform.Length),
                _ => default,
            };

        static ImmutableArray<(bool IsMac, bool IsEveryMac)> Platforms(ISymbol member, INamedTypeSymbol? attribute)
            => [
                .. from data in member.GetAttributes()
                   where IsSame(data.AttributeClass, attribute)
                   select Platform(data.ConstructorArguments is [{ Value: string platform }] ? platform : ""),
            ];

        static bool IsMacExcluded(ISymbol member, INamedTypeSymbol? supported, INamedTypeSymbol? unsupported)
            => Platforms(member, unsupported).Any(static platform => platform.IsEveryMac)
            || (Platforms(member, supported) is { IsEmpty: false } platforms && platforms.All(static platform => !platform.IsMac));

        bool ExcludesMac(IOperation condition, bool outcome)
            => SkipConversions(condition) switch {
                IInvocationOperation { Arguments: [var argument] } call when IsOneOf(call.TargetMethod, platformTests)
                    => IsOneOf(TargetSymbol(SkipConversions(argument.Value)), outcome ? otherPlatforms : macPlatforms),
                IInvocationOperation call when (IsOneOf(call.TargetMethod, nameTests) || IsOneOf(call.TargetMethod, versionTests))
                    && Argument(call, 0)?.ConstantValue is { HasValue: true, Value: string name }
                    => outcome ? !Platform(name).IsMac : Platform(name).IsEveryMac && IsOneOf(call.TargetMethod, nameTests),
                var test when TargetSymbol(test) is { } member => IsOneOf(member, outcome ? sdk.OtherTests : sdk.MacTests)
                    || (outcome ? IsMacExcluded(member, supportedGuard, unsupportedGuard) : Platforms(member, supportedGuard).Any(static platform => platform.IsEveryMac)),
                _ => false,
            };

        bool ProvesSafe(ISymbol member, IOperation condition, bool outcome)
            => ExcludesMac(condition, outcome) || (outcome && IsOneOf(member, sdk.ActiveDocument) && IsOneOf(TargetSymbol(SkipConversions(condition)), headlessTests));

        bool ProvesCondition(ISymbol member, IOperation condition, bool outcome, DataFlow flow)
            => ProvesSafe(member, condition, outcome) || SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => ProvesCondition(member, operand, !outcome, flow),
                IBinaryOperation {
                    OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var kind,
                    OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
                } => outcome == (kind is BinaryOperatorKind.ConditionalAnd)
                    ? ProvesCondition(member, left, outcome, flow) || ProvesCondition(member, right, outcome, flow)
                    : ProvesCondition(member, left, outcome, flow) && ProvesCondition(member, right, outcome, flow),
                IBinaryOperation {
                    OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, OperatorMethod: null,
                    LeftOperand: { Type.SpecialType: SpecialType.System_Boolean } left, RightOperand: { Type.SpecialType: SpecialType.System_Boolean } right,
                } when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ( { ConstantValue: { HasValue: true, Value: bool constant } }, var tested)
                    => ProvesCondition(member, tested, outcome == constant == (kind is BinaryOperatorKind.Equals), flow),
                { } read when Variable(read) is not null
                    => flow.ReachingDefinitions(read).RemoveAll(origin => origin.ConstantValue is { HasValue: true, Value: bool constant } && constant != outcome) is { IsEmpty: false } origins
                        && origins.All(origin => origin.Syntax.Span.End <= read.Syntax.SpanStart && ProvesCondition(member, origin, outcome, flow)),
                _ => false,
            };

        IOperation? LiftedCondition(IOperation value)
            => SkipConversions(value) switch {
                { Type.SpecialType: SpecialType.System_Boolean } flag => flag,
                IInvocationOperation { Arguments: [var lifted] } lift when IsOneOf(lift.TargetMethod, effects.EffectLifts) => LiftedCondition(lifted.Value),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } } when SingleOperation(body) is { } step => LiftedCondition(step),
                IAnonymousFunctionOperation { Body: var body } when SingleOperation(body) is { } step => LiftedCondition(step),
                _ => null,
            };

        bool IsSelectedByTest(ISymbol member, IOperation site, DataFlow flow)
            => hasSelectors && Iterate(site.Parent, static child => child.Parent).OfType<IArgumentOperation>().Any(passed => passed.Parent is IInvocationOperation call
                && ((call.TargetMethod, passed.Parameter?.Ordinal) switch {
                    (var target, 1) when IsOneOf(target, branchWhen) || IsOneOf(target, branchIf) => (bool?)true,
                    (var target, 1) when IsOneOf(target, branchUnless) => false,
                    (var target, 2) when IsOneOf(target, branchIf) => false,
                    _ => null,
                }) is { } expected && Argument(call, 0) is { } condition
                && LiftedCondition(condition) is { } flag && ProvesCondition(member, flag, expected, flow));

        static bool Throws(IOperation? branch)
            => branch switch {
                null => false,
                IBlockOperation { Operations: [.., var last] } => Throws(last),
                IExpressionStatementOperation statement => Throws(statement.Operation),
                _ => SkipConversions(branch) is IThrowOperation,
            };

        static bool ThrowsWhenNull(IConditionalOperation choice, bool nullIsTrue)
            => nullIsTrue ? Throws(choice.WhenTrue)
                : Throws(choice.WhenFalse) || (choice.WhenFalse is null && AlwaysExits(choice.WhenTrue)
                    && choice.Parent is IBlockOperation { Operations: var statements }
                    && statements.IndexOf(choice) is >= 0 and var index && index + 1 < statements.Length && Throws(statements[index + 1]));

        static bool? NullPatternPolarity(IPatternOperation pattern)
            => pattern switch {
                INegatedPatternOperation negated => NullPatternPolarity(negated.Pattern) is { } inner ? !inner : null,
                IConstantPatternOperation { Value: var constant } when IsNullConstant(constant) => true,
                IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation {
                    PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true,
                } when IsSame(pattern.NarrowedType, pattern.InputType) => false,
                _ => null,
            };

        bool FailsOnNull(IOperation read)
            => (ExplicitParent(read) is IArgumentOperation argument ? argument.Parent : ExplicitParent(read)) switch {
                ICoalesceOperation { Value: var document, WhenNull: var fallback } => SkipConversions(document) == read && Throws(fallback),
                IIsPatternOperation { Parent: IConditionalOperation choice, Pattern: var pattern } test when choice.Condition == test
                    && NullPatternPolarity(pattern) is { } nullIsTrue => ThrowsWhenNull(choice, nullIsTrue),
                { Parent: IConditionalOperation choice } test when choice.Condition == test
                    && DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && IsNullConstant(left) != IsNullConstant(right)
                    => ThrowsWhenNull(choice, equal),
                _ => false,
            };

        bool IsUnreadyDocument(IOperation open, DataFlow flow)
            => open is IInvocationOperation && flow.Copies(open).Any(read => ContainingBody(read) == ContainingBody(open) && FailsOnNull(read)
                && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == open.Syntax && !flow.Guarded(read, ExcludesMac));

        bool IsBroken(ISymbol member, IOperation site, DataFlow flow)
            => (!IsOneOf(member, sdk.DocumentOpens) || IsUnreadyDocument(site, flow))
            && (!IsOneOf(member, sdk.FloatingViews) || site is not ISimpleAssignmentOperation { Value: var assigned }
                || (flow.ReachingDefinitions(assigned) is { IsEmpty: false } values && values.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })))
            && !IsSelectedByTest(member, site, flow) && !flow.Guarded(site, (condition, outcome) => ProvesSafe(member, condition, outcome));

        return [
            new AnalyzerAction.MemberReference([.. limits.Keys], (operation, analysis)
                => TargetSymbol(operation) is { } member && limits.TryGetValue(OriginalDeclaration(member), out (string Fact, string Remedy) limit)
                    && !ContainingSymbols(analysis.ContainingSymbol).Any(container => IsMacExcluded(container, sdk.SupportedPlatform, sdk.UnsupportedPlatform))
                    && (operation switch {
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } => write.Target == operation ? write : null,
                        IPropertyReferenceOperation => null,
                        _ => operation,
                    }) is { } site && IsBroken(member, site, host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.MacGuard, site.Syntax.GetLocation(), site.Syntax, limit.Fact, limit.Remedy)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class HostModeRule() : CompilationStartAnalyzer(Descriptors.MainThreadDispatch, Descriptors.UnattendedDialog) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.App is null) return [];

        bool TestsThread(IOperation operation) => IsOneOf(TargetSymbol(operation), sdk.InvokeRequired) || IsOneOf(TargetSymbol(operation), sdk.IsOnMainThread);

        bool RunsOnWorker(IOperation call, DataFlow flow)
            => flow.Guarded(call, (condition, outcome) => ContainingBody(call).Syntax.Span.Contains(condition.Syntax.Span)
                && IsOneOf(TargetSymbol(SkipConversions(condition)), outcome ? sdk.InvokeRequired : sdk.IsOnMainThread))
            && flow.Before(call, step => step is IAwaitOperation || TestsThread(step)) is ( { IsEmpty: false } nearest, false)
            && nearest.All(TestsThread);

        ISymbol? OnlyExcludedMode(IOperation call, DataFlow flow)
            => sdk.PartlyUnattended is [_, _] && sdk.PartlyUnattended.RemoveAll(mode => !flow.Guarded(call, (condition, outcome)
                => !outcome && TargetSymbol(SkipConversions(condition)) is { } test && (IsSame(test, mode) || IsOneOf(test, sdk.Unattended)))) is [var only] ? only : null;

        static IOperation OnlyStep(IOperation operation)
            => operation switch {
                IBlockOperation { Operations: [var only] } => OnlyStep(only),
                IExpressionStatementOperation statement => SkipConversions(statement.Operation),
                _ => operation,
            };

        ImmutableArray<Edit> UnattendedTest(IOperation call, ISymbol mode)
            => sdk.Unattended is [IPropertySymbol unattended]
                && ContainingBody(call).Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                    .Where(operation => IsOneOf(TargetSymbol(operation), sdk.PartlyUnattended)).Take(2).ToImmutableArray() is [var test]
                && IsSame(TargetSymbol(test), mode) && !IsCapturedAsSyntax(test, host)
                && FirstAncestor<IConditionalOperation>(test) is { WhenFalse: null } guard
                && guard.Condition.Syntax.Span.Contains(test.Syntax.Span)
                && guard.Condition.DescendantsAndSelf().All(part => part == test || part is ILiteralOperation
                    or IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null }
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null }
                    or IIsPatternOperation or IConstantPatternOperation)
                && (OnlyStep(guard.WhenTrue) == call || (OnlyStep(guard.WhenTrue) is IReturnOperation { ReturnedValue: null }
                    && guard.Parent is IBlockOperation { Operations: [.., var penultimate, var last] } && penultimate == guard && OnlyStep(last) == call))
                ? [test.Syntax is MemberAccessExpressionSyntax { Expression: var owner }
                    ? Edits.Replace(test.Syntax, $"{owner}.{unattended}")
                    : Edits.Replace(test.Syntax, $"{unattended}")]
                : [];

        return [
            new AnalyzerAction.MemberReference(sdk.ThreadBound, (operation, analysis)
                => operation is not IMethodReferenceOperation && TargetSymbol(operation) is { } member
                    && ContainingBody(operation).Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Any(TestsThread)
                    && RunsOnWorker(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.MainThreadDispatch, operation.Syntax.GetLocation(), DisplayName(member))]
                    : []),
            new AnalyzerAction.MemberReference(sdk.Modals, (operation, analysis)
                => operation is IInvocationOperation { SemanticModel: { } model } call && sdk.PartlyUnattended is [_, _]
                    && Root(call).Descendants().Any(step => IsOneOf(TargetSymbol(step), sdk.PartlyUnattended))
                    && OnlyExcludedMode(call, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } mode
                    ? [Descriptors.UnattendedDialog.With(
                        call.Syntax.GetLocation(), model, UnattendedTest(call, mode), analysis.CancellationToken, DisplayName(call.TargetMethod), DisplayName(mode))]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AbsentHostReadRule() : CompilationStartAnalyzer(Descriptors.AbsentHostRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));

        bool IsHostTest(IOperation operation) => IsOneOf(TargetSymbol(operation), sdk.RunningInRhino);

        bool RunsWithoutHost(IOperation read)
            => !RhinoCommonSymbols.IsCaught(read)
            && ContainingBody(read).Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .Where(IsHostTest).ToImmutableArray() is { IsEmpty: false } tests
            && !tests.Any(static test => ExplicitParent(test) is IArgumentOperation);

        return sdk.RunningInRhino.IsEmpty || sdk.NativeStates.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.NativeStates, (read, analysis)
                => TargetSymbol(read) is { } state && RunsWithoutHost(read) && !host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    .Guarded(read, (condition, outcome) => outcome && IsHostTest(SkipConversions(condition)))
                    ? [Diagnostic.Create(Descriptors.AbsentHostRead, read.Syntax.GetLocation(), DisplayName(state))]
                    : []),
        ];
    }
}
