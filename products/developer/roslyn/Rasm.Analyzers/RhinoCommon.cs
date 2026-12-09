using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM2004",
        "`ActiveDoc` read in a member Rhino passes a document, read the parameter",
        "`RhinoDoc.ActiveDoc` can differ from document `{0}` Rhino runs this member for, write `{0}`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Overrides of RhinoCommon members with a `RhinoDoc` parameter read it in place of `RhinoDoc.ActiveDoc`, outside comparisons and functions that run later.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("Rhino.RhinoDoc") is not { } document
                || Declared(start.Compilation, "P:Rhino.RhinoDoc.ActiveDoc").FirstOrDefault() is not { } active) return;
            static bool Compared(IOperation operation) {
                while (operation.Parent is IConversionOperation or IConditionalAccessOperation or IMemberReferenceOperation) operation = operation.Parent;
                return operation.Parent is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals };
            }
            Report<IPropertyReferenceOperation>(start, [OperationKind.PropertyReference], (reference, analysis) =>
                Same(reference.Property, active) && !Inside<INameOfOperation>(reference) && !Compared(reference)
                && !Inside<IAnonymousFunctionOperation>(reference) && !Inside<ILocalFunctionOperation>(reference)
                && Overridden(analysis.ContainingSymbol).Skip(1).Any(member => Same(member.ContainingAssembly, document.ContainingAssembly))
                && analysis.ContainingSymbol is IMethodSymbol owner && owner.Parameters.FirstOrDefault(parameter => Same(parameter.Type, document)) is { } given
                    ? [Diagnostic.Create(s_rule, reference.Syntax.GetLocation(), given.Name)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptRunnerAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM2005",
        "`RunScript` in command without `ScriptRunner` style, add `Style.ScriptRunner`",
        "Command `{0}` calls `RhinoApp.RunScript` without `Style.ScriptRunner`, add `Style.ScriptRunner` to `[CommandStyle]` on `{0}`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Command` subclasses calling `RhinoApp.RunScript` outside an event handler they subscribe declare `Style.ScriptRunner` in `[CommandStyle]`, as Rhino runs a script from a running command only under that style.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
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
                    ? [Diagnostic.Create(s_rule, invocation.Syntax.GetLocation(), owner.Name)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisplayModeOverrideAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM2007",
        "`SetDisplayModeOverride` result read, discard through `_ =`",
        "`{0}` returns false after storing the override, discard its result with `_ =`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`ObjectAttributes.SetDisplayModeOverride` results go to a discard or an expression statement.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            ImmutableArray<IMethodSymbol> overrides = Members(WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("Rhino.DocObjects.ObjectAttributes"), "SetDisplayModeOverride");
            if (overrides.IsEmpty) return;
            Report<IInvocationOperation>(start, [OperationKind.Invocation], s_rule, (invocation, _) =>
                Among(invocation.TargetMethod, overrides) && Consumer(invocation) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }));
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MacGuardAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM2008",
        "macOS-breaking member outside a platform guard, guard or replace it",
        "`{0}` runs on macOS, where it {1}, {2}",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Members that break Rhino on macOS run after a platform test that excludes macOS, or in members and assemblies whose platform attributes exclude it.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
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
                    ? [Diagnostic.Create(s_rule, operation.Syntax.GetLocation(), operation.Syntax, row.Fact, row.Remedy)]
                    : []);
        });
    }
}
