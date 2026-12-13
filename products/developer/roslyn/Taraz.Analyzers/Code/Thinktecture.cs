using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ClosedCatchAllAnalyzer() : RuleAnalyzer(Descriptors.ClosedCatchAll) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        Generated generated = Generated.For(compilation);
        bool HasSwitch(INamedTypeSymbol owner) =>
            generated.Closed(owner) is not null && owner.GetMembers("Switch").OfType<IMethodSymbol>().Any(static method => !method.IsStatic);
        INamedTypeSymbol? Owned(ITypeSymbol type) =>
            type switch {
                INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(element => Owned(element.Type)).FirstOrDefault(static owner => owner is not null),
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable => Owned(nullable.TypeArguments[0]),
                INamedTypeSymbol named when HasSwitch(named) => named,
                _ => null,
            };
        INamedTypeSymbol? Subject(IOperation value) =>
            Stripped(value) switch {
                IPropertyReferenceOperation { Instance.Type: INamedTypeSymbol owner, Property.Type.SpecialType: SpecialType.System_Object }
                    when generated.AdHoc is { } adHoc && generated.Closed(owner) is { AttributeClass: { } union } && Derives(union, adHoc) && HasSwitch(owner) => owner,
                { Type: { } type } => Owned(type),
                _ => null,
            };
        bool Case(INamedTypeSymbol owner, ISymbol? held) =>
            held switch {
                ITypeSymbol type => Among(type, generated.Cases(owner)) || (!Same(type, owner) && Derives(type, owner)),
                IFieldSymbol { IsStatic: true, Type: var item } => Same(item, owner),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> Names)? Union(IOperation subject) =>
            Stripped(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.KeyMember(owner, member) && HasSwitch(owner) =>
                    (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is { } owner => (owner, test => Case(owner, test switch {
                    IPatternOperation pattern => pattern.NarrowedType,
                    IFieldReferenceOperation field => field.Field,
                    _ => null,
                })),
                _ => null,
            };
        (IOperation Test, IOperation Value, INamedTypeSymbol Owner, ITypeSymbol Case)? Choice(IOperation operation) =>
            (operation switch {
                IConditionalOperation { Type: not null, Condition: var condition } => Test(Stripped(condition)),
                ICoalesceOperation { Value: var value } when Stripped(value) is IConversionOperation { IsTryCast: true } cast => cast,
                _ => null,
            }) is { } test
            && (test switch {
                IIsPatternOperation { Value: var value, Pattern.NarrowedType: var narrowed } => (value, narrowed),
                IIsTypeOperation { ValueOperand: var value, TypeOperand: var narrowed } => (value, narrowed),
                IConversionOperation { Operand: var value, Type: { } narrowed } => (value, narrowed),
                _ => default,
            }) is ( { } tested, { } held)
            && Subject(tested) is { } owner && Case(owner, held)
                ? (test, Stripped(tested), owner, held)
                : null;
        return [
            new Rule.Operations<IOperation>([OperationKind.SwitchExpression, OperationKind.Switch], (operation, _) =>
                Dispatch(operation) is ( { } subject, var arms) && Union(subject) is ( { } owner, var names)
                && arms.Any(arm => !CatchAllArmAnalyzer.CatchesAll(arm.Test, arm.Guard) && new[] { arm.Test, arm.Guard }.OfType<IOperation>().Any(part => part.DescendantsAndSelf().Any(names)))
                    ? arms.Where(static arm => CatchAllArmAnalyzer.CatchesAll(arm.Test, arm.Guard))
                        .Select(arm => Diagnostic.Create(Descriptors.ClosedCatchAll, arm.Arm.Syntax.GetLocation(), "Catch-all arm", owner.Name, "Switch"))
                    : []),
            new Rule.Operations<IOperation>([OperationKind.Conditional, OperationKind.Coalesce], (operation, _) =>
                Choice(operation) is (var test, var value, var owner, var held)
                && !(Consumer(operation) is { } enclosing && Fallback(enclosing) == operation
                    && Choice(enclosing) is (_, var before, var earlier, _) && Same(earlier, owner) && Reads(before, value))
                && Chain(Fallback(operation), Fallback).Select(Choice)
                    .TakeWhile(next => next is (_, var other, var target, _) && Same(target, owner) && Reads(other, value))
                    .Any(next => next is (_, _, _, var named) && !Same(named, held))
                    ? [Diagnostic.Create(Descriptors.ClosedCatchAll, test.Syntax.GetLocation(), "Conditional dispatch", owner.Name, "Switch")]
                    : []),
        ];

        static IOperation? Test(IOperation operation) =>
            operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var first } => Test(Stripped(first)),
                IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation }
                    or IIsTypeOperation { IsNegated: false } => operation,
                _ => null,
            };

        static IOperation? Fallback(IOperation operation) =>
            operation switch {
                IConditionalOperation { Type: not null, WhenFalse: { } fallback } => Stripped(fallback),
                ICoalesceOperation { WhenNull: var fallback } => Stripped(fallback),
                _ => null,
            };

        static bool Reads(IOperation left, IOperation right) =>
            Same(Variable(left), Variable(right))
            || (left is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                && right is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrowingFactoryAnalyzer() : RuleAnalyzer(Descriptors.ThrowingFactory) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) =>
        (Declared(compilation, "M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)").FirstOrDefault(),
            Declared(compilation, "M:Thinktecture.ISmartEnum`3.Get(`0)").FirstOrDefault(),
            Declared(compilation, "P:Thinktecture.ValueObjectAttributeBase.CreateFactoryMethodName").FirstOrDefault()) is ( { Name: var validator }, { Name: var lookup }, { Name: var factories })
            ? Raised(compilation, validator, lookup, factories)
            : [];

    private static IEnumerable<Rule> Raised(Compilation compilation, string validator, string lookup, string factories) {
        Generated generated = Generated.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        bool Throwing(IMethodSymbol method) =>
            method is { IsStatic: true, ContainingType: { } owner } && Same(method.ReturnType, owner) && generated.ValueObject(owner) is { } mark
            && owner.GetMembers(mark.NamedArguments.FirstOrDefault(setting => string.Equals(setting.Key, factories, StringComparison.Ordinal)).Value.Value as string ?? "Create").Any(factory => Same(factory, method))
            && owner.GetMembers(validator).OfType<IMethodSymbol>().Any(validate => validate is { IsStatic: true, Parameters: [.., { RefKind: RefKind.Out } made] } && Same(made.Type, owner))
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
        bool lifting = LanguageExtTypes.For(compilation).Fin is not null;
        const string Hooked = $"caller data inside `{Generated.Hook}`";
        const string Assigned = "assign `validationError` and return";
        static string Returned(IMethodSymbol method) => $"return `Fin<{method.ContainingType.Name}>` through `Validate`";
        return [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) =>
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
            })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundAnalyzer() : RuleAnalyzer(Descriptors.OneSidedBound) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<ISymbol> finiteness = Declared(compilation,
            "M:System.Numerics.INumberBase`1.IsFinite(`0)", "M:System.Numerics.INumberBase`1.IsNormal(`0)", "M:System.Numerics.INumberBase`1.IsInfinity(`0)",
            "M:System.Numerics.INumberBase`1.IsPositiveInfinity(`0)", "M:System.Numerics.INumberBase`1.IsNegativeInfinity(`0)");
        Generated generated = Generated.For(compilation);
        bool Finite(IMethodSymbol method) =>
            Among(method, finiteness) || method.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(member => Among(member, finiteness) && Implements(method, member));
        return !finiteness.IsEmpty && WellKnownTypeProvider.GetOrCreate(compilation).GetOrCreateTypeByMetadataName("System.Numerics.IFloatingPointIeee754`1") is { } floating
            ? [new Rule.Blocks(block =>
                block.OwningSymbol is IMethodSymbol { Name: Generated.Hook, IsStatic: true, ContainingType: { } owner } hook && generated.ValueObject(owner) is not null
                && block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf()).ToImmutableArray() is var operations
                    ? hook.Parameters
                        .Where(value => value.Type.AllInterfaces.Any(face => Same(face, floating))
                            && !operations.OfType<IInvocationOperation>().Any(call => Finite(call.TargetMethod) && call.Arguments.Any(argument => Refers(argument.Value, value)))
                            && operations.SelectMany(operation => Sides(operation, value)).Distinct().Count() is 1)
                        .Select(static value => Diagnostic.Create(Descriptors.OneSidedBound, value.Locations.FirstOrDefault(), value.Name, value.Type.ToDisplayString(s_shown)))
                    : [])]
            : [];

        static bool Refers(IOperation operation, IParameterSymbol value) =>
            operation switch {
                IConversionOperation conversion => Refers(conversion.Operand, value),
                IParameterReferenceOperation read => SymbolEqualityComparer.Default.Equals(read.Parameter, value),
                _ => false,
            };

        static bool Lower(BinaryOperatorKind kind) => kind is BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual;

        static IOperation? Tested(IOperation pattern) =>
            pattern.Parent switch {
                IIsPatternOperation test => test.Value,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation switched } => switched.Value,
                IPatternCaseClauseOperation { Parent: ISwitchCaseOperation { Parent: ISwitchOperation switched } } => switched.Value,
                IPatternOperation combined when combined is IBinaryPatternOperation or INegatedPatternOperation => Tested(combined),
                _ => null,
            };

        static IEnumerable<bool> Sides(IOperation operation, IParameterSymbol value) =>
            operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual } compared =>
                    (Refers(compared.LeftOperand, value), Refers(compared.RightOperand, value)) switch {
                        (true, _) => [Lower(compared.OperatorKind)],
                        (_, true) => [!Lower(compared.OperatorKind)],
                        _ => [],
                    },
                IRelationalPatternOperation pattern when Tested(pattern) is { } tested && Refers(tested, value) => [Lower(pattern.OperatorKind)],
                _ => [],
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumScanAnalyzer() : RuleAnalyzer(Descriptors.EnumScan) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        Generated generated = Generated.For(compilation);
        ImmutableArray<ISymbol> listings = Declared(compilation, "P:Thinktecture.ISmartEnum`3.Items");
        ImmutableArray<ISymbol> equalities = Declared(compilation,
            "M:System.Object.Equals(System.Object)", "M:System.Object.Equals(System.Object,System.Object)", "M:System.IEquatable`1.Equals(`0)", "M:System.String.Equals(System.String,System.String)");
        bool Listed(IPropertySymbol property) =>
            property.IsStatic && property.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers())
                .Any(contract => Among(contract, listings) && Same(property.ContainingType.FindImplementationForInterfaceMember(contract), property));
        bool Equating(IMethodSymbol method) =>
            Overridden(method).Any(held => Among(held, equalities))
            || method.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(contract => Among(contract, equalities) && Implements(method, contract));
        bool Keyed(IOperation read, IParameterSymbol item, ITypeSymbol owner) =>
            Stripped(read) is IMemberReferenceOperation { Instance: { } instance, Member: var member } && Same(Variable(Stripped(instance)), item) && generated.KeyMember(owner, member);
        static bool Probe(IOperation value, IParameterSymbol item) => !value.DescendantsAndSelf().Any(held => Same(Variable(held), item));
        bool Paired(IOperation left, IOperation right, IParameterSymbol item, ITypeSymbol owner) =>
            (Keyed(left, item, owner) && Probe(right, item)) || (Keyed(right, item, owner) && Probe(left, item));
        bool Matched(IOperation? body, IParameterSymbol item, ITypeSymbol owner) =>
            body switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => Paired(left, right, item, owner),
                IIsPatternOperation { Value: var read, Pattern: IConstantPatternOperation { Value: var probe } } => Keyed(read, item, owner) && Probe(probe, item),
                IInvocationOperation { Instance: { } read, Arguments: [var probe], TargetMethod: var method } when Equating(method) => Keyed(read, item, owner) && Probe(probe.Value, item),
                IInvocationOperation { Instance: null, Arguments: [var left, var right], TargetMethod: var method } when Equating(method) => Paired(left.Value, right.Value, item, owner),
                _ => false,
            };
        return listings.IsEmpty
            ? []
            : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                Receiver(call) is { } receiver && Stripped(receiver) is IPropertyReferenceOperation { Property: var listed } && Listed(listed)
                && call.Arguments.Where(argument => argument.Value != receiver).ToImmutableArray() is [var predicate]
                && Lambda(predicate.Value) is { Symbol.Parameters: [var item] } function && Matched(Sole(function.Body), item, listed.ContainingType)
                    ? [Diagnostic.Create(Descriptors.EnumScan, call.Syntax.GetLocation(), call.TargetMethod.Name, listed.ContainingType.Name)]
                    : [])];
    }
}
