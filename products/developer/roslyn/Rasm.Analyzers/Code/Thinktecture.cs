using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Generated {
    internal const string Hook = "ValidateFactoryArguments";
    private static readonly ConditionalWeakTable<Compilation, Generated> s_compilations = new();
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _marks = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _keyed;
    private readonly INamedTypeSymbol? _valued;
    private readonly ImmutableArray<INamedTypeSymbol> _regular;
    private readonly ImmutableArray<INamedTypeSymbol> _enumerated;
    private readonly ImmutableArray<INamedTypeSymbol> _kinds;

    private Generated(WellKnownTypeProvider types) {
        AdHoc = types.GetOrCreateTypeByMetadataName("Thinktecture.UnionAttributeBase");
        _keyed = types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute`1");
        _valued = types.GetOrCreateTypeByMetadataName("Thinktecture.ValueObjectAttributeBase");
        _regular = [.. new[] { types.GetOrCreateTypeByMetadataName("Thinktecture.RegularUnionAttribute"), types.GetOrCreateTypeByMetadataName("Thinktecture.UnionAttribute") }.OfType<INamedTypeSymbol>()];
        _enumerated = [.. new[] { types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute"), _keyed }.OfType<INamedTypeSymbol>()];
        _kinds = [.. _regular, .. _enumerated, .. new[] { AdHoc, _valued }.OfType<INamedTypeSymbol>()];
    }

    internal INamedTypeSymbol? AdHoc { get; }

    internal static Generated For(Compilation compilation) => s_compilations.GetValue(compilation, static held => new(WellKnownTypeProvider.GetOrCreate(held)));

    internal AttributeData? ValueObject(ITypeSymbol type) => Mark(type) is { AttributeClass: var held } mark && _valued is not null && Derives(held, _valued) ? mark : null;

    internal AttributeData? Closed(ITypeSymbol type) => Mark(type) is { AttributeClass: var held } mark && (_valued is null || !Derives(held, _valued)) ? mark : null;

    internal bool SmartEnum(ITypeSymbol type) => Among(Mark(type)?.AttributeClass, _enumerated);

    internal bool RegularUnion(ITypeSymbol type) => Among(Mark(type)?.AttributeClass, _regular);

    internal bool KeyMember(ITypeSymbol owner, ISymbol member) {
        bool Selected(AttributeData mark, string option, string value) => mark.NamedArguments.FirstOrDefault(named => string.Equals(named.Key, option, StringComparison.Ordinal)).Value is { Type: INamedTypeSymbol type, Value: { } chosen }
            && type.GetMembers(value).OfType<IFieldSymbol>().Any(field => Equals(field.ConstantValue, chosen));
        return member is IPropertySymbol or IFieldSymbol && _keyed is not null && Closed(owner) is { AttributeClass: var attribute } mark && Same(attribute, _keyed)
            && string.Equals(member.Name, mark.NamedArguments.Where(static named => named.Key is "KeyMemberName").Select(static named => named.Value.Value).OfType<string>().FirstOrDefault()
                ?? (Selected(mark, "KeyMemberAccessModifier", "Private") && Selected(mark, "KeyMemberKind", "Field") ? "_key" : "Key"), StringComparison.Ordinal);
    }

    private AttributeData? Mark(ITypeSymbol type) => _marks.GetOrAdd(type, held => held.GetAttributes().FirstOrDefault(data => _kinds.Any(kind => Derives(data.AttributeClass, kind))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ClosedCatchAllAnalyzer() : RasmAnalyzer(Descriptors.ClosedCatchAll) {
    protected override void Start(CompilationStartAnalysisContext start) {
        Generated generated = Generated.For(start.Compilation);
        INamedTypeSymbol? Owned(ITypeSymbol type, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            return type switch {
                INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(element => Owned(element.Type, token)).FirstOrDefault(static owner => owner is not null),
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable => Owned(nullable.TypeArguments[0], token),
                INamedTypeSymbol named when generated.Closed(named) is not null => named,
                _ => null,
            };
        }
        (INamedTypeSymbol Owner, Func<IOperation, bool> Case)? Union(IOperation subject, CancellationToken token) =>
            Stripped(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.KeyMember(owner, member) =>
                    (owner, static test => test is IConstantPatternOperation or IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue.HasValue)),
                IPropertyReferenceOperation { Instance.Type: INamedTypeSymbol owner, Property.Type.SpecialType: SpecialType.System_Object }
                    when generated.AdHoc is { } adHoc && generated.Closed(owner) is { AttributeClass: { } union } mark && Derives(union, adHoc)
                        && union.TypeArguments.AddRange(mark.ConstructorArguments.Select(static held => held.Value).OfType<ITypeSymbol>()) is { IsEmpty: false } cases =>
                    (owner, test => test is IPatternOperation { NarrowedType: var narrowed } && cases.Any(held => SymbolEqualityComparer.Default.Equals(held, narrowed))),
                _ when subject.Type is { } type && Owned(type, token) is { } owner => (owner, test =>
                    (test is IPatternOperation { NarrowedType: var narrowed } && ((!Same(narrowed, owner) && Derives(narrowed, owner)) || Among(narrowed, owner.UnionCaseTypes)))
                    || (test is IFieldReferenceOperation { Field: { IsStatic: true, Type: var item } } && Same(item, owner))),
                _ => null,
            };
        Report<IOperation>(start, [OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) =>
            Dispatch(operation) is ( { } subject, var arms) && Union(subject, analysis.CancellationToken) is ( { } owner, var names)
            && arms.Any(arm => !CatchAllArmAnalyzer.CatchesAll(arm, analysis.CancellationToken) && ((arm.Test is { } test && test.DescendantsAndSelf().Any(names)) || (arm.Guard is { } guard && guard.DescendantsAndSelf().Any(names))))
                ? arms.Where(arm => CatchAllArmAnalyzer.CatchesAll(arm, analysis.CancellationToken)).Select(arm => Diagnostic.Create(Descriptors.ClosedCatchAll, arm.Arm.Syntax.GetLocation(), owner.Name))
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrowingFactoryAnalyzer() : RasmAnalyzer(Descriptors.ThrowingFactory) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (Declared(start.Compilation, "M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)").FirstOrDefault() is not { Name: var validator }
            || Declared(start.Compilation, "M:Thinktecture.ISmartEnum`3.Get(`0)").FirstOrDefault() is not { Name: var lookup }
            || Declared(start.Compilation, "P:Thinktecture.ValueObjectAttributeBase.CreateFactoryMethodName").FirstOrDefault() is not { Name: var factories }) return;
        Generated generated = Generated.For(start.Compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        bool Throwing(IMethodSymbol method) =>
            method is { IsStatic: true, ContainingType: { } owner } && Same(method.ReturnType, owner) && generated.ValueObject(owner) is { } mark
            && owner.GetMembers(mark.NamedArguments.FirstOrDefault(setting => string.Equals(setting.Key, factories, StringComparison.Ordinal)).Value.Value as string ?? "Create").Any(factory => Same(factory, method))
            && owner.GetMembers(validator).OfType<IMethodSymbol>().Any(validate => validate is { IsStatic: true, Parameters: { IsEmpty: false } parameters } && parameters[parameters.Length - 1] is { RefKind: RefKind.Out } made && Same(made.Type, owner))
            && owner.GetMembers(Generated.Hook).OfType<IMethodSymbol>().Any(static hook => hook.PartialImplementationPart is not null || !hook.IsPartialDefinition);
        INamedTypeSymbol? exception = types.GetOrCreateTypeByMetadataName("System.Exception");
        INamedTypeSymbol? parsable = types.GetOrCreateTypeByMetadataName("System.IParsable`1");
        bool Raising(IMethodSymbol method) =>
            method.IsStatic && ((exception is not null && Derives(method.ContainingType, exception)) || Throwing(method)
                || (Same(method.ReturnType, method.ContainingType) && generated.SmartEnum(method.ContainingType) && method.ContainingType.GetMembers(lookup).Any(found => Same(found, method)))
                || (method is { Name: nameof(DateTime.Parse) or nameof(DateTime.ParseExact) } && method.ContainingType.AllInterfaces.Any(face => Same(face, parsable))));
        static string Passed(IMethodReferenceOperation group) =>
            (Consumer(group) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation call } && Receiver(call) is { } receiver
                ? receiver.Syntax
                : group.Syntax).ToString();
        bool lifting = LanguageExtTypes.For(start.Compilation).Fin is not null;
        const string Hooked = $"caller data inside `{Generated.Hook}`";
        const string Assigned = "assign `validationError` and return";
        static string Returned(IMethodSymbol method) => $"return `Fin<{method.ContainingType.Name}>` through `Validate`";
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) =>
            (operation, analysis.ContainingSymbol is IMethodSymbol { Name: Generated.Hook, IsStatic: true, ContainingType: { } owner } && generated.ValueObject(owner) is not null) switch {
                (IThrowOperation, true) => [Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), "throw", Hooked, Assigned)],
                (IInvocationOperation { TargetMethod: var method }, true) when Raising(method) => [Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), Label(method), Hooked, Assigned)],
                (IConversionOperation { OperatorMethod: { Name: WellKnownMemberNames.ExplicitConversionName } method }, true) when Same(method.ReturnType, method.ContainingType)
                    && (generated.ValueObject(method.ContainingType) is not null || generated.SmartEnum(method.ContainingType)) =>
                    [Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), $"({method.ContainingType.Name})", Hooked, Assigned)],
                (_, var hooked) when hooked || !lifting || Member(Enclosing(analysis.ContainingSymbol)) is IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true } => [],
                (IInvocationOperation invocation, _) when Throwing(invocation.TargetMethod)
                    && invocation.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).Select(Variable).FirstOrDefault(static held => held is not (null or ILocalSymbol { HasConstantValue: true })) is { } read =>
                    [Diagnostic.Create(Descriptors.ThrowingFactory, invocation.Syntax.GetLocation(), Label(invocation.TargetMethod), $"`{read.Name}` from the caller", Returned(invocation.TargetMethod))],
                (IMethodReferenceOperation group, _) when Throwing(group.Method) =>
                    [Diagnostic.Create(Descriptors.ThrowingFactory, group.Syntax.GetLocation(), Label(group.Method), $"`{Passed(group)}` from the caller", Returned(group.Method))],
                _ => [],
            });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundAnalyzer() : RasmAnalyzer(Descriptors.OneSidedBound) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<ISymbol> finiteness = Declared(start.Compilation,
            "M:System.Numerics.INumberBase`1.IsFinite(`0)", "M:System.Numerics.INumberBase`1.IsNormal(`0)", "M:System.Numerics.INumberBase`1.IsInfinity(`0)",
            "M:System.Numerics.INumberBase`1.IsPositiveInfinity(`0)", "M:System.Numerics.INumberBase`1.IsNegativeInfinity(`0)");
        if (finiteness.IsEmpty || WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("System.Numerics.IFloatingPointIeee754`1") is not { } floating) return;
        Generated generated = Generated.For(start.Compilation);
        bool Finite(IMethodSymbol method) =>
            Among(method, finiteness) || method.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(member => Among(member, finiteness) && Implements(method, member));
        start.RegisterOperationBlockAction(block => {
            if (block.OwningSymbol is not IMethodSymbol { Name: Generated.Hook, IsStatic: true, ContainingType: { } owner } hook || generated.ValueObject(owner) is null) return;
            ImmutableArray<IOperation> operations = [.. block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())];
            foreach (Diagnostic found in hook.Parameters
                .Where(value => value.Type.AllInterfaces.Any(face => Same(face, floating))
                    && !operations.OfType<IInvocationOperation>().Any(call => Finite(call.TargetMethod) && call.Arguments.Any(argument => Refers(argument.Value, value)))
                    && operations.SelectMany(operation => Sides(operation, value)).Distinct().Count() is 1)
                .Select(static value => Diagnostic.Create(Descriptors.OneSidedBound, value.Locations.FirstOrDefault(), value.Name, value.Type.ToDisplayString(s_shown))))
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumScanAnalyzer() : RasmAnalyzer(Descriptors.EnumScan) {
    protected override void Start(CompilationStartAnalysisContext start) {
        Generated generated = Generated.For(start.Compilation);
        bool Keyed(IOperation read, IParameterSymbol item, ITypeSymbol owner) =>
            Stripped(read) is IMemberReferenceOperation { Instance: { } instance, Member: var member } && Same(Variable(Stripped(instance)), item) && generated.KeyMember(owner, member);
        static bool Probe(IOperation value, IParameterSymbol item) => !value.DescendantsAndSelf().Any(held => Same(Variable(held), item));
        bool Matched(IOperation? body, IParameterSymbol item, ITypeSymbol owner) =>
            body switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } =>
                    (Keyed(left, item, owner) && Probe(right, item)) || (Keyed(right, item, owner) && Probe(left, item)),
                IInvocationOperation { TargetMethod.Name: nameof(Equals), Instance: { } read, Arguments: [var probe] } => Keyed(read, item, owner) && Probe(probe.Value, item),
                _ => false,
            };
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Receiver(call) is { } receiver && Stripped(receiver) is IPropertyReferenceOperation { Property: { IsStatic: true, Name: "Items", ContainingType: var owner } }
            && generated.SmartEnum(owner)
            && call.Arguments.Where(argument => argument.Value != receiver).ToImmutableArray() is [var predicate]
            && Lambda(predicate.Value) is { Symbol.Parameters: [var item] } function && Matched(Sole(function.Body), item, owner)
                ? [Diagnostic.Create(Descriptors.EnumScan, call.Syntax.GetLocation(), call.TargetMethod.Name, owner.Name)]
                : []);
    }
}
