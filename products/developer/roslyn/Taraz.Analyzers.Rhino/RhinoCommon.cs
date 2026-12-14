using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostTypes {
    private static readonly ImmutableArray<string> s_draws = ["Rhino.Display.DrawEventArgs", "Rhino.Input.Custom.GetPointDrawEventArgs"];
    private static readonly ImmutableArray<string> s_caches = [
        "Eto.Drawing.SystemFonts", "Eto.Drawing.Fonts", "Eto.Drawing.Brushes", "Eto.Drawing.Pens", "Eto.Drawing.SystemIcons", "Eto.Forms.Cursors",
    ];
    private static readonly ImmutableArray<string> s_stringTables = ["Rhino.DocObjects.Tables.StringTable", "Rhino.FileIO.File3dmStringTable"];
    private static readonly ImmutableArray<string> s_viewports = ["Rhino.Display.RhinoViewport", "Rhino.DocObjects.ViewportInfo"];

    private HostTypes(WellKnownTypeProvider types) {
        RhinoDoc = types.GetOrCreateTypeByMetadataName("Rhino.RhinoDoc");
        RhinoApp = types.GetOrCreateTypeByMetadataName("Rhino.RhinoApp");
        HostUtils = types.GetOrCreateTypeByMetadataName("Rhino.Runtime.HostUtils");
        Command = types.GetOrCreateTypeByMetadataName("Rhino.Commands.Command");
        CommandStyle = types.GetOrCreateTypeByMetadataName("Rhino.Commands.CommandStyleAttribute");
        Style = types.GetOrCreateTypeByMetadataName("Rhino.Commands.Style");
        PlugIn = types.GetOrCreateTypeByMetadataName("Rhino.PlugIns.PlugIn");
        PlugInInfo = types.GetOrCreateTypeByMetadataName("Rhino.PlugIns.PlugInInfo");
        ObjectAttributes = types.GetOrCreateTypeByMetadataName("Rhino.DocObjects.ObjectAttributes");
        NamedViewTable = types.GetOrCreateTypeByMetadataName("Rhino.DocObjects.Tables.NamedViewTable");
        StringTables = types.Present(s_stringTables);
        Viewports = types.Present(s_viewports);
        RhinoView = types.GetOrCreateTypeByMetadataName("Rhino.Display.RhinoView");
        DisplayPipelineAttributes = types.GetOrCreateTypeByMetadataName("Rhino.Display.DisplayPipelineAttributes");
        Draws = types.Present(s_draws);
        Mesh = types.GetOrCreateTypeByMetadataName("Rhino.Geometry.Mesh");
        Geometry = types.GetOrCreateTypeByMetadataName("Rhino.Geometry.Point3d")?.ContainingNamespace;
        Interface = types.GetOrCreateTypeByMetadataName("Rhino.UI.Dialogs")?.ContainingNamespace is { } space ? types.Compilation.GetCompilationNamespace(space) : null;
        Widget = types.GetOrCreateTypeByMetadataName("Eto.Forms.Widget");
        Caches = types.Present(s_caches);
        Component = types.GetOrCreateTypeByMetadataName("Grasshopper2.Components.Component");
    }

    internal INamedTypeSymbol? RhinoDoc { get; }

    internal INamedTypeSymbol? RhinoApp { get; }

    internal INamedTypeSymbol? HostUtils { get; }

    internal INamedTypeSymbol? Command { get; }

    internal INamedTypeSymbol? CommandStyle { get; }

    internal INamedTypeSymbol? Style { get; }

    internal INamedTypeSymbol? PlugIn { get; }

    internal INamedTypeSymbol? PlugInInfo { get; }

    internal INamedTypeSymbol? ObjectAttributes { get; }

    internal INamedTypeSymbol? NamedViewTable { get; }

    internal ImmutableArray<INamedTypeSymbol> StringTables { get; }

    internal ImmutableArray<INamedTypeSymbol> Viewports { get; }

    internal INamedTypeSymbol? RhinoView { get; }

    internal INamedTypeSymbol? DisplayPipelineAttributes { get; }

    internal ImmutableArray<INamedTypeSymbol> Draws { get; }

    internal INamedTypeSymbol? Mesh { get; }

    internal INamespaceSymbol? Geometry { get; }

    internal INamespaceSymbol? Interface { get; }

    internal INamedTypeSymbol? Widget { get; }

    internal ImmutableArray<INamedTypeSymbol> Caches { get; }

    internal INamedTypeSymbol? Component { get; }

    internal static HostTypes For(Compilation compilation) => Known<HostTypes>.For(compilation, static types => new(types));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class RhinoReceivers(ControlFlow flow, ImmutableArray<ISymbol> cached) {
    internal bool Matches(ControlFlow.Value first, ControlFlow.Value second, CancellationToken token)
        => (flow.Origins(first, token), flow.Origins(second, token)) is ([var left], [var right])
            && (left.Operation, right.Operation) switch {
                (IParameterReferenceOperation a, IParameterReferenceOperation b) => Same(a.Parameter, b.Parameter),
                (IInstanceReferenceOperation a, IInstanceReferenceOperation b) => a.ReferenceKind == b.ReferenceKind,
                (IFieldReferenceOperation { Field.IsReadOnly: true } a, IFieldReferenceOperation b) when Same(a.Field, b.Field)
                    => (a.Instance, b.Instance) switch {
                        (null, null) => true,
                        ( { } receiver, { } other) => Matches(left.With(receiver), right.With(other), token),
                        _ => false,
                    },
                (IPropertyReferenceOperation { Instance: { } receiver } a, IPropertyReferenceOperation { Instance: { } other } b)
                    when Same(a.Property, b.Property) && Among(a.Property, cached) => Matches(left.With(receiver), right.With(other), token),
                (IObjectCreationOperation, IObjectCreationOperation) => left.Operation == right.Operation && left.Context == right.Context,
                _ => false,
            };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ActiveDocumentRule() : RuleSource(Descriptors.s_activeDocument) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<IAssemblySymbol> hosts = [.. new[] { host.RhinoDoc?.ContainingAssembly, host.Component?.ContainingAssembly }.OfType<IAssemblySymbol>()];
        ImmutableArray<ISymbol> serialNumbers = Declared(compilation, "P:Rhino.RhinoDoc.RuntimeSerialNumber");
        bool Hosted(ISymbol member) => hosts.Any(held => Same(member.ContainingAssembly, held));
        bool Compared(IPropertyReferenceOperation operation, IParameterSymbol given)
            => (Consumer(operation), Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IConversionOperation or IConditionalAccessOperation or IMemberReferenceOperation))) switch {
                (IIsPatternOperation { Pattern: var pattern }, _) => NullPattern(pattern),
                (_, IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right })
                    => (Identity(left) == operation && (Null(right) || GivenIdentity(right, given)))
                        || (Identity(right) == operation && (Null(left) || GivenIdentity(left, given))),
                _ => false,
            };

        bool GivenIdentity(IOperation value, IParameterSymbol given)
            => Identity(value) is IParameterReferenceOperation parameter && Same(parameter.Parameter, given);

        IOperation Identity(IOperation value) => Stripped(value) switch {
            IPropertyReferenceOperation { Property: var property, Instance: { } doc } when Among(property, serialNumbers) => Stripped(doc),
            IConditionalAccessOperation { Operation: var doc, WhenNotNull: IPropertyReferenceOperation { Property: var property } } when Among(property, serialNumbers) => Stripped(doc),
            var candidate => candidate,
        };

        static bool Null(IOperation value) => value.ConstantValue is { HasValue: true, Value: null };
        static bool NullPattern(IPatternOperation pattern) => pattern switch {
            IConstantPatternOperation { Value: var value } => Null(value),
            INegatedPatternOperation { Pattern: var negated } => NullPattern(negated),
            _ => false,
        };
        return host.RhinoDoc is { } document && document.GetMembers("ActiveDoc") is [IPropertySymbol active, ..]
            ? [new Rule.Operations<IPropertyReferenceOperation>([OperationKind.PropertyReference], (reference, analysis) =>
                analysis.ContainingSymbol is IMethodSymbol owner && Same(reference.Property, active)
                && Ancestor<IOperation>(reference, static held => held is INameOfOperation or IAnonymousFunctionOperation or ILocalFunctionOperation) is null
                && Fulfills(owner, Hosted) && owner.Parameters.FirstOrDefault(parameter => Same(parameter.Type, document)) is { } given
                && !Compared(reference, given)
                    ? [Edit.Report(Descriptors.s_activeDocument, reference.Syntax.GetLocation(), $"{given.Name}", given.Name)]
                    : [])]
            : [];
    }
}

