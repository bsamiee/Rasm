using System.Collections.Concurrent;
using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrowingFactoryAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private const string Hook = "ValidateFactoryArguments";

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM1104",
        "Throwing factory on caller data, return `Fin` through `Validate`",
        "`{0}` throws on {1}, {2}",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Generated `Create` on validating value objects and smart enums takes no caller data outside static initializers, and `ValidateFactoryArguments` holds no `throw`, exception throw helper, throwing `Create`, `Get`, or `Parse`, or explicit conversion from a key.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (Declared(start.Compilation, "M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)").FirstOrDefault() is not { Name: var validator }) return;
            WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
            ImmutableArray<INamedTypeSymbol> enums = [.. new[] { types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute"), types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute`1") }.OfType<INamedTypeSymbol>()];
            ImmutableArray<INamedTypeSymbol> validated = [
                .. new[] { types.GetOrCreateTypeByMetadataName("Thinktecture.ValueObjectAttribute`1"), types.GetOrCreateTypeByMetadataName("Thinktecture.ComplexValueObjectAttribute") }.OfType<INamedTypeSymbol>(),
                .. enums,
            ];
            bool Validating(INamedTypeSymbol owner) =>
                Marked(owner, validated) is not null
                && (Marked(owner, enums) is not null || owner.GetMembers(Hook).OfType<IMethodSymbol>().Any(static hook => hook.PartialImplementationPart is not null || !hook.IsPartialDefinition));
            bool Throwing(IMethodSymbol method) =>
                method is { IsStatic: true, Name: "Create", ContainingType: { } owner } && Same(method.ReturnType, owner)
                && owner.GetMembers(validator).OfType<IMethodSymbol>().Any(validate => validate is { IsStatic: true, Parameters: { IsEmpty: false } parameters } && parameters[parameters.Length - 1] is { RefKind: RefKind.Out } made && Same(made.Type, owner))
                && Validating(owner);
            INamedTypeSymbol? exception = types.GetOrCreateTypeByMetadataName("System.Exception");
            INamedTypeSymbol? parsable = types.GetOrCreateTypeByMetadataName("System.IParsable`1");
            bool Raising(IMethodSymbol method) =>
                method.IsStatic && ((exception is not null && Derives(method.ContainingType, exception)) || Throwing(method)
                    || (method is { Name: "Get" } && Same(method.ReturnType, method.ContainingType) && Marked(method.ContainingType, enums) is not null)
                    || (method is { Name: "Parse" or "ParseExact" } && method.ContainingType.AllInterfaces.Any(face => Same(face, parsable))));
            static string Passed(IMethodReferenceOperation group) =>
                (Consumer(group) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation call } && Receiver(call) is { } receiver
                    ? receiver.Syntax
                    : group.Syntax).ToString();
            bool lifting = types.GetOrCreateTypeByMetadataName("LanguageExt.Fin`1") is not null;
            const string Hooked = $"caller data inside `{Hook}`";
            const string Assigned = "assign `validationError` and return";
            static string Returned(IMethodSymbol method) => $"return `Fin<{method.ContainingType.Name}>` through `Validate`";
            Report<IOperation>(start, [OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) =>
                (operation, analysis.ContainingSymbol is IMethodSymbol { Name: Hook, IsStatic: true, ContainingType: { } owner } && Marked(owner, validated) is not null) switch {
                    (IThrowOperation, true) => [Diagnostic.Create(Rule, operation.Syntax.GetLocation(), "throw", Hooked, Assigned)],
                    (IInvocationOperation { TargetMethod: var method }, true) when Raising(method) => [Diagnostic.Create(Rule, operation.Syntax.GetLocation(), Label(method), Hooked, Assigned)],
                    (IConversionOperation { OperatorMethod: { Name: WellKnownMemberNames.ExplicitConversionName } method }, true) when Same(method.ReturnType, method.ContainingType) && Marked(method.ContainingType, validated) is not null =>
                        [Diagnostic.Create(Rule, operation.Syntax.GetLocation(), $"({method.ContainingType.Name})", Hooked, Assigned)],
                    (_, var hooked) when hooked || !lifting || Enclosing(analysis.ContainingSymbol) is IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true } => [],
                    (IInvocationOperation invocation, _) when Throwing(invocation.TargetMethod)
                        && invocation.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).Select(Variable).FirstOrDefault(static held => held is not (null or ILocalSymbol { HasConstantValue: true })) is { } read =>
                        [Diagnostic.Create(Rule, invocation.Syntax.GetLocation(), Label(invocation.TargetMethod), $"`{read.Name}` from the caller", Returned(invocation.TargetMethod))],
                    (IMethodReferenceOperation group, _) when Throwing(group.Method) =>
                        [Diagnostic.Create(Rule, group.Syntax.GetLocation(), Label(group.Method), $"`{Passed(group)}` from the caller", Returned(group.Method))],
                    _ => [],
                });
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM1107",
        "Validation bounds a floating value from one side, add the other side or a finiteness test",
        "`{0}` is bounded from {1} alone in `ValidateFactoryArguments`, so {2} passes, add `double.IsFinite({0})` or a bound from {3}",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Relational tests on a floating value hold for the infinity past their open side, a validated value takes a bound on each side or a finiteness test.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterOperationBlockAction(static block => {
            if (block.OwningSymbol is not IMethodSymbol { Name: "ValidateFactoryArguments" } hook) return;
            ImmutableArray<IOperation> operations = [.. block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())];
            foreach (Diagnostic found in hook.Parameters
                .Where(static value => value.Type.SpecialType is SpecialType.System_Double or SpecialType.System_Single || value.Type is { Name: "Half", ContainingNamespace.Name: "System" })
                .Where(value => !operations.OfType<IInvocationOperation>().Any(call => call.TargetMethod.Name is "IsFinite" or "IsNormal" or "IsInfinity" or "IsPositiveInfinity" or "IsNegativeInfinity" && call.Arguments.Any(argument => Refers(argument.Value, value))))
                .Select(value => (Value: value, Sides: operations.SelectMany(operation => Sides(operation, value)).Distinct().ToImmutableArray()))
                .Where(static bounded => bounded.Sides.Length is 1)
                .Select(static bounded => bounded.Sides[0] switch {
                    true => Diagnostic.Create(Rule, bounded.Value.Locations.FirstOrDefault(), bounded.Value.Name, "below", "+∞", "above"),
                    false => Diagnostic.Create(Rule, bounded.Value.Locations.FirstOrDefault(), bounded.Value.Name, "above", "-∞", "below"),
                }))
                block.ReportDiagnostic(found);
        });

        static bool Refers(IOperation operation, IParameterSymbol value) =>
            operation switch {
                IConversionOperation conversion => Refers(conversion.Operand, value),
                IParameterReferenceOperation read => SymbolEqualityComparer.Default.Equals(read.Parameter, value),
                _ => false,
            };

        static bool Lower(BinaryOperatorKind kind) => kind is BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual;

        static IOperation? Tested(IOperation pattern) =>
            pattern.Parent switch {
                IBinaryPatternOperation combined => Tested(combined),
                IIsPatternOperation test => test.Value,
                _ => null,
            };

        static IEnumerable<bool> Sides(IOperation operation, IParameterSymbol value) =>
            operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual } compared when Refers(compared.LeftOperand, value) => [Lower(compared.OperatorKind)],
                IBinaryOperation { OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual } compared when Refers(compared.RightOperand, value) => [!Lower(compared.OperatorKind)],
                IRelationalPatternOperation pattern when Tested(pattern) is { } tested && Refers(tested, value) => [Lower(pattern.OperatorKind)],
                _ => [],
            };
    }
}
