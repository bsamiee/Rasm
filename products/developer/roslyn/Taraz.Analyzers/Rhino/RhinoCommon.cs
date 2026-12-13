using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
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

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentAnalyzer() : RuleAnalyzer(Descriptors.ActiveDocument) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<IAssemblySymbol> hosts = [.. new[] { host.RhinoDoc?.ContainingAssembly, host.Component?.ContainingAssembly }.OfType<IAssemblySymbol>()];
        bool Hosted(ISymbol member) => hosts.Any(held => Same(member.ContainingAssembly, held));
        static bool Compared(IOperation operation) =>
            Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IConversionOperation or IConditionalAccessOperation or IMemberReferenceOperation))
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
public sealed class ScriptRunnerAnalyzer() : RuleAnalyzer(Descriptors.ScriptRunner) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        ImmutableArray<IMethodSymbol> scripts = Members(host.RhinoApp, "RunScript");
        static bool Deferred(IInvocationOperation invocation, ISymbol member, INamedTypeSymbol owner, CancellationToken token) =>
            Ancestor<IAnonymousFunctionOperation>(invocation, static function => Consumer(function) is IDelegateCreationOperation creation && Consumer(creation) is IEventAssignmentOperation { Adds: true }) is not null
            || (invocation.SemanticModel is { } model
                && owner.DeclaringSyntaxReferences.Where(reference => reference.SyntaxTree == model.SyntaxTree)
                    .SelectMany(reference => reference.GetSyntax(token).DescendantNodes().OfType<AssignmentExpressionSyntax>())
                    .Select(node => model.GetOperation(node, token) is IEventAssignmentOperation { Adds: true, HandlerValue: var handler } && Stripped(handler) is IDelegateCreationOperation { Target: IMethodReferenceOperation group } ? group.Method : null)
                    .OfType<IMethodSymbol>().ToImmutableArray() is { IsEmpty: false } handlers
                && (Among(member, handlers) || Ancestor<ILocalFunctionOperation>(invocation, local => Among(local.Symbol, handlers)) is not null));
        return host is { Command: { } command, CommandStyle: { } attribute, Style: { } flags } && !scripts.IsEmpty
            && flags.GetMembers("ScriptRunner") is [IFieldSymbol { ConstantValue: int runner }, ..]
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (invocation, analysis) =>
                Among(invocation.TargetMethod, scripts) && analysis.ContainingSymbol.ContainingType is { } owner && Derives(owner, command)
                && (Bases(owner).Select(held => Marked(held, attribute)).FirstOrDefault(static style => style is not null) is not { ConstructorArguments: [{ Value: int styles }] } || (styles & runner) is 0)
                && !Deferred(invocation, analysis.ContainingSymbol, owner, analysis.CancellationToken)
                    ? [Diagnostic.Create(Descriptors.ScriptRunner, invocation.Syntax.GetLocation(), owner.Name)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisplayModeOverrideAnalyzer() : RuleAnalyzer(Descriptors.DisplayModeOverride) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) =>
        Members(HostTypes.For(compilation).ObjectAttributes, "SetDisplayModeOverride") is { IsEmpty: false } overrides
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
        static bool Mac(AttributeData mark) =>
            mark.ConstructorArguments is [{ Value: string platform }]
            && (platform.StartsWith("macos", StringComparison.OrdinalIgnoreCase) || platform.StartsWith("osx", StringComparison.OrdinalIgnoreCase));
        bool Excluding(ISymbol container) =>
            container.GetAttributes() is var marks
            && (marks.Any(mark => Same(mark.AttributeClass, unsupported) && Mac(mark))
                || (marks.Where(mark => Same(mark.AttributeClass, supported)).ToImmutableArray() is { IsEmpty: false } allowed && !allowed.Any(Mac)));
        bool Excludes(ControlFlow.Value condition, bool holds, CancellationToken token) =>
            ControlFlow.Trace<(ControlFlow.Value Test, bool Holds), bool>([(condition, holds)], current => (current.Test.Operation, Target(current.Test.Operation), current.Holds) switch {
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
    private protected override IEnumerable<Rule> Rules(Compilation compilation) =>
        Members(HostTypes.For(compilation).RhinoDoc, "BeginUndoRecord").Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_String }]).ToImmutableArray()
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
        static ISymbol? Held(IOperation value) =>
            Stripped(value) switch {
                IDeclarationExpressionOperation { Expression: ILocalReferenceOperation { Local: var local } } => local,
                IMemberReferenceOperation { Member: var member } => member,
                var held => Variable(held),
            };
        static bool Presence(IOperation call) =>
            Ancestor<IConditionalAccessOperation>(call, static _ => true) is { } access && Consumer(access) switch {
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
        static bool Aimed(IOperation camera, IOperation other) =>
            (Variable(Stripped(camera)) ?? Target(Stripped(camera))) is { } held ? Same(held, Variable(Stripped(other)) ?? Target(Stripped(other))) : camera.Syntax.IsEquivalentTo(other.Syntax);
        return viewports.SelectMany(static viewport => Members(viewport, "ChangeToTwoPointPerspectiveProjection")).ToImmutableArray() is { IsEmpty: false } projections
            ? [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                Among(call.TargetMethod, projections) && call.Instance is { } camera
                && Extent(call).Descendants().OfType<IInvocationOperation>().Where(located => Among(located.TargetMethod, locations) && located.Instance is { } other && Aimed(camera, other))
                    .Select(static located => located.Syntax.SpanStart).ToImmutableArray() is var placed
                && placed.Any(at => at < call.Syntax.SpanStart) && !placed.Any(at => at > call.Syntax.SpanStart)
                    ? [Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, call.Syntax.GetLocation(), camera.Syntax)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleFailureCodeAnalyzer() : RuleAnalyzer(Descriptors.SingleFailureCode) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<IMethodSymbol> coded = Members(HostTypes.For(compilation).Mesh, "CollapseFacesByEdgeLength");
        IInvocationOperation? Coded(IOperation value, CancellationToken token) =>
            Stripped(value) switch {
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
        ImmutableArray<IMethodSymbol> effects = Members(host.DisplayPipelineAttributes, "SetColorFadeEffect", "SetDitherTransparencyEffect", "SetDiagonalHatchEffect");
        static IOperation? Amount(IInvocationOperation call) =>
            call.Arguments.FirstOrDefault(argument => Same(argument.Parameter, call.TargetMethod.Parameters.FirstOrDefault(static parameter => parameter.Type.SpecialType is SpecialType.System_Single)))?.Value;
        static bool Zero(IOperation amount) => Stripped(amount).ConstantValue is { HasValue: true, Value: var zero } && Convert.ToDouble(zero, System.Globalization.CultureInfo.InvariantCulture) == 0;
        bool Drawing(ISymbol? function) => function is IMethodSymbol { Parameters: var parameters } && parameters.Any(parameter => host.Draws.Any(draw => Derives(parameter.Type, draw)));
        return effects.IsEmpty || host.Draws.IsEmpty ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            Among(call.TargetMethod, effects) && call.Instance is { } attributes && Amount(call) is { } amount && !Zero(amount)
            && Chain<IOperation>(call.Parent, static operation => operation.Parent).FirstOrDefault(operation => operation switch {
                IAnonymousFunctionOperation function => Drawing(function.Symbol),
                ILocalFunctionOperation local => Drawing(local.Symbol),
                IMethodBodyBaseOperation => Drawing(analysis.ContainingSymbol),
                _ => false,
            }) is { } callback
            && !callback.Descendants().OfType<IInvocationOperation>().Any(reset => reset.Syntax.SpanStart > call.Syntax.SpanStart && Same(reset.TargetMethod, call.TargetMethod)
                && reset.Instance is { } other && attributes.Syntax.IsEquivalentTo(other.Syntax) && Amount(reset) is { } cleared && Zero(cleared))
                ? [Diagnostic.Create(Descriptors.UnclearedObjectEffect, call.Syntax.GetLocation(), attributes.Syntax, call.TargetMethod.Name, amount.Syntax)]
                : [])];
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
        bool Equality(ISymbol member) => Among(member, equalities);
        return host.Geometry is { ContainingAssembly: var rhino } ? [new Rule.Operations<IMemberReferenceOperation>([OperationKind.FieldReference, OperationKind.PropertyReference], (reference, _) =>
            Among(reference.Member, sentinels) && Consumer(reference) is var consumer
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