public sealed class ScriptRunnerRule() : RuleSource(Descriptors.s_scriptRunner, Descriptors.s_scriptInEventWatcher) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<IMethodSymbol> scripts = Members(host.RhinoApp, "RunScript");
        ImmutableArray<ISymbol> watchers = Declared(compilation, "E:Rhino.RhinoDoc.DeleteRhinoObject");
        ControlFlow flow = ControlFlow.For(compilation);
        return !scripts.IsEmpty
            && Declared(compilation, "M:Rhino.Commands.Command.RunCommand(Rhino.RhinoDoc,Rhino.Commands.RunMode)") is [IMethodSymbol entry, ..]
            && host.Style?.GetMembers("ScriptRunner") is [IFieldSymbol { ConstantValue: int runner }, ..]
            ? [new Rule.Census<IMethodSymbol>([OperationKind.EventAssignment],
                (operation, analysis) => operation is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var subscribed }, HandlerValue: var handler }
                    && Among(subscribed, watchers)
                        ? flow.Targets(ControlFlow.At(handler), analysis.CancellationToken).OfType<IMethodSymbol>().Select(method => ((ISymbol)subscribed, method))
                        : [],
                block => block.OwningSymbol is IMethodSymbol { IsOverride: true } method
                    && Overridden(method).Any(held => Same(held, entry))
                        ? [(entry, method)]
                        : [],
                (ledger, analysis) => {
                    CallGraph graph = new(flow, ledger.Bodies, analysis.CancellationToken);
                    IEnumerable<IInvocationOperation> Executed(IMethodSymbol root)
                        => ControlFlow.Trace<IMethodSymbol, IInvocationOperation>([root], method => {
                            ImmutableArray<IOperation> operations = graph.Operations(method);
                            return (operations.SelectMany(graph.Invoked), operations.OfType<IInvocationOperation>().Where(call => Among(call.TargetMethod, scripts)));
                        }, depthFirst: false, analysis.CancellationToken);
                    ILookup<SyntaxNode, Diagnostic> watched = (from watcher in watchers
                        from handler in ledger.Cases<IMethodSymbol>(watcher)
                        from call in Executed(handler)
                        select (call.Syntax, Diagnostic: Diagnostic.Create(Descriptors.s_scriptInEventWatcher, call.Syntax.GetLocation(), Label(watcher))))
                        .ToLookup(static finding => finding.Syntax, static finding => finding.Diagnostic);
                    return watched.Select(static group => group.First()).Concat(
                        from implementation in CallGraph.Implementations(compilation.Assembly.GlobalNamespace, entry, [.. ledger.Cases<IMethodSymbol>(entry)], analysis.CancellationToken)
                        where Bases(implementation.Type).Select(held => Marked(held, host.CommandStyle)).FirstOrDefault(static style => style is not null)
                            is not { ConstructorArguments: [{ Value: int styles }] } || (styles & runner) is 0
                        from call in Executed(implementation.Method)
                        where !watched.Contains(call.Syntax)
                        select Edit.Report(Descriptors.s_scriptRunner, call.Syntax.GetLocation(),
                            Marked(implementation.Type, host.CommandStyle)?.ApplicationSyntaxReference?.GetSyntax(analysis.CancellationToken) is AttributeSyntax { ArgumentList.Arguments: [{ Expression: var stated }] }
                                ? [(stated.GetLocation(), $"{stated} | {host.Style}.ScriptRunner")]
                                : [], implementation.Type.Name));
                })]
            : [];
    }
}

public sealed class DisplayModeOverrideRule() : RuleSource(Descriptors.s_displayModeOverride) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
        => Members(HostTypes.For(compilation).ObjectAttributes, "SetDisplayModeOverride") is { IsEmpty: false } overrides
            ? [new Rule.Members<IInvocationOperation>([.. overrides], static (invocation, _) =>
                !Discarded(invocation)
                    ? [Diagnostic.Create(Descriptors.s_displayModeOverride, invocation.Syntax.GetLocation(), invocation.Syntax)]
                    : [])]
            : [];
}

