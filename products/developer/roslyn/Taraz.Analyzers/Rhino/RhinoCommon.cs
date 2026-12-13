using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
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
        RhinoMath = types.GetOrCreateTypeByMetadataName("Rhino.RhinoMath");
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

    internal INamedTypeSymbol? RhinoMath { get; }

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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentAnalyzer() : RuleAnalyzer(Descriptors.ActiveDocument) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<IAssemblySymbol> hosts = [.. new[] { host.RhinoDoc?.ContainingAssembly, host.Component?.ContainingAssembly }.OfType<IAssemblySymbol>()];
        bool Hosted(ISymbol member) => hosts.Any(held => Same(member.ContainingAssembly, held));
        static bool Compared(IOperation operation)
            => Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IConversionOperation or IConditionalAccessOperation or IMemberReferenceOperation))
                is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals };
        return host.RhinoDoc is { } document && document.GetMembers("ActiveDoc") is [IPropertySymbol active, ..]
            ? [new Rule.Operations<IPropertyReferenceOperation>([OperationKind.PropertyReference], (reference, analysis) =>
                analysis.ContainingSymbol is IMethodSymbol owner && Same(reference.Property, active) && !Compared(reference)
                && Ancestor<IOperation>(reference, static held => held is INameOfOperation or IAnonymousFunctionOperation or ILocalFunctionOperation) is null
                && Fulfills(owner, Hosted) && owner.Parameters.FirstOrDefault(parameter => Same(parameter.Type, document)) is { } given
                    ? [Diagnostic.Create(Descriptors.ActiveDocument, reference.Syntax.GetLocation(), given.Name)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptRunnerAnalyzer() : RuleAnalyzer(Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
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
                            IEnumerable<IInvocationOperation> calls = graph.Operations(method).OfType<IInvocationOperation>();
                            return (calls.SelectMany(graph.Invoked), calls.Where(call => Among(call.TargetMethod, scripts)));
                        }, depthFirst: false, analysis.CancellationToken);
                    global::System.Collections.Immutable.ImmutableArray<(global::Microsoft.CodeAnalysis.SyntaxNode Syntax, global::Microsoft.CodeAnalysis.Diagnostic Diagnostic)> watched = (from watcher in watchers
                                   from handler in ledger.Cases<IMethodSymbol>(watcher)
                                   from call in Executed(handler)
                                   select (call.Syntax, Diagnostic: Diagnostic.Create(Descriptors.ScriptInEventWatcher, call.Syntax.GetLocation(), Label(watcher))))
                        .GroupBy(static finding => finding.Syntax).Select(static group => group.First()).ToImmutableArray();
                    return watched.Select(static finding => finding.Diagnostic).Concat(
                        from implementation in CallGraph.Implementations(compilation.Assembly.GlobalNamespace, entry, [.. ledger.Cases<IMethodSymbol>(entry)], analysis.CancellationToken)
                        where Bases(implementation.Type).Select(held => Marked(held, host.CommandStyle)).FirstOrDefault(static style => style is not null)
                            is not { ConstructorArguments: [{ Value: int styles }] } || (styles & runner) is 0
                        from call in Executed(implementation.Method)
                        where !watched.Any(finding => finding.Syntax == call.Syntax)
                        select Diagnostic.Create(Descriptors.ScriptRunner, call.Syntax.GetLocation(), implementation.Type.Name));
                })]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisplayModeOverrideAnalyzer() : RuleAnalyzer(Descriptors.DisplayModeOverride) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation)
        => Members(HostTypes.For(compilation).ObjectAttributes, "SetDisplayModeOverride") is { IsEmpty: false } overrides
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (invocation, _) =>
                Among(invocation.TargetMethod, overrides) && Consumer(invocation) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation })
                    ? [Diagnostic.Create(Descriptors.DisplayModeOverride, invocation.Syntax.GetLocation(), invocation.Syntax)]
                    : [])]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MacGuardAnalyzer() : RuleAnalyzer(Descriptors.MacGuard) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? supported = types.GetOrCreateTypeByMetadataName("System.Runtime.Versioning.SupportedOSPlatformAttribute");
        INamedTypeSymbol? unsupported = types.GetOrCreateTypeByMetadataName("System.Runtime.Versioning.UnsupportedOSPlatformAttribute");
        INamedTypeSymbol? system = types.Resolved(typeof(OperatingSystem));
        ImmutableArray<(ISymbol Member, string Fact, string Remedy)> broken = [
            .. from member in host.NamedViewTable?.GetMembers("RestoreWithAspectRatio") ?? []
            select (member, "asserts and aborts Rhino when a docked target's aspect differs from its named view's", "guard it with `!OperatingSystem.IsMacOS()`"),
            .. from member in host.RhinoView?.GetMembers("Floating") ?? []
            select (member, "destroys a floated view in place of docking it", "guard it with `!OperatingSystem.IsMacOS()`"),
            .. from member in compilation.GetEntryPoint(CancellationToken.None) is null ? Members(types.GetOrCreateTypeByMetadataName("System.Environment"), "GetCommandLineArgs") : []
            select (member, "returns only Rhino's .NET startup assembly", "read `NSProcessInfo.ProcessInfo.Arguments`"),
        ];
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
            && (marks.Any(mark => Same(mark.AttributeClass, unsupported) && Mac(mark))
                || (marks.Where(mark => Same(mark.AttributeClass, supported)).ToImmutableArray() is { IsEmpty: false } allowed && !allowed.Any(Mac)));
        bool Excludes(ControlFlow.Value condition, bool holds, CancellationToken token)
            => ControlFlow.Trace<(ControlFlow.Value Test, bool Holds), bool>([(condition, holds)], current => (current.Test.Operation, Target(current.Test.Operation), current.Holds) switch {
                (IUnaryOperation { OperatorKind: UnaryOperatorKind.Not } negated, _, _) => ([(current.Test.With(negated.Operand), !current.Holds)], []),
                (_, { } test, true) => ([], [Among(test, others)]),
                (_, { } test, false) => ([], [Among(test, mac)]),
                _ when flow.Sources(current.Test, token) is var sources && sources.All(static source => source.HasValue) => (sources.Select(source => (source.Value, current.Holds)), []),
                _ => ([], [false]),
            }, depthFirst: false, token).All(static excluded => excluded);
        return host.RhinoView is null ? [] : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.SimpleAssignment], (operation, analysis) =>
            (operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var written }, Value.ConstantValue: { HasValue: true, Value: false } } ? written : Target(operation)) is { } member
            && broken.FirstOrDefault(row => Same(member, row.Member)) is { Member: not null } row
            && !Containers(analysis.ContainingSymbol).Any(Excluding)
            && !flow.Guarded(operation, (condition, holds) => Excludes(condition, holds, analysis.CancellationToken), analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.MacGuard, operation.Syntax.GetLocation(), operation.Syntax, row.Fact, row.Remedy)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DiscardedUndoSerialAnalyzer() : RuleAnalyzer(Descriptors.DiscardedUndoSerial) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation)
        => Members(HostTypes.For(compilation).RhinoDoc, "BeginUndoRecord").Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_String }]).ToImmutableArray()
            is { IsEmpty: false } begins
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                Among(call.TargetMethod, begins) && Consumer(call) is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }
                    ? [Diagnostic.Create(Descriptors.DiscardedUndoSerial, call.Syntax.GetLocation(), call.Syntax)]
                    : [])]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EmptyStringDeleteAnalyzer() : RuleAnalyzer(Descriptors.EmptyStringDelete) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<ISymbol> empty = [.. compilation.GetSpecialType(SpecialType.System_String).GetMembers().Where(static member => member is IFieldSymbol { IsStatic: true, IsReadOnly: true, Type.SpecialType: SpecialType.System_String })];
        return HostTypes.For(compilation).StringTables.SelectMany(static table => Members(table, "SetString"))
            .Where(static method => method.Parameters is [_, _] or [_, _, _] && method.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_String)).ToImmutableArray()
            is { IsEmpty: false } writes
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                Among(call.TargetMethod, writes) && call.Instance is { } table
                && call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == call.TargetMethod.Parameters.Length - 1) is { Value: var value }
                && Stripped(value) switch {
                    { ConstantValue: { HasValue: true, Value: null or "" } } => true,
                    IFieldReferenceOperation { Field: var field } => Among(field, empty),
                    _ => false,
                }
                    ? [Diagnostic.Create(Descriptors.EmptyStringDelete, call.Syntax.GetLocation(), table.Syntax, value.Syntax)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LoadProtectionBesideOutAnalyzer() : RuleAnalyzer(Descriptors.LoadProtectionBesideOut) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        static ISymbol? Held(IOperation value)
            => Stripped(value) switch {
                IDeclarationExpressionOperation { Expression: ILocalReferenceOperation { Local: var local } } => local,
                IMemberReferenceOperation { Member: var member } => member,
                var held => Variable(held),
            };
        static bool Presence(IOperation call)
            => Ancestor<IConditionalAccessOperation>(call, static _ => true) is { } access && Consumer(access) switch {
                IBinaryOperation { LeftOperand: var left, RightOperand: var right } => Stripped(left).ConstantValue is { HasValue: true, Value: null } || Stripped(right).ConstantValue is { HasValue: true, Value: null },
                IIsPatternOperation => true,
                _ => false,
            };
        HostTypes host = HostTypes.For(compilation);
        return Members(host.PlugInInfo, "IsLoadProtected").Concat(Members(host.PlugIn, "GetLoadProtection"))
            .Where(static method => method.Parameters is [.., { RefKind: RefKind.Out, Type.SpecialType: SpecialType.System_Boolean }]).ToImmutableArray() is { IsEmpty: false } protections
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                Among(call.TargetMethod, protections) && Consumer(call) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }) && !Presence(call)
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is { } silent && Held(silent.Value) is { } held
                && Extent(call).Descendants().Any(read => read != silent.Value && !Chain<IOperation>(read, static operation => operation.Parent).Contains(silent.Value)
                    && read is ILocalReferenceOperation { IsDeclaration: false } or IMemberReferenceOperation && Same(Held(read), held))
                    ? [Diagnostic.Create(Descriptors.LoadProtectionBesideOut, call.Syntax.GetLocation(), call.TargetMethod.Name, held.Name)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LocationBeforeTwoPointAnalyzer() : RuleAnalyzer(Descriptors.LocationBeforeTwoPoint) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<INamedTypeSymbol> viewports = HostTypes.For(compilation).Viewports;
        ImmutableArray<IMethodSymbol> locations = [.. viewports.SelectMany(static viewport => Members(viewport, "SetCameraLocation", "SetCameraLocations"))];
        ControlFlow flow = ControlFlow.For(compilation);
        RhinoReceivers receivers = new(flow, []);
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
                && point.Scope.Escapes(point.State, position.Before + 1, value => Locates(value, position.Value.With(camera), token),
                    (condition, taken) => Permitted(condition, taken, position.Value, token), token));

        return viewports.SelectMany(static viewport => Members(viewport, "ChangeToTwoPointPerspectiveProjection")).ToImmutableArray() is { IsEmpty: false } projections
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
                Among(call.TargetMethod, projections) && call.Instance is { } camera && Lost(call, analysis.CancellationToken)
                    ? [Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, call.Syntax.GetLocation(), camera.Syntax)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleFailureCodeAnalyzer() : RuleAnalyzer(Descriptors.SingleFailureCode) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<IMethodSymbol> coded = Members(HostTypes.For(compilation).Mesh, "CollapseFacesByEdgeLength");
        IInvocationOperation? Coded(IOperation value, CancellationToken token)
            => Stripped(value) switch {
                IInvocationOperation call when Among(call.TargetMethod, coded) => call,
                ILocalReferenceOperation { Local: var local, SemanticModel: { } model } => local.DeclaringSyntaxReferences.Select(declared => model.GetOperation(declared.GetSyntax(token), token))
                    .OfType<IVariableDeclaratorOperation>().Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>()
                    .Select(initial => Coded(initial, token)).FirstOrDefault(static found => found is not null),
                _ => null,
            };
        static IOperation? Code(IOperation value) => Stripped(value) is { ConstantValue: { HasValue: true, Value: int and < 0 } } code ? code : null;
        return coded.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.Binary, OperationKind.IsPattern], (operation, analysis) =>
            (operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } =>
                    (Call: Coded(left, analysis.CancellationToken) ?? Coded(right, analysis.CancellationToken), Code: Code(right) ?? Code(left)),
                IIsPatternOperation { Value: var tested, Pattern: var pattern } =>
                    (Call: Coded(tested, analysis.CancellationToken), Code: pattern switch {
                        INegatedPatternOperation { Pattern: IConstantPatternOperation { Value: var constant } } => Code(constant),
                        IConstantPatternOperation { Value: var constant } => Code(constant),
                        _ => null,
                    }),
                _ => (Call: null, Code: null),
            }) is ({ } call, { } code)
                ? [Diagnostic.Create(Descriptors.SingleFailureCode, operation.Syntax.GetLocation(), call.TargetMethod.Name, code.Syntax)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnclearedObjectEffectAnalyzer() : RuleAnalyzer(Descriptors.UnclearedObjectEffect) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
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
                && Amount(enable) is { } amount && AmountIs(position.Value.With(amount), static value => value > 0f, token)
                && point.Scope.Escapes(point.State, position.Before + 1, reset => reset.Operation is IInvocationOperation { Instance: { } other } write
                    && Same(write.TargetMethod, call.TargetMethod) && Amount(write) is { } cleared
                    && receivers.Matches(position.Value.With(receiver), reset.With(other), token)
                    && (AmountIs(reset.With(cleared), static value => value <= 0f, token) || Saved(reset, write, position.Value.With(receiver), point, position.Before, token)),
                    static (_, _) => true, token));

        bool Drawing(IInvocationOperation call, ISymbol owner)
            => (Ancestor<IOperation>(call, static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation function => function.Symbol,
                ILocalFunctionOperation function => function.Symbol,
                _ => owner as IMethodSymbol,
            }) is { Parameters: var parameters } && parameters.Any(parameter => host.Draws.Any(draw => Derives(parameter.Type, draw)));
        return effects.IsEmpty || attributes.IsEmpty || host.Draws.IsEmpty ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            Among(call.TargetMethod, effects) && Drawing(call, analysis.ContainingSymbol) && call.Instance is { } receiver && Amount(call) is { } amount
            && Leaks(call, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.UnclearedObjectEffect, call.Syntax.GetLocation(), receiver.Syntax, call.TargetMethod.Name, amount.Syntax)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignInstanceIndexAnalyzer() : RuleAnalyzer(Descriptors.ForeignInstanceIndex) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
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
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: IPropertyReferenceOperation { Instance: { } first } left,
                    RightOperand: IPropertyReferenceOperation { Instance: { } second } right
                } comparison
                    when (comparison.OperatorKind is BinaryOperatorKind.NotEquals) == holds && Among(left.Property, serials) && Among(right.Property, serials)
                    => (receivers.Matches(a, origin.With(first), token) && receivers.Matches(b, origin.With(second), token))
                        || (receivers.Matches(a, origin.With(second), token) && receivers.Matches(b, origin.With(first), token)),
                _ => false,
            });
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
                    && placed.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var raw }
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
                        ? [Diagnostic.Create(Descriptors.ForeignInstanceIndex, call.Syntax.GetLocation(), call.Syntax)]
                        : [];
            })]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsetSentinelAnalyzer() : RuleAnalyzer(Descriptors.UnsetSentinel) {
    private static readonly ImmutableArray<string> s_unsets = ["UnsetValue", "UnsetSingle", "UnsetIntIndex"];

    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<ISymbol> sentinels = [
            .. s_unsets.SelectMany(name => host.RhinoMath?.GetMembers(name) ?? []).OfType<IFieldSymbol>(),
            .. (host.Geometry?.GetTypeMembers() ?? []).Where(static type => type.IsValueType).SelectMany(static type => type.GetMembers("Unset"))
                .Where(static member => member switch {
                    IPropertySymbol { IsStatic: true, Type: var type } => SymbolEqualityComparer.Default.Equals(type, member.ContainingType),
                    IFieldSymbol { IsStatic: true, Type: var type } => SymbolEqualityComparer.Default.Equals(type, member.ContainingType),
                    _ => false,
                }),
        ];
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<IMethodSymbol> equalities = [
            .. Members(compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. Members(types.Resolved(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. Members(types.Resolved(typeof(IEqualityComparer<>)), nameof(IEqualityComparer<>.Equals)),
        ];
        ImmutableArray<ISymbol> integer = Declared(compilation, "F:Rhino.RhinoMath.UnsetIntIndex");
        ImmutableArray<ISymbol> sectionIndices = Declared(compilation, "P:Rhino.DocObjects.SectionStyle.HatchIndex", "P:Rhino.DocObjects.SectionStyle.BoundaryLinetypeIndex");
        ImmutableArray<ISymbol> progress = Declared(compilation, "M:Rhino.UI.StatusBar.UpdateProgressMeter(System.UInt32,System.String,System.Int32,System.Boolean)");
        ImmutableArray<IMethodSymbol> defaults = Members(LanguageExtTypes.For(compilation).Option, "IfNone");
        bool Encoded(IMemberReferenceOperation sentinel, ISymbol owner)
            => Chain<IOperation>(sentinel, value => Consumer(value) switch {
                IConditionalOperation { Type: not null } conditional => conditional,
                ICoalesceOperation coalesce => coalesce,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choices } => choices,
                IArgumentOperation { Parent: IInvocationOperation call } when Among(call.TargetMethod, defaults) => call,
                _ => null,
            }).Last() is var supplied && (supplied, Consumer(supplied)) switch {
                (IInvocationOperation { Instance: IParameterReferenceOperation receiver }, IReturnOperation) when Among(Target(supplied), defaults)
                    && owner is IMethodSymbol { Parameters: [var input], ReturnType: var output } =>
                        Same(receiver.Parameter, input) && Same(output, sentinel.Type),
                (_, _) when !Among(sentinel.Member, integer) => false,
                (_, IArgumentOperation { Parameter.Ordinal: 2, Parent: IInvocationOperation called }) => Among(called.TargetMethod, progress),
                (_, ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target }) => Among(target.Property, sectionIndices),
                (_, IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } comparison) =>
                    Among(Target(Stripped(comparison.LeftOperand)), sectionIndices) || Among(Target(Stripped(comparison.RightOperand)), sectionIndices),
                _ => false,
            };

        bool Equality(ISymbol member) => Among(member, equalities);
        return host.Geometry is { ContainingAssembly: var rhino } ? [new Rule.Operations<IMemberReferenceOperation>([OperationKind.FieldReference, OperationKind.PropertyReference], (reference, analysis) =>
            Among(reference.Member, sentinels) && !Encoded(reference, analysis.ContainingSymbol) && Consumer(reference) is var consumer
            && (consumer switch {
                IParameterInitializerOperation => "a parameter default",
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } => "an equality test",
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } when Fulfills(method, Equality) => "an equality test",
                IArgumentOperation { Parent: { } owner } when Target(owner) is { } called && !Same(called.ContainingAssembly, rhino) => "a fallback",
                ICoalesceOperation { WhenNull: var fallback } when Stripped(fallback) == Stripped(reference) => "a fallback",
                IConditionalOperation { Type: not null } or ISwitchExpressionArmOperation => "a fallback",
                _ => null,
            }) is { } use
                ? [Diagnostic.Create(Descriptors.UnsetSentinel, reference.Syntax.GetLocation(), (consumer ?? reference).Syntax, Label(reference.Member), use)]
                : [])] : [];
    }
}
