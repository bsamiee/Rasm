using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentAnalyzer() : RasmAnalyzer(Descriptors.ActiveDocument) {
    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        if (types.GetOrCreateTypeByMetadataName("Rhino.RhinoDoc") is not { } document
            || Declared(start.Compilation, "P:Rhino.RhinoDoc.ActiveDoc").FirstOrDefault() is not { } active) return;
        ImmutableArray<IAssemblySymbol> hosts = [document.ContainingAssembly, .. new[] { types.GetOrCreateTypeByMetadataName("Grasshopper2.Components.Component")?.ContainingAssembly }.OfType<IAssemblySymbol>()];
        bool Hosted(ISymbol member) => hosts.Any(host => Same(member.ContainingAssembly, host));
        bool Called(ISymbol owner) =>
            Overridden(owner).Skip(1).Any(Hosted)
            || (owner is IMethodSymbol method && method.ContainingType.AllInterfaces.Where(Hosted).SelectMany(static held => held.GetMembers()).Any(held => Implements(method, held)));
        static bool Compared(IOperation operation) =>
            Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IConversionOperation or IConditionalAccessOperation or IMemberReferenceOperation))
                is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals };
        Report<IPropertyReferenceOperation>(start, [OperationKind.PropertyReference], (reference, analysis) =>
            Same(reference.Property, active) && !Inside<INameOfOperation>(reference) && !Compared(reference)
            && !Inside<IAnonymousFunctionOperation>(reference) && !Inside<ILocalFunctionOperation>(reference)
            && Called(analysis.ContainingSymbol)
            && analysis.ContainingSymbol is IMethodSymbol owner && owner.Parameters.FirstOrDefault(parameter => Same(parameter.Type, document)) is { } given
                ? [Diagnostic.Create(Descriptors.ActiveDocument, reference.Syntax.GetLocation(), given.Name)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptRunnerAnalyzer() : RasmAnalyzer(Descriptors.ScriptRunner) {
    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        if (types.GetOrCreateTypeByMetadataName("Rhino.Commands.Command") is not { } command || types.GetOrCreateTypeByMetadataName("Rhino.Commands.CommandStyleAttribute") is not { } attribute
            || Declared(start.Compilation, "F:Rhino.Commands.Style.ScriptRunner").FirstOrDefault() is not IFieldSymbol { ConstantValue: int runner }) return;
        ImmutableArray<IMethodSymbol> scripts = Members(types.GetOrCreateTypeByMetadataName("Rhino.RhinoApp"), "RunScript");
        bool Runs(INamedTypeSymbol type) =>
            Bases(type).Select(held => Marked(held, attribute)).FirstOrDefault(static style => style is not null) is { ConstructorArguments: { Length: 1 } arguments }
            && arguments[0].Value is int styles && (styles & runner) is not 0;
        bool Deferred(IInvocationOperation invocation, ISymbol member, INamedTypeSymbol owner, CancellationToken token) =>
            Ancestor<IAnonymousFunctionOperation>(invocation, static function => Consumer(function) is IDelegateCreationOperation creation && Consumer(creation) is IEventAssignmentOperation { Adds: true }) is not null
            || (invocation.SemanticModel is { } model
                && owner.DeclaringSyntaxReferences.Where(reference => reference.SyntaxTree == model.SyntaxTree)
                    .SelectMany(reference => reference.GetSyntax(token).DescendantNodes().OfType<AssignmentExpressionSyntax>())
                    .Select(node => model.GetOperation(node, token) is IEventAssignmentOperation { Adds: true, HandlerValue: var handler } && Stripped(handler) is IDelegateCreationOperation { Target: IMethodReferenceOperation group } ? group.Method : null)
                    .OfType<IMethodSymbol>().ToImmutableArray() is { IsEmpty: false } handlers
                && (Among(member, handlers) || Ancestor<ILocalFunctionOperation>(invocation, local => Among(local.Symbol, handlers)) is not null));
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (invocation, analysis) =>
            Among(invocation.TargetMethod, scripts) && analysis.ContainingSymbol.ContainingType is { } owner && Derives(owner, command) && !Runs(owner)
            && !Deferred(invocation, analysis.ContainingSymbol, owner, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.ScriptRunner, invocation.Syntax.GetLocation(), owner.Name)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisplayModeOverrideAnalyzer() : RasmAnalyzer(Descriptors.DisplayModeOverride) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<IMethodSymbol> overrides = Members(WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("Rhino.DocObjects.ObjectAttributes"), "SetDisplayModeOverride");
        if (overrides.IsEmpty) return;
        Report<IInvocationOperation>(start, [OperationKind.Invocation], Descriptors.DisplayModeOverride, (invocation, _) =>
            Among(invocation.TargetMethod, overrides) && Consumer(invocation) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MacGuardAnalyzer() : RasmAnalyzer(Descriptors.MacGuard) {
    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        if (types.GetOrCreateTypeByMetadataName("Rhino.Display.RhinoView") is not { } view) return;
        INamedTypeSymbol? host = types.GetOrCreateTypeByMetadataName("Rhino.Runtime.HostUtils");
        INamedTypeSymbol? supported = types.GetOrCreateTypeByMetadataName("System.Runtime.Versioning.SupportedOSPlatformAttribute");
        INamedTypeSymbol? unsupported = types.GetOrCreateTypeByMetadataName("System.Runtime.Versioning.UnsupportedOSPlatformAttribute");
        ImmutableArray<(ISymbol Member, string Fact, string Remedy)> broken = [
            .. from member in types.GetOrCreateTypeByMetadataName("Rhino.DocObjects.Tables.NamedViewTable")?.GetMembers("RestoreWithAspectRatio") ?? []
            select (member, "asserts and aborts Rhino when a docked target's aspect differs from its named view's", "guard it with `!OperatingSystem.IsMacOS()`"),
            .. from member in view.GetMembers("Floating")
            select (member, "destroys a floated view in place of docking it", "guard it with `!OperatingSystem.IsMacOS()`"),
            .. from member in start.Compilation.GetEntryPoint(start.CancellationToken) is null ? types.GetOrCreateTypeByMetadataName("System.Environment")?.GetMembers("GetCommandLineArgs") ?? [] : []
            select (member, "returns only Rhino's .NET startup assembly", "read `NSProcessInfo.ProcessInfo.Arguments`"),
        ];
        ImmutableArray<ISymbol> mac = [.. Declared(start.Compilation, "M:System.OperatingSystem.IsMacOS"), .. host?.GetMembers("RunningOnOSX") ?? []];
        ImmutableArray<ISymbol> others = [
            .. types.GetOrCreateTypeByMetadataName("System.OperatingSystem")?.GetMembers().OfType<IMethodSymbol>()
                .Where(static method => method is { IsStatic: true, Parameters.IsEmpty: true, ReturnType.SpecialType: SpecialType.System_Boolean }).Except(mac, SymbolEqualityComparer.Default) ?? [],
            .. host?.GetMembers("RunningOnWindows") ?? [],
        ];
        ControlFlow flow = ControlFlow.For(start.Compilation);
        static bool Mac(AttributeData mark) =>
            mark.ConstructorArguments is { Length: 1 } arguments && arguments[0].Value is string platform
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
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.MethodReference, OperationKind.SimpleAssignment], (operation, analysis) =>
            (operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var written }, Value.ConstantValue: { HasValue: true, Value: false } } ? written : Target(operation)) is { } member
            && broken.FirstOrDefault(row => Same(member, row.Member)) is { Member: not null } row
            && !Containers(analysis.ContainingSymbol).Any(Excluding)
            && !flow.Guarded(operation, (condition, holds) => Excludes(condition, holds, analysis.CancellationToken), analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.MacGuard, operation.Syntax.GetLocation(), operation.Syntax, row.Fact, row.Remedy)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DiscardedUndoSerialAnalyzer() : RasmAnalyzer(Descriptors.DiscardedUndoSerial) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<ISymbol> begins = Declared(start.Compilation, "M:Rhino.RhinoDoc.BeginUndoRecord(System.String)");
        if (begins.IsEmpty) return;
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Among(call.TargetMethod, begins) && Consumer(call) is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }
                ? [Diagnostic.Create(Descriptors.DiscardedUndoSerial, call.Syntax.GetLocation(), call.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EmptyStringDeleteAnalyzer() : RasmAnalyzer(Descriptors.EmptyStringDelete) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<ISymbol> writes = Declared(start.Compilation,
            "M:Rhino.DocObjects.Tables.StringTable.SetString(System.String,System.String)", "M:Rhino.DocObjects.Tables.StringTable.SetString(System.String,System.String,System.String)",
            "M:Rhino.FileIO.File3dmStringTable.SetString(System.String,System.String)", "M:Rhino.FileIO.File3dmStringTable.SetString(System.String,System.String,System.String)");
        ImmutableArray<ISymbol> empty = Declared(start.Compilation, "F:System.String.Empty");
        if (writes.IsEmpty) return;
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Among(call.TargetMethod, writes) && call.Instance is { } table
            && call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == call.TargetMethod.Parameters.Length - 1) is { Value: var value }
            && (Stripped(value) is { ConstantValue: { HasValue: true, Value: null or "" } } || (Stripped(value) is IFieldReferenceOperation { Field: var field } && Among(field, empty)))
                ? [Diagnostic.Create(Descriptors.EmptyStringDelete, call.Syntax.GetLocation(), table.Syntax, value.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LoadProtectionBesideOutAnalyzer() : RasmAnalyzer(Descriptors.LoadProtectionBesideOut) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<ISymbol> protections = Declared(start.Compilation, "M:Rhino.PlugIns.PlugInInfo.IsLoadProtected(System.Boolean@)", "M:Rhino.PlugIns.PlugIn.GetLoadProtection(System.Guid,System.Boolean@)");
        if (protections.IsEmpty) return;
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
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Among(call.TargetMethod, protections) && Consumer(call) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }) && !Presence(call)
            && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is { } silent && Held(silent.Value) is { } held
            && Chain<IOperation>(call, static operation => operation.Parent).TakeWhile(static operation => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Last() is var scope
            && scope.Descendants().Any(read => read != silent.Value && !Chain<IOperation>(read, static operation => operation.Parent).Contains(silent.Value)
                && read is ILocalReferenceOperation { IsDeclaration: false } or IMemberReferenceOperation && Same(Held(read), held))
                ? [Diagnostic.Create(Descriptors.LoadProtectionBesideOut, call.Syntax.GetLocation(), call.TargetMethod.Name, held.Name)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LocationBeforeTwoPointAnalyzer() : RasmAnalyzer(Descriptors.LocationBeforeTwoPoint) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<ISymbol> projections = Declared(start.Compilation,
            "M:Rhino.Display.RhinoViewport.ChangeToTwoPointPerspectiveProjection(System.Double)", "M:Rhino.Display.RhinoViewport.ChangeToTwoPointPerspectiveProjection(System.Double,Rhino.Geometry.Vector3d,System.Double)",
            "M:Rhino.DocObjects.ViewportInfo.ChangeToTwoPointPerspectiveProjection(System.Double,Rhino.Geometry.Vector3d,System.Double)");
        ImmutableArray<ISymbol> locations = Declared(start.Compilation,
            "M:Rhino.Display.RhinoViewport.SetCameraLocation(Rhino.Geometry.Point3d,System.Boolean)", "M:Rhino.Display.RhinoViewport.SetCameraLocations(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d)",
            "M:Rhino.DocObjects.ViewportInfo.SetCameraLocation(Rhino.Geometry.Point3d)");
        if (projections.IsEmpty) return;
        static bool Aimed(IOperation camera, IOperation other) =>
            (Variable(Stripped(camera)) ?? Target(Stripped(camera))) is { } held ? Same(held, Variable(Stripped(other)) ?? Target(Stripped(other))) : camera.Syntax.IsEquivalentTo(other.Syntax);
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Among(call.TargetMethod, projections) && call.Instance is { } camera
            && Chain<IOperation>(call, static operation => operation.Parent).TakeWhile(static operation => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Last()
                .Descendants().OfType<IInvocationOperation>().Where(located => Among(located.TargetMethod, locations) && located.Instance is { } other && Aimed(camera, other))
                .Select(static located => located.Syntax.SpanStart).ToImmutableArray() is var placed
            && placed.Any(at => at < call.Syntax.SpanStart) && !placed.Any(at => at > call.Syntax.SpanStart)
                ? [Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, call.Syntax.GetLocation(), camera.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleFailureCodeAnalyzer() : RasmAnalyzer(Descriptors.SingleFailureCode) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<ISymbol> coded = Declared(start.Compilation, "M:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength(System.Boolean,System.Double)");
        if (coded.IsEmpty) return;
        IInvocationOperation? Coded(IOperation value) =>
            Stripped(value) switch {
                IInvocationOperation call when Among(call.TargetMethod, coded) => call,
                ILocalReferenceOperation { Local: var local, SemanticModel: { } model } => local.DeclaringSyntaxReferences.Select(declared => model.GetOperation(declared.GetSyntax()))
                    .OfType<IVariableDeclaratorOperation>().Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>().Select(Coded).FirstOrDefault(static found => found is not null),
                _ => null,
            };
        static IOperation? Code(IOperation value) => Stripped(value) is { ConstantValue: { HasValue: true, Value: int and < 0 } } code ? code : null;
        Report<IOperation>(start, [OperationKind.Binary, OperationKind.IsPattern], (operation, _) =>
            (operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } =>
                    (Call: Coded(left) ?? Coded(right), Code: Code(right) ?? Code(left)),
                IIsPatternOperation { Value: var tested, Pattern: var pattern } =>
                    (Call: Coded(tested), Code: (pattern is INegatedPatternOperation { Pattern: var negated } ? negated : pattern) is IConstantPatternOperation { Value: var constant } ? Code(constant) : null),
                _ => (Call: null, Code: null),
            }) is ({ } call, { } code)
                ? [Diagnostic.Create(Descriptors.SingleFailureCode, operation.Syntax.GetLocation(), call.TargetMethod.Name, code.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnclearedObjectEffectAnalyzer() : RasmAnalyzer(Descriptors.UnclearedObjectEffect) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<IMethodSymbol> effects = Members(start.Compilation.GetTypeByMetadataName("Rhino.Display.DisplayPipelineAttributes"), "SetColorFadeEffect", "SetDitherTransparencyEffect", "SetDiagonalHatchEffect");
        ImmutableArray<INamedTypeSymbol> draws = [.. new[] { "Rhino.Display.DrawEventArgs", "Rhino.Input.Custom.GetPointDrawEventArgs" }.Select(start.Compilation.GetTypeByMetadataName).OfType<INamedTypeSymbol>()];
        if (effects.IsEmpty || draws.IsEmpty) return;
        static IOperation? Amount(IInvocationOperation call) =>
            call.Arguments.FirstOrDefault(argument => Same(argument.Parameter, call.TargetMethod.Parameters.FirstOrDefault(static parameter => parameter.Type.SpecialType is SpecialType.System_Single)))?.Value;
        static bool Zero(IOperation amount) => Stripped(amount).ConstantValue is { HasValue: true, Value: var zero } && Convert.ToDouble(zero, System.Globalization.CultureInfo.InvariantCulture) == 0;
        bool Drawing(IOperation operation) =>
            operation switch {
                IAnonymousFunctionOperation function => function.Symbol.Parameters.Any(parameter => draws.Any(draw => Derives(parameter.Type, draw))),
                ILocalFunctionOperation local => local.Symbol.Parameters.Any(parameter => draws.Any(draw => Derives(parameter.Type, draw))),
                IMethodBodyBaseOperation { SemanticModel: { } model } body => model.GetDeclaredSymbol(body.Syntax) is IMethodSymbol method && method.Parameters.Any(parameter => draws.Any(draw => Derives(parameter.Type, draw))),
                _ => false,
            };
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Among(call.TargetMethod, effects) && call.Instance is { } attributes && Amount(call) is { } amount && !Zero(amount)
            && Chain<IOperation>(call.Parent, static operation => operation.Parent).FirstOrDefault(Drawing) is { } callback
            && !callback.Descendants().OfType<IInvocationOperation>().Any(reset => reset.Syntax.SpanStart > call.Syntax.SpanStart && Same(reset.TargetMethod, call.TargetMethod)
                && reset.Instance is { } other && attributes.Syntax.IsEquivalentTo(other.Syntax) && Amount(reset) is { } cleared && Zero(cleared))
                ? [Diagnostic.Create(Descriptors.UnclearedObjectEffect, call.Syntax.GetLocation(), attributes.Syntax, call.TargetMethod.Name, amount.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsetSentinelAnalyzer() : RasmAnalyzer(Descriptors.UnsetSentinel) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (start.Compilation.GetTypeByMetadataName("Rhino.Geometry.Point3d") is not { ContainingNamespace: var geometry, ContainingAssembly: var rhino }) return;
        ImmutableArray<ISymbol> sentinels = [
            .. Declared(start.Compilation, "F:Rhino.RhinoMath.UnsetValue", "F:Rhino.RhinoMath.UnsetSingle", "F:Rhino.RhinoMath.UnsetIntIndex"),
            .. geometry.GetTypeMembers().Where(static type => type.IsValueType).SelectMany(static type => type.GetMembers("Unset"))
                .Where(static member => member is IPropertySymbol { IsStatic: true } or IFieldSymbol { IsStatic: true } && SymbolEqualityComparer.Default.Equals(member switch {
                    IPropertySymbol property => property.Type,
                    _ => ((IFieldSymbol)member).Type,
                }, member.ContainingType)),
        ];
        ISymbol? Sentinel(IOperation value) => Stripped(value) is IMemberReferenceOperation { Member: var member } && Among(member, sentinels) ? member : null;
        static bool Fallback(IOperation value) =>
            Consumer(value) switch {
                ICoalesceOperation { WhenNull: var fallback } => Stripped(fallback) == Stripped(value),
                IConditionalOperation { Type: not null } => true,
                ISwitchExpressionArmOperation => true,
                _ => false,
            };
        Report<IOperation>(start, [OperationKind.FieldReference, OperationKind.PropertyReference], (reference, _) =>
            Sentinel(reference) is { } sentinel
            && (Consumer(reference) switch {
                IParameterInitializerOperation => "a parameter default",
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } => "an equality test",
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod.Name: nameof(Equals) } } => "an equality test",
                IArgumentOperation { Parent: { } owner } when Target(owner) is { } called && !Same(called.ContainingAssembly, rhino) => "a fallback",
                _ when Fallback(reference) => "a fallback",
                _ => null,
            }) is { } use
                ? [Diagnostic.Create(Descriptors.UnsetSentinel, reference.Syntax.GetLocation(), (Consumer(reference) ?? reference).Syntax, $"{sentinel.ContainingType.Name}.{sentinel.Name}", use)]
                : []);
    }
}