public sealed class MacGuardRule() : RuleSource(Descriptors.s_macGuard) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? supported = types.GetOrCreateTypeByMetadataName("System.Runtime.Versioning.SupportedOSPlatformAttribute");
        INamedTypeSymbol? unsupported = types.GetOrCreateTypeByMetadataName("System.Runtime.Versioning.UnsupportedOSPlatformAttribute");
        INamedTypeSymbol? system = types.Resolved(typeof(OperatingSystem));
        ImmutableArray<ISymbol> opens = Declared(compilation,
            "M:Rhino.RhinoDoc.Open(System.String,System.Boolean@)", "M:Rhino.RhinoDoc.OpenInteractive(System.String,System.Boolean@)");
        ImmutableArray<(ISymbol Member, string Fact, string Remedy)> failures = [
            .. from member in host.NamedViewTable?.GetMembers("RestoreWithAspectRatio") ?? []
            select (member, "asserts and aborts Rhino when a docked target's aspect differs from its named view's", "guard it with `!OperatingSystem.IsMacOS()`"),
            .. from member in host.RhinoView?.GetMembers("Floating") ?? []
            select (member, "destroys a floated view in place of docking it", "guard it with `!OperatingSystem.IsMacOS()`"),
            .. from member in compilation.GetEntryPoint(CancellationToken.None) is null ? Members(types.GetOrCreateTypeByMetadataName("System.Environment"), "GetCommandLineArgs") : []
            select (member, "returns only Rhino's .NET startup assembly", "read `NSProcessInfo.ProcessInfo.Arguments`"),
            .. from member in opens
            select (member, "can return null before the document window opens", "wait for document readiness before treating null as a failure"),
        ];
        ImmutableDictionary<ISymbol, (string Fact, string Remedy)> broken = failures
            .ToImmutableDictionary(static row => row.Member, static row => (row.Fact, row.Remedy), SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> mac = [.. Members(system, "IsMacOS"), .. host.HostUtils?.GetMembers("RunningOnOSX") ?? []];
        ImmutableArray<ISymbol> others = [
            .. system?.GetMembers().OfType<IMethodSymbol>()
                .Where(static method => method is { IsStatic: true, Parameters.IsEmpty: true, ReturnType.SpecialType: SpecialType.System_Boolean }).Except(mac, SymbolEqualityComparer.Default) ?? [],
            .. host.HostUtils?.GetMembers("RunningOnWindows") ?? [],
        ];
        ControlFlow flow = ControlFlow.For(compilation);
        static bool Mac(AttributeData mark)
            => mark.ConstructorArguments is [{ Value: string platform }]
            && (platform.StartsWith("macos", StringComparison.OrdinalIgnoreCase) || platform.StartsWith("osx", StringComparison.OrdinalIgnoreCase));
        bool Excluding(ISymbol container)
            => container.GetAttributes() is var marks
            && (marks.Any(mark => Same(mark.AttributeClass, unsupported) && mark.ConstructorArguments is [{ Value: string platform }]
                    && (string.Equals(platform, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(platform, "osx", StringComparison.OrdinalIgnoreCase)))
                || (marks.Where(mark => Same(mark.AttributeClass, supported)).ToImmutableArray() is { IsEmpty: false } allowed && !allowed.Any(Mac)));
        bool Breaks(IOperation operation, CancellationToken token)
            => operation is not IPropertyReferenceOperation
            || (operation.Parent is ISimpleAssignmentOperation { Target: var target, Value: var value } && target == operation
                && flow.Origins(ControlFlow.At(value), token) is { IsEmpty: false } origins && origins.All(static origin => origin.Operation.ConstantValue is { HasValue: true, Value: false }));
        bool Failed(IOperation operation)
            => Consumer(operation) is ICoalesceOperation { Value: var opened, WhenNull: var absent } && Stripped(opened) == operation && Stripped(absent) is IThrowOperation;
        return host.RhinoView is null ? [] : [new Rule.Members<IOperation>([.. broken.Keys], (operation, analysis) =>
            Target(operation) is { } member && broken.TryGetValue(member.OriginalDefinition, out (string Fact, string Remedy) row)
            && (operation is IPropertyReferenceOperation { Parent: { } assignment } ? assignment : operation) is var site
            && (!Among(member, opens) || Failed(operation))
            && !Containers(analysis.ContainingSymbol).Any(Excluding)
            && Breaks(operation, analysis.CancellationToken)
            && !flow.Guarded(site, (condition, holds) => HostConditions.Implies(flow, condition, holds,
                (test, held) => (held && Among(test, others)) || (!held && Among(test, mac)),
                analysis.CancellationToken), analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.s_macGuard, site.Syntax.GetLocation(), site.Syntax, row.Fact, row.Remedy)]
                : [])];
    }
}

public sealed class DiscardedUndoSerialRule() : RuleSource(Descriptors.s_discardedUndoSerial) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
        => Members(HostTypes.For(compilation).RhinoDoc, "BeginUndoRecord").Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_String }]).ToImmutableArray()
            is { IsEmpty: false } begins
            ? [new Rule.Members<IInvocationOperation>([.. begins], static (call, _) =>
                Discarded(call)
                    ? [Diagnostic.Create(Descriptors.s_discardedUndoSerial, call.Syntax.GetLocation(), call.Syntax)]
                    : [])]
            : [];
}

public sealed class EmptyStringDeleteRule() : RuleSource(Descriptors.s_emptyStringDelete) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<ISymbol> empty = Declared(compilation, "F:System.String.Empty");
        ControlFlow flow = ControlFlow.For(compilation);
        return HostTypes.For(compilation).StringTables.SelectMany(static table => Members(table, "SetString"))
            .Where(static method => method.Parameters is [_, _] or [_, _, _] && method.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_String)).ToImmutableArray()
            is { IsEmpty: false } writes
            ? [new Rule.Members<IInvocationOperation>([.. writes], (call, analysis) =>
                call.Instance is { } table
                && call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == call.TargetMethod.Parameters.Length - 1) is { Value: var value }
                && flow.Origins(ControlFlow.At(value), analysis.CancellationToken) is { IsEmpty: false } origins && origins.All(origin => origin.Operation switch {
                    { ConstantValue: { HasValue: true, Value: null or "" } } => true,
                    IFieldReferenceOperation { Field: var field } => Among(field, empty),
                    _ => false,
                })
                && Edit.Call(table, "Delete", [.. Enumerable.Range(0, call.TargetMethod.Parameters.Length - 1).Select(at => Argument(call, at)!)]) is var deleted
                    ? [Edit.Report(Descriptors.s_emptyStringDelete, call.Syntax.GetLocation(),
                        [.. new[] { Consumer(call) }.OfType<IExpressionStatementOperation>().Select(_ => (call.Syntax.GetLocation(), deleted))], table.Syntax, value.Syntax)]
                    : [])]
            : [];
    }
}

public sealed class LoadProtectionBesideOutRule() : RuleSource(Descriptors.s_loadProtectionBesideOut) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        static ISymbol? Held(IOperation value)
            => Stripped(value) switch {
                IDeclarationExpressionOperation { Expression: ILocalReferenceOperation { Local: var local } } => local,
                IMemberReferenceOperation { Member: var member } => member,
                var held => Variable(held),
            };
        static bool Presence(IOperation call)
            => Ancestor<IConditionalAccessOperation>(call, static _ => true) is { } access && Consumer(access) switch {
                IBinaryOperation { LeftOperand: var left, RightOperand: var right } => Stripped(left).ConstantValue is { HasValue: true, Value: null } || Stripped(right).ConstantValue is { HasValue: true, Value: null },
                IIsPatternOperation { Pattern: var pattern } => Absent(pattern),
                _ => false,
            };
        static bool Absent(IPatternOperation pattern)
            => pattern switch {
                INegatedPatternOperation { Pattern: var negated } => Absent(negated),
                IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } => true,
                IRecursivePatternOperation { PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true } => true,
                _ => false,
            };
        HostTypes host = HostTypes.For(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        static bool Read(IOperation read) => Consumer(read) is not ISimpleAssignmentOperation { Target: var target } || target != read;
        return Members(host.PlugInInfo, "IsLoadProtected").Concat(Members(host.PlugIn, "GetLoadProtection"))
            .Where(static method => method.Parameters is [.., { RefKind: RefKind.Out, Type.SpecialType: SpecialType.System_Boolean }]).ToImmutableArray() is { IsEmpty: false } protections
            ? [new Rule.Members<IInvocationOperation>([.. protections], (call, analysis) =>
                !Discarded(call) && !Presence(call)
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is { } silent && Held(silent.Value) is { } held
                && Extent(call).Descendants().Any(read => read != silent.Value && Read(read) && Same(Held(read), held) && (read switch {
                    ILocalReferenceOperation { IsDeclaration: false } or IParameterReferenceOperation =>
                        flow.Origins(ControlFlow.At(read), analysis.CancellationToken).Any(origin => origin.Originates(ControlFlow.At(silent), analysis.CancellationToken)),
                    IMemberReferenceOperation => flow.Precedes(call, read, read, analysis.CancellationToken),
                    _ => false,
                }))
                    ? [Diagnostic.Create(Descriptors.s_loadProtectionBesideOut, call.Syntax.GetLocation(), call.TargetMethod.Name, held.Name)]
                    : [])]
            : [];
    }
}

public sealed class LoadedPlugInIdRule() : RuleSource(Descriptors.s_loadedPlugInId) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<ISymbol> loads = Declared(compilation, "M:Rhino.PlugIns.PlugIn.LoadPlugIn(System.String,System.Guid@)");
        ImmutableArray<ISymbol> successes = Declared(compilation, "F:Rhino.PlugIns.LoadPlugInResult.Success", "F:Rhino.PlugIns.LoadPlugInResult.SuccessAlreadyLoaded");
        ImmutableArray<ISymbol> empty = Declared(compilation, "F:System.Guid.Empty");
        INamedTypeSymbol? guid = WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(Guid));
        INamedTypeSymbol? fin = LanguageExtTypes.For(compilation).Fin;
        ControlFlow flow = ControlFlow.For(compilation);

        bool Success(IOperation value) => Stripped(value) is IFieldReferenceOperation field && Among(field.Field, successes);
        bool Empty(IOperation value) => Stripped(value) is IDefaultValueOperation || (Stripped(value) is IFieldReferenceOperation field && Among(field.Field, empty));
        bool Returned(IOperation read) => Chain(read, value => Consumer(value) switch {
            IConversionOperation { IsImplicit: true, OperatorMethod.ContainingType: { } declaring } wrapped when Same(declaring.OriginalDefinition, fin) => wrapped,
            IConditionalOperation { Type: not null } choice when Stripped(choice.Condition) != value => choice,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when Stripped(arm.Value) == value => expression,
            _ => null,
        }).Last() is var result && Consumer(result) is IReturnOperation;

        return loads.IsEmpty || successes.IsEmpty || guid is null ? [] : [new Rule.Operations<ILocalReferenceOperation>([OperationKind.LocalReference], (read, analysis) => {
            CancellationToken token = analysis.CancellationToken;
            return !read.IsDeclaration && Same(read.Type, guid) && Returned(read)
                && flow.Origins(ControlFlow.At(read), token) is [{ Operation: IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation load } } output]
                && Among(load.TargetMethod, loads)
                && flow.Guarded(read, (condition, holds) => Compares(condition, value => From(value, load), Success, holds), token)
                && !flow.Guarded(read, (condition, holds) => Compares(condition, value => From(value, output.Operation), Empty, !holds), token)
                    ? [Diagnostic.Create(Descriptors.s_loadedPlugInId, read.Syntax.GetLocation(), read.Local.Name)]
                    : [];

            bool From(ControlFlow.Value value, IOperation source)
                => flow.Origins(value, token) is { IsEmpty: false } origins
                    && origins.All(origin => origin.Originates(ControlFlow.At(source), token));
        })];

        static bool Compares(ControlFlow.Value condition, Func<ControlFlow.Value, bool> input, Func<IOperation, bool> expected, bool equals)
            => condition.Operation switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, Operand: var operand } => Compares(condition.With(operand), input, expected, !equals),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                    => (comparison.OperatorKind is BinaryOperatorKind.Equals) == equals
                        && ((expected(left) && input(condition.With(right))) || (expected(right) && input(condition.With(left)))),
                IIsPatternOperation { Value: var tested, Pattern: var pattern } => input(condition.With(tested)) && Matches(pattern, expected, equals),
                _ => false,
            };

        static bool Matches(IPatternOperation pattern, Func<IOperation, bool> expected, bool equals) => pattern switch {
            IConstantPatternOperation { Value: var value } => equals && expected(value),
            INegatedPatternOperation { Pattern: var negated } => Matches(negated, expected, !equals),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when equals => Matches(either.LeftPattern, expected, equals) && Matches(either.RightPattern, expected, equals),
            _ => false,
        };
    }
}

public sealed class RenderChangeRule() : RuleSource(Descriptors.s_renderChange) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        LanguageExtTypes effects = LanguageExtTypes.For(compilation);
        ImmutableArray<IMethodSymbol> lifts = Members(effects.IOModule, "lift");
        ImmutableArray<IMethodSymbol> finalizers = Members(effects.IO, "Finally");
        ImmutableArray<IMethodSymbol> shifts = Members(types.GetOrCreateTypeByMetadataName("LanguageExt.IOExtensions"), WellKnownMemberNames.RightShiftOperatorName);
        ImmutableArray<INamedTypeSymbol> changeOwners = types.Present(
            "Rhino.Render.RenderContent", "Rhino.Render.RenderMaterialTable", "Rhino.Render.RenderEnvironmentTable", "Rhino.Render.RenderTextureTable",
            "Rhino.Render.DocumentOrFreeFloatingBase", "Rhino.Render.PostEffects.PostEffect");
        ImmutableArray<IMethodSymbol> begins = [.. changeOwners.SelectMany(static owner => Members(owner, "BeginChange"))];
        ImmutableArray<IMethodSymbol> ends = [.. changeOwners.SelectMany(static owner => Members(owner, "EndChange"))];
        ControlFlow flow = ControlFlow.For(compilation);

        return begins.IsEmpty || ends.IsEmpty || lifts.IsEmpty || finalizers.IsEmpty || shifts.IsEmpty ? [] : [new Rule.Operations<IBinaryOperation>([OperationKind.Binary], (sequence, analysis) =>
            sequence.OperatorKind is BinaryOperatorKind.RightShift && Among(sequence.OperatorMethod, shifts)
                ? from begin in Lifted(sequence.LeftOperand, sequence.SemanticModel, analysis.CancellationToken)
                  where Among(begin, begins)
                  from assumed in flow.Origins(ControlFlow.At(sequence.RightOperand), analysis.CancellationToken).Select(static origin => origin.Operation).OfType<IInvocationOperation>()
                  where Among(assumed.TargetMethod, finalizers)
                  from cleanup in assumed.Arguments
                  from end in Lifted(cleanup.Value, sequence.SemanticModel, analysis.CancellationToken)
                  where Among(end, ends)
                  select Diagnostic.Create(Descriptors.s_renderChange, assumed.Syntax.GetLocation(), Label(begin), Label(end))
                : [])];

        IEnumerable<IMethodSymbol> Lifted(IOperation source, SemanticModel? model, CancellationToken token)
            => from call in flow.Origins(ControlFlow.At(source), token).Select(static origin => origin.Operation).OfType<IInvocationOperation>()
               where call.Arguments.Length is 1 && Among(call.TargetMethod, lifts)
               let original = call.SemanticModel is not null ? call : model?.GetOperation(call.Syntax, token) as IInvocationOperation
               from method in original is null ? [] : Stripped(original.Arguments[0].Value) switch {
                   IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method } } => [method],
                   IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } } when Sole(body) is IInvocationOperation held => [held.TargetMethod],
                   _ => Enumerable.Empty<IMethodSymbol>(),
               }
               select method;
    }
}

public sealed class LocationBeforeTwoPointRule() : RuleSource(Descriptors.s_locationBeforeTwoPoint) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<INamedTypeSymbol> viewports = HostTypes.For(compilation).Viewports;
        ImmutableArray<IMethodSymbol> locations = [.. viewports.SelectMany(static viewport => Members(viewport, "SetCameraLocation", "SetCameraLocations"))];
        ControlFlow flow = ControlFlow.For(compilation);
        RhinoReceivers receivers = new(flow, Declared(compilation, "P:Rhino.Display.RhinoView.MainViewport"));
        bool Locates(ControlFlow.Value value, ControlFlow.Value camera, CancellationToken token)
            => value.Operation is IInvocationOperation { Instance: { } aimed } call && Among(call.TargetMethod, locations)
                && receivers.Matches(camera, value.With(aimed), token);
        bool Permitted(ControlFlow.Value condition, bool taken, ControlFlow.Value projected, CancellationToken token)
            => condition.Operation is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not } negated
                ? Permitted(condition.With(negated.Operand), !taken, projected, token)
                : taken || flow.Origins(condition, token) is not { IsEmpty: false } definitions || definitions.Any(definition => !definition.Originates(projected, token));
        bool Lost(IInvocationOperation projection, CancellationToken token)
            => flow.Positions(projection, token).Any(position =>
                position.Value is { Operation: IInvocationOperation { Instance: { } camera }, Context: { } point }
                && point.Scope.Reaches([(point.State, position.Before)], (state, before) => {
                    bool located = point.Scope.Events[point.Scope.States[state].Block].Take(before)
                        .Any(value => Locates(new ControlFlow.Value(value, (point.Scope, state)), position.Value.With(camera), token));
                    return (located || !point.Scope.Predecessors.Contains(state), located);
                }, token).ToImmutableArray() is { IsEmpty: false } history && history.All(static located => located)
                && point.Scope.Ends(point.State, position.Before + 1, value => Locates(value, position.Value.With(camera), token),
                    (condition, taken) => Permitted(condition, taken, position.Value, token), token).Contains(ControlFlow.Scope.PathEnd.Escaped));

        return viewports.SelectMany(static viewport => Members(viewport, "ChangeToTwoPointPerspectiveProjection")).ToImmutableArray() is { IsEmpty: false } projections
            ? [new Rule.Members<IInvocationOperation>([.. projections], (call, analysis) =>
                call.Instance is { } camera && Lost(call, analysis.CancellationToken)
                    ? [Diagnostic.Create(Descriptors.s_locationBeforeTwoPoint, call.Syntax.GetLocation(), camera.Syntax)]
                    : [])]
            : [];
    }
}

public sealed class SingleFailureCodeRule() : RuleSource(Descriptors.s_singleFailureCode) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<IMethodSymbol> coded = Members(HostTypes.For(compilation).Mesh, "CollapseFacesByEdgeLength");
        ControlFlow flow = ControlFlow.For(compilation);
        static IOperation? Code(IOperation value) => Stripped(value) is { ConstantValue: { HasValue: true, Value: -1 or -2 } } code ? code : null;
        static (IOperation? Status, IOperation? Code, bool Equality) Comparison(IOperation operation) => Stripped(operation) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                => Code(right) is { } negative ? (left, negative, comparison.OperatorKind is BinaryOperatorKind.Equals)
                    : (right, Code(left), comparison.OperatorKind is BinaryOperatorKind.Equals),
            IIsPatternOperation { Value: var status, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation { Value: var constant } } } => (status, Code(constant), false),
            IIsPatternOperation { Value: var status, Pattern: IConstantPatternOperation { Value: var constant } } => (status, Code(constant), true),
            _ => default,
        };
        bool CoversBoth(IOperation operation, IOperation code, bool equality, ImmutableArray<ControlFlow.Value> origins, CancellationToken token)
            => Consumer(operation) is IBinaryOperation joined && (joined.OperatorKind, equality) is (BinaryOperatorKind.ConditionalOr, true) or (BinaryOperatorKind.ConditionalAnd, false)
                && Comparison(Stripped(joined.LeftOperand) == operation ? joined.RightOperand : joined.LeftOperand) is ( { } other, { } second, var alsoEqual)
                && equality == alsoEqual && !Equals(code.ConstantValue.Value, second.ConstantValue.Value)
                && flow.Origins(ControlFlow.At(other), token).SequenceEqual(origins);
        return coded.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.Binary, OperationKind.IsPattern], (operation, analysis) =>
            Comparison(operation) is ({ } tested, { } code, var equality)
            && flow.Origins(ControlFlow.At(tested), analysis.CancellationToken) is [{ Operation: IInvocationOperation call }, ..] origins
            && origins.All(origin => origin.Operation is IInvocationOperation candidate && Among(candidate.TargetMethod, coded))
            && !CoversBoth(operation, code, equality, origins, analysis.CancellationToken)
            && (equality ? "<" : ">=") is var sign
                ? [Edit.Report(Descriptors.s_singleFailureCode, operation.Syntax.GetLocation(),
                    $"{tested} {sign} 0", call.TargetMethod.Name, code.Syntax)]
                : [])];
    }
}

public sealed class UnclearedObjectEffectRule() : RuleSource(Descriptors.s_unclearedObjectEffect) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<ISymbol> attributes = Declared(compilation, "P:Rhino.Display.DisplayPipeline.DisplayPipelineAttributes");
        ControlFlow flow = ControlFlow.For(compilation);
        RhinoReceivers receivers = new(flow, [.. attributes, .. Declared(compilation, "P:Rhino.Display.DrawEventArgs.Display")]);
        ImmutableArray<IMethodSymbol> effects = Members(host.DisplayPipelineAttributes, "SetColorFadeEffect", "SetDitherTransparencyEffect", "SetDiagonalHatchEffect");
        ImmutableArray<IMethodSymbol> snapshots = Members(host.DisplayPipelineAttributes, "GetColorFadeEffect", "GetDitherTransparencyEffect", "GetDiagonalHatchEffect");
        static IOperation? Amount(IInvocationOperation call)
            => call.Arguments.FirstOrDefault(argument => Same(argument.Parameter, call.TargetMethod.Parameters.FirstOrDefault(static parameter => parameter.Type.SpecialType is SpecialType.System_Single)))?.Value;
        bool AmountIs(ControlFlow.Value value, Func<float, bool> accepted, CancellationToken token)
            => flow.Origins(value, token) is { IsEmpty: false } origins
                && origins.All(origin => origin.Operation.ConstantValue is { HasValue: true, Value: float amount } && accepted(amount));
        bool Saved(ControlFlow.Value reset, IInvocationOperation write, ControlFlow.Value receiver, (ControlFlow.Scope Scope, int State) point, int before, CancellationToken token)
            => snapshots.FirstOrDefault(known => known.Name.AsSpan(3).SequenceEqual(write.TargetMethod.Name.AsSpan(3))) is { } getter
                && (from argument in write.Arguments
                    from origin in flow.Origins(reset.With(argument.Value), token).DefaultIfEmpty(reset)
                    select origin.Operation switch {
                        IInvocationOperation reading when Same(reading.TargetMethod, getter) => origin,
                        IArgumentOperation { Parameter: { RefKind: RefKind.Out, Ordinal: var ordinal }, Parent: IInvocationOperation reading }
                            when argument.Parameter?.Ordinal == ordinal && Same(reading.TargetMethod, getter) => origin.With(reading),
                        _ => null,
                    }).Distinct().ToImmutableArray() is [{ Operation: IInvocationOperation { Instance: { } held } read, Context: { } at } snapshot]
                    && at.Scope == point.Scope && receivers.Matches(receiver, snapshot.With(held), token)
                    && point.Scope.Reaches([(point.State, before)], (state, preceding) => {
                        bool captured = state == at.State && point.Scope.Events[point.Scope.States[state].Block].Take(preceding).Contains(read);
                        return (captured || !point.Scope.Predecessors.Contains(state), captured);
                    }, token).All(static captured => captured);
        bool Leaks(IInvocationOperation call, CancellationToken token)
            => flow.Positions(call, token).Any(position =>
                position.Value is { Operation: IInvocationOperation { Instance: { } receiver } enable, Context: { } point }
                && flow.Origins(position.Value.With(receiver), token) is [var source] && Among(Target(source.Operation), attributes)
                && Amount(enable) is { } amount && flow.Origins(position.Value.With(amount), token) is var amounts
                && amounts.Count(static origin => origin.Operation.ConstantValue is { HasValue: true, Value: float strength } && strength > 0f) is var positive
                && positive > 0 && point.Scope.Ends(point.State, position.Before + 1, reset => reset.Operation is IInvocationOperation { Instance: { } other } write
                        && Same(write.TargetMethod, call.TargetMethod) && Amount(write) is { } cleared
                        && receivers.Matches(position.Value.With(receiver), reset.With(other), token)
                        && (AmountIs(reset.With(cleared), static value => value <= 0f, token) || Saved(reset, write, position.Value.With(receiver), point, position.Before, token)),
                    static (_, _) => true, token).ToImmutableHashSet() is var outcomes
                && outcomes.Contains(ControlFlow.Scope.PathEnd.Escaped) && (positive == amounts.Length || !outcomes.Contains(ControlFlow.Scope.PathEnd.Closed)));

        bool Drawing(IInvocationOperation call, ISymbol owner)
            => (Ancestor<IOperation>(call, static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation function => function.Symbol,
                ILocalFunctionOperation function => function.Symbol,
                _ => owner as IMethodSymbol,
            }) is { Parameters: var parameters } && parameters.Any(parameter => host.Draws.Any(draw => Derives(parameter.Type, draw)));
        return effects.IsEmpty || attributes.IsEmpty || host.Draws.IsEmpty ? [] : [new Rule.Members<IInvocationOperation>([.. effects], (call, analysis) =>
            Drawing(call, analysis.ContainingSymbol) && call.Instance is { } receiver && Amount(call) is { } amount
            && Leaks(call, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.s_unclearedObjectEffect, call.Syntax.GetLocation(), receiver.Syntax, call.TargetMethod.Name, amount.Syntax)]
                : [])];
    }
}

public sealed class ForeignInstanceIndexRule() : RuleSource(Descriptors.s_foreignInstanceIndex) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<ISymbol> indices = Declared(compilation, "P:Rhino.DocObjects.InstanceDefinition.Index");
        ImmutableArray<ISymbol> serials = Declared(compilation, "P:Rhino.RhinoDoc.RuntimeSerialNumber");
        ImmutableArray<IMethodSymbol> opened = Members(host.RhinoDoc, "CreateHeadless", "OpenHeadless");
        ControlFlow flow = ControlFlow.For(compilation);
        RhinoReceivers receivers = new(flow, []);
        ControlFlow.Value? Document(ControlFlow.Value table, IPropertySymbol property, CancellationToken token)
            => flow.Origins(table, token) is [var bound] && bound.Operation is IPropertyReferenceOperation { Instance: { } document, Property: var read } && Same(read, property)
                ? bound.With(document)
                : null;
        bool Different(ControlFlow.Value condition, bool holds, ControlFlow.Value a, ControlFlow.Value b, CancellationToken token)
            => flow.Origins(condition, token) is { IsEmpty: false } origins && origins.All(origin => origin.Operation switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not } negated => Different(origin.With(negated.Operand), !holds, a, b, token),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } comparison
                    when (comparison.OperatorKind is BinaryOperatorKind.NotEquals) == holds
                    => SerialOwner(origin.With(comparison.LeftOperand), token) is { } left && SerialOwner(origin.With(comparison.RightOperand), token) is { } right
                        && ((receivers.Matches(a, left, token) && receivers.Matches(b, right, token))
                            || (receivers.Matches(a, right, token) && receivers.Matches(b, left, token))),
                _ => false,
            });
        ControlFlow.Value? SerialOwner(ControlFlow.Value serial, CancellationToken token)
            => flow.Origins(serial, token) is [var definition] && definition.Operation is IPropertyReferenceOperation { Instance: { } owner } property
                && Among(property.Property, serials) ? definition.With(owner) : null;
        bool Distinct(ControlFlow.Value a, ControlFlow.Value b, IInvocationOperation placement, CancellationToken token)
            => ((flow.Origins(a, token), flow.Origins(b, token)) is ([var left], [var right])
                && left.Operation is IInvocationOperation first && right.Operation is IInvocationOperation second
                && Among(first.TargetMethod, opened) && Among(second.TargetMethod, opened) && first.Syntax != second.Syntax)
                || flow.Guarded(placement, (condition, holds) => Different(condition, holds, a, b, token), token);

        return host.RhinoDoc is { } document && document.GetMembers("Objects") is [IPropertySymbol { Type: INamedTypeSymbol objects } destination, ..]
            && document.GetMembers("InstanceDefinitions") is [IPropertySymbol { Type: INamedTypeSymbol definitions } owner, ..]
            && Members(objects, "AddInstanceObject") is { IsEmpty: false } placements
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) => {
                CancellationToken token = analysis.CancellationToken;
                return Among(call.TargetMethod, placements) && flow.Positions(call, token).Any(position =>
                    position.Value.Operation is IInvocationOperation { Instance: { } table } placed
                    && Argument(placed, 0) is { } raw
                    && flow.Origins(position.Value.With(raw), token) is [var slot]
                    && slot.Operation is IPropertyReferenceOperation { Instance: { } definition } index && Among(index.Property, indices)
                    && flow.Origins(slot.With(definition), token) is [var source]
                    && (source.Operation switch {
                        IInvocationOperation { Instance: { } selected } found when Same(found.TargetMethod.ContainingType, definitions) => selected,
                        IPropertyReferenceOperation { Instance: { } selected, Property.IsIndexer: true } row when Same(row.Property.ContainingType, definitions) => selected,
                        _ => null,
                    }) is { } rows
                    && Document(source.With(rows), owner, token) is { } a
                    && Document(position.Value.With(table), destination, token) is { } b
                    && Distinct(a, b, call, token))
                        ? [Diagnostic.Create(Descriptors.s_foreignInstanceIndex, call.Syntax.GetLocation(), call.Syntax)]
                        : [];
            })]
            : [];
    }
}

public sealed class DroppedGeometryRule() : RuleSource(Descriptors.s_droppedGeometry) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
        => HostTypes.For(compilation).Geometry is { } geometry ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
            call is { TargetMethod: { ReturnType.SpecialType: SpecialType.System_Boolean } method } && Containers(method).Any(space => Same(space, geometry)) && Discarded(call)
            && (from argument in call.Arguments
                where argument.Parameter is { RefKind: RefKind.Out, Type: { IsValueType: true, SpecialType: not SpecialType.System_Boolean } }
                let written = argument.Value is IDeclarationExpressionOperation declared ? declared.Expression : argument.Value
                where Variable(written) is { } held && References(call, held).Any(read => read.Syntax.SpanStart >= call.Syntax.Span.End && !Written(read))
                select Variable(written)).FirstOrDefault() is { } result
                ? [Diagnostic.Create(Descriptors.s_droppedGeometry, call.Syntax.GetLocation(), Label(method), result.Name)]
                : [])] : [];
}

public sealed class UnsetSentinelRule() : RuleSource(Descriptors.s_unsetSentinel) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<ISymbol> scalarMissing = Declared(compilation, "F:Rhino.RhinoMath.UnsetValue", "F:Rhino.RhinoMath.UnsetSingle");
        ImmutableArray<ISymbol> geometryMissing = [
            .. (host.Geometry?.GetTypeMembers() ?? []).Where(static type => type.TypeKind is TypeKind.Struct).SelectMany(static type => type.GetMembers("Unset"))
                .Where(static member => member switch {
                    IPropertySymbol { IsStatic: true, Type: var type } => SymbolEqualityComparer.Default.Equals(type, member.ContainingType),
                    IFieldSymbol { IsStatic: true, Type: var type } => SymbolEqualityComparer.Default.Equals(type, member.ContainingType),
                    _ => false,
                }),
        ];
        ImmutableArray<ISymbol> sentinels = [.. scalarMissing, .. Declared(compilation, "F:Rhino.RhinoMath.UnsetIntIndex"), .. geometryMissing];
        ImmutableArray<ISymbol> validity = [.. scalarMissing, .. geometryMissing.Where(static member => member.ContainingType.GetMembers("IsValid")
            .Concat(member.ContainingType.GetMembers("IsUnset")).Any(static check => check switch {
                IPropertySymbol { IsStatic: false, Type.SpecialType: SpecialType.System_Boolean } => true,
                IMethodSymbol { IsStatic: false, Parameters.IsEmpty: true, ReturnType.SpecialType: SpecialType.System_Boolean } => true,
                _ => false,
            }))];
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<IMethodSymbol> equalities = [
            .. Members(compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. Members(types.Resolved(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. Members(types.Resolved(typeof(IEqualityComparer<>)), nameof(IEqualityComparer<>.Equals)),
        ];
        ImmutableArray<ISymbol> sectionIndices = Declared(compilation, "P:Rhino.DocObjects.SectionStyle.HatchIndex", "P:Rhino.DocObjects.SectionStyle.BoundaryLinetypeIndex");
        ImmutableArray<ISymbol> numberTests = Declared(compilation, "M:System.Double.IsNaN(System.Double)", "M:System.Double.IsFinite(System.Double)", "M:System.Double.IsInfinity(System.Double)");
        ImmutableArray<ISymbol> finiteMissing = Declared(compilation,
            "P:Rhino.Geometry.Interval.Min", "P:Rhino.Geometry.Interval.Max", "M:Rhino.Geometry.Interval.ParameterAt(System.Double)", "M:Rhino.Geometry.Interval.NormalizedParameterAt(System.Double)",
            "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)", "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d,Rhino.Geometry.Plane)",
            "M:Rhino.Geometry.Arc.ClosestParameter(Rhino.Geometry.Point3d)", "P:Rhino.Geometry.Box.Area", "P:Rhino.Geometry.Box.Volume");
        ImmutableArray<ISymbol> progress = Declared(compilation, "M:Rhino.UI.StatusBar.UpdateProgressMeter(System.UInt32,System.String,System.Int32,System.Boolean)");
        ImmutableArray<IMethodSymbol> defaults = Members(LanguageExtTypes.For(compilation).Option, "IfNone");
        ControlFlow flow = ControlFlow.For(compilation);
        bool Encoded(IOperation sentinel, ISymbol owner)
            => Chain(sentinel, value => Consumer(value) switch {
                IConditionalOperation { Type: not null } conditional => conditional,
                ICoalesceOperation coalesce => coalesce,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choices } => choices,
                IArgumentOperation { Parent: IInvocationOperation call } when Among(call.TargetMethod, defaults) => call,
                _ => null,
            }).Last() is var supplied && (supplied, Consumer(supplied)) switch {
                (IInvocationOperation { Instance: IParameterReferenceOperation receiver }, IReturnOperation) when Among(Target(supplied), defaults)
                    && owner is IMethodSymbol { Parameters: [var input], ReturnType: var output } =>
                        Same(receiver.Parameter, input) && Same(output, sentinel.Type),
                (_, _) when sentinel.Type?.SpecialType is not SpecialType.System_Int32 => false,
                (_, IArgumentOperation { Parameter.Ordinal: 2, Parent: IInvocationOperation called }) => Among(called.TargetMethod, progress),
                (_, ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target }) => Among(target.Property, sectionIndices),
                _ => false,
            };

        bool Equality(ISymbol member) => Among(member, equalities);
        ISymbol? Sentinel(IOperation reference, CancellationToken token) => reference switch {
            IMemberReferenceOperation member when Among(member.Member, sentinels) => member.Member,
            ILocalReferenceOperation { IsDeclaration: false } when flow.Origins(ControlFlow.At(reference), token) is [var origin]
                && origin.Operation is IMemberReferenceOperation member && Among(member.Member, sentinels) => member.Member,
            _ => null,
        };
        return sentinels.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.LocalReference], (reference, analysis) =>
            Consumer(reference) is var consumer && (consumer switch {
                IParameterInitializerOperation => ("a parameter default", false),
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } when Among(method, defaults) => ("a fallback", false),
                ICoalesceOperation { WhenNull: var fallback } when Stripped(fallback) == Stripped(reference) => ("a fallback", false),
                IConditionalOperation { Type: not null } or ISwitchExpressionArmOperation => ("a fallback", false),
                IConstantPatternOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } => ("an equality test", true),
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } when Fulfills(method, Equality) => ("an equality test", true),
                IInvocationOperation { TargetMethod: var method } when Fulfills(method, Equality) => ("an equality test", true),
                _ => default,
            }) is ({ } use, var checksValidity) && Sentinel(reference, analysis.CancellationToken) is { } member
            && (!checksValidity || Among(member, validity)) && !Encoded(reference, analysis.ContainingSymbol)
            && ((consumer is IConstantPatternOperation ? Ancestor<IIsPatternOperation>(consumer, static _ => true) : null)?.Syntax
                ?? consumer?.Syntax ?? reference.Syntax) is var site
                ? [Diagnostic.Create(Descriptors.s_unsetSentinel, reference.Syntax.GetLocation(), site, Label(member), use)]
                : []),
            new Rule.Members<IInvocationOperation>(numberTests, (call, analysis) => call.Arguments is [{ Value: var tested }]
                && flow.Origins(ControlFlow.At(tested), analysis.CancellationToken).Select(static origin => Target(origin.Operation)).FirstOrDefault(member => Among(member, finiteMissing)) is { } missing
                    ? [Diagnostic.Create(Descriptors.s_unsetSentinel, call.Syntax.GetLocation(), call.Syntax, Label(missing), "an ordinary number")]
                    : [])];
    }
}
