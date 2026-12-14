using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ClosedCatchAllRule() : RuleSource(Descriptors.s_closedCatchAll) {
    private const string Called = "call generated `Switch`";

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        Generated generated = Generated.For(compilation);
        bool HasSwitch(INamedTypeSymbol owner)
            => generated.Closed(owner) is not null && Members(owner, "Switch").Any(method => !method.IsStatic && generated.Emitted(method));
        INamedTypeSymbol? Owned(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(element => Owned(element.Type)).OfType<INamedTypeSymbol>().ToImmutableArray() is [var sole] ? sole : null,
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable => Owned(nullable.TypeArguments[0]),
                INamedTypeSymbol named when Native(named) || HasSwitch(named) => named,
                _ => null,
            };
        (INamedTypeSymbol Owner, IOperation Value)? Subject(IOperation value)
            => Stripped(value) switch {
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol { IsUnion: true } owner } receiver, Property.Name: "Value" } => (owner, Stripped(receiver)),
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol owner } receiver, Property: var payload }
                    when generated.AdHoc is { } adHoc && generated.Closed(owner) is { AttributeClass: { } union } mark && Derives(union, adHoc)
                    && string.Equals(payload.Name, mark.NamedArguments.FirstOrDefault(static setting => setting.Key is "ValueMemberName").Value.Value as string ?? "Value", StringComparison.Ordinal)
                    && generated.Emitted(payload) && HasSwitch(owner) => (owner, Stripped(receiver)),
                { Type: { } type } held when Owned(type) is { } owner => (owner, held),
                _ => null,
            };
        bool Case(INamedTypeSymbol owner, ISymbol? held, CancellationToken token)
            => held switch {
                ITypeSymbol type when Native(owner) => Cases(owner, token).Any(known => Within(type, known) || (Native(known) && Case((INamedTypeSymbol)known, type, token))),
                ITypeSymbol type => generated.Cases(owner).Contains(type, SymbolEqualityComparer.Default) || (!Same(type, owner) && Derives(type, owner)),
                IFieldSymbol item => generated.SmartEnum(owner) && generated.Cases(owner).Contains(item, SymbolEqualityComparer.Default),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> Names)? Union(IOperation subject, CancellationToken token)
            => Stripped(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.KeyMember(owner, member) && HasSwitch(owner) =>
                    (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is (var owner, _) => (owner, test => Case(owner, test switch {
                    IPatternOperation pattern => pattern.NarrowedType,
                    IFieldReferenceOperation field => field.Field,
                    _ => null,
                }, token)),
                _ => null,
            };
        (IOperation Test, IOperation Value, INamedTypeSymbol Owner, ITypeSymbol Case)? Choice(IOperation operation, CancellationToken token)
            => (operation switch {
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
            && Subject(tested) is (var owner, var subject) && Case(owner, held, token)
                ? (test, subject, owner, held)
                : null;
        return [
            new Rule.Operations<IOperation>([OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) =>
                Dispatch(operation) is ( { } subject, var arms) && Union(subject, analysis.CancellationToken) is ( { } owner, var names)
                && arms.Any(arm => !CatchAllArmRule.CatchesAll(arm.Test, arm.Guard) && new[] { arm.Test, arm.Guard }.OfType<IOperation>().Any(part => part.DescendantsAndSelf().Any(names)))
                    ? arms.Where(static arm => CatchAllArmRule.CatchesAll(arm.Test, arm.Guard)).SelectMany(arm => (Native(owner), arm.Arm) switch {
                        (true, ISwitchExpressionArmOperation caught) when SymbolEqualityComparer.Default.Equals(Stripped(subject).Type, owner) =>
                            Caught((ISwitchExpressionOperation)operation, caught, owner, analysis.CancellationToken),
                        (true, _) => [Diagnostic.Create(Descriptors.s_closedCatchAll, arm.Arm.Syntax.GetLocation(), "Catch-all arm", owner.Name, Switched(subject))],
                        _ => [Diagnostic.Create(Descriptors.s_closedCatchAll, arm.Arm.Syntax.GetLocation(), "Catch-all arm", owner.Name, Called)],
                    })
                    : []),
            new Rule.Operations<IOperation>([OperationKind.Conditional, OperationKind.Coalesce], (operation, analysis) =>
                Choice(operation, analysis.CancellationToken) is (var test, var value, var owner, var held)
                && !(Consumer(operation) is { } enclosing && Fallback(enclosing) == operation
                    && Choice(enclosing, analysis.CancellationToken) is (_, var before, var earlier, _) && Same(earlier, owner) && Reads(before, value))
                && Chain(Fallback(operation), Fallback).Select(next => Choice(next, analysis.CancellationToken))
                    .TakeWhile(next => next is (_, var other, var target, _) && Same(target, owner) && Reads(other, value))
                    .Any(next => next is (_, _, _, var named) && !Same(named, held))
                    ? [Diagnostic.Create(Descriptors.s_closedCatchAll, test.Syntax.GetLocation(), "Conditional dispatch", owner.Name, Native(owner) ? Switched(value) : Called)]
                    : []),
        ];

        static string Switched(IOperation value) => $"name every case in a `switch` expression over `{value.Syntax}`";

        static IOperation? Test(IOperation operation)
            => operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var first } => Test(Stripped(first)),
                IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation }
                    or IIsTypeOperation { IsNegated: false } => operation,
                _ => null,
            };

        static IOperation? Fallback(IOperation operation)
            => operation switch {
                IConditionalOperation { Type: not null, WhenFalse: { } fallback } => Stripped(fallback),
                ICoalesceOperation { WhenNull: var fallback } => Stripped(fallback),
                _ => null,
            };

        static bool Reads(IOperation left, IOperation right)
            => Same(Variable(left), Variable(right))
            || (left is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                && right is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance });
    }

    // --- [CASES]

    private static bool Native(ITypeSymbol type) => type.IsUnion || type.IsClosed;

    private static bool Within(ITypeSymbol type, ITypeSymbol known) => Bases(type).Concat(type.AllInterfaces).Contains(known, SymbolEqualityComparer.Default);

    private static ImmutableArray<ITypeSymbol> Cases(ITypeSymbol owner, CancellationToken token)
        => owner switch {
            { IsUnion: true } => [.. owner.UnionCaseTypes],
            { IsClosed: true } => [.. owner.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes],
            _ => [],
        };

    private static ImmutableArray<ITypeSymbol> Unnamed(ITypeSymbol owner, ImmutableArray<ITypeSymbol> named, CancellationToken token)
        => [
            .. Cases(owner, token).Where(known => !named.Any(held => Within(known, held))).SelectMany(known =>
                Native(known) && Unnamed(known, named, token) is var inner && inner.Length < Cases(known, token).Length ? inner : [known]),
        ];

    private static IEnumerable<ITypeSymbol> Named(IPatternOperation pattern)
        => pattern switch {
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => [.. Named(either.LeftPattern), .. Named(either.RightPattern)],
            IDeclarationPatternOperation { MatchedType: { } type } => [type],
            ITypePatternOperation { MatchedType: var type } => [type],
            IRecursivePatternOperation { MatchedType: var type } whole when whole.DeconstructionSubpatterns.Concat(whole.PropertySubpatterns.Select(static part => part.Pattern)).All(static part => CatchAllArmRule.CatchesAll(part, guard: null)) => [type],
            _ => [],
        };

    // --- [ARMS]

    private static IEnumerable<Diagnostic> Caught(ISwitchExpressionOperation switched, ISwitchExpressionArmOperation arm, INamedTypeSymbol owner, CancellationToken token) {
        SemanticModel model = switched.SemanticModel!;
        ImmutableArray<ITypeSymbol> unnamed = Unnamed(owner, [.. switched.Arms.Where(static held => held.Guard is null).SelectMany(static held => Named(held.Pattern))], token);
        bool absent = switched.Value.Type is { IsReferenceType: true } && model.GetTypeInfo(switched.Value.Syntax, token).Nullability.FlowState is not NullableFlowState.NotNull;
        return (unnamed, absent) switch {
            ([], false) => [Edit.Report(Descriptors.s_closedCatchAll, arm.Syntax.GetLocation(), Deleted(switched, arm, model, token), "Catch-all arm", owner.Name, "delete it, as every case has an arm")],
            ([], true) => [Edit.Report(Descriptors.s_closedCatchAll, arm.Syntax.GetLocation(), Replaced(arm, $"null"), "Catch-all arm", owner.Name, "write `null` in its place")],
            _ when (owner.IsClosed && !owner.GetClosedDerivedTypeInfo(token).IsComplete) || unnamed.Any(known => !model.IsAccessible(arm.Syntax.SpanStart, known)) || CatchAllArmRule.Projects(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol) => [],
            _ => [Edit.Report(Descriptors.s_closedCatchAll, arm.Syntax.GetLocation(),
                Replaced(arm, FormattableStringFactory.Create(string.Join(" or ", Enumerable.Range(0, unnamed.Length).Select(static at => $"{{{at.ToString(CultureInfo.InvariantCulture)}}}").Concat(absent ? ["null"] : [])), [.. unnamed])),
                "Catch-all arm", owner.Name, $"write `{string.Join(" or ", unnamed.Select(known => known.ToMinimalDisplayString(model, arm.Syntax.SpanStart)).Concat(absent ? ["null"] : []))}` in its place")],
        };
    }

    private static ImmutableArray<(Location Target, FormattableString Replacement)> Replaced(ISwitchExpressionArmOperation arm, FormattableString pattern)
        => arm.Pattern is IDiscardPatternOperation ? [(arm.Pattern.Syntax.GetLocation(), pattern)] : [];

    private static ImmutableArray<(Location Target, FormattableString Replacement)> Deleted(ISwitchExpressionOperation switched, ISwitchExpressionArmOperation arm, SemanticModel model, CancellationToken token)
        => switched.Syntax is SwitchExpressionSyntax syntax && syntax.Arms.IndexOf((SwitchExpressionArmSyntax)arm.Syntax) is > 0 and var at
        && SymbolEqualityComparer.IncludeNullability.Equals(model.GetTypeInfo(syntax, token).Type, model.GetSpeculativeTypeInfo(syntax.SpanStart, syntax.WithArms(syntax.Arms.RemoveAt(at)), SpeculativeBindingOption.BindAsExpression).Type)
            ? [(Location.Create(syntax.SyntaxTree, arm.Syntax.GetLastToken().GetNextToken() is var next && next.IsKind(SyntaxKind.CommaToken)
                ? TextSpan.FromBounds(arm.Syntax.FullSpan.Start, next.FullSpan.End)
                : TextSpan.FromBounds(syntax.Arms[at - 1].Span.End, arm.Syntax.Span.End)), $"")]
            : [];
}

public sealed class ThrowingFactoryRule() : RuleSource(Descriptors.s_throwingFactory) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
        => (Declared(compilation, "M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)").FirstOrDefault(),
            Declared(compilation, "M:Thinktecture.ISmartEnum`3.Get(`0)").FirstOrDefault(),
            Declared(compilation, "P:Thinktecture.ValueObjectAttributeBase.CreateFactoryMethodName").FirstOrDefault()) is ( { Name: var validator }, { Name: var lookup }, { Name: var factories })
            ? Raised(compilation, validator, lookup, factories)
            : [];

    private static IEnumerable<Rule> Raised(Compilation compilation, string validator, string lookup, string factories) {
        Generated generated = Generated.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        bool Throwing(IMethodSymbol method)
            => method is { IsStatic: true, ContainingType: { } owner } && Same(method.ReturnType, owner) && generated.ValueObject(owner) is { } mark
            && generated.Emitted(method)
            && owner.GetMembers(mark.NamedArguments.FirstOrDefault(setting => string.Equals(setting.Key, factories, StringComparison.Ordinal)).Value.Value as string ?? "Create").Any(factory => Same(factory, method))
            && owner.GetMembers(validator).OfType<IMethodSymbol>().Any(validate => validate is { IsStatic: true, Parameters: [.., { RefKind: RefKind.Out } made] } && Same(made.Type, owner))
            && owner.GetMembers(Generated.Hook).OfType<IMethodSymbol>().Any(hook => generated.ValidationHook(hook.PartialImplementationPart ?? hook) is not null);
        INamedTypeSymbol? exception = types.GetOrCreateTypeByMetadataName("System.Exception");
        INamedTypeSymbol? parsable = types.GetOrCreateTypeByMetadataName("System.IParsable`1");
        bool Raising(IMethodSymbol method)
            => method.IsStatic && ((exception is not null && Same(method.ContainingAssembly, exception.ContainingAssembly)
                    && Derives(method.ContainingType, exception) && method.Name.StartsWith("Throw", StringComparison.Ordinal)) || Throwing(method)
                || (Same(method.ReturnType, method.ContainingType) && generated.SmartEnum(method.ContainingType) && string.Equals(method.Name, lookup, StringComparison.Ordinal) && generated.Emitted(method))
                || (method is { Name: nameof(DateTime.Parse) or nameof(DateTime.ParseExact) } && method.ContainingType.AllInterfaces.Any(face => Same(face, parsable))));
        static string Passed(IMethodReferenceOperation group)
            => (Consumer(group) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation call } && Receiver(call) is { } receiver
                ? receiver.Syntax
                : group.Syntax).ToString();
        bool lifting = LanguageExtTypes.For(compilation).Fin is not null;
        const string Hooked = $"caller data inside `{Generated.Hook}`";
        const string Assigned = "assign `validationError` and return";
        static string Returned(IMethodSymbol method) => $"return `Fin<{method.ContainingType.Name}>` through `Validate`";
        return [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) =>
            (operation, generated.ValidationHook(analysis.ContainingSymbol) is not null) switch {
                (IThrowOperation, true) => [Diagnostic.Create(Descriptors.s_throwingFactory, operation.Syntax.GetLocation(), "throw", Hooked, Assigned)],
                (IInvocationOperation { TargetMethod: var method }, true) when Raising(method) => [Diagnostic.Create(Descriptors.s_throwingFactory, operation.Syntax.GetLocation(), Label(method), Hooked, Assigned)],
                (IConversionOperation { OperatorMethod: { Name: WellKnownMemberNames.ExplicitConversionName } method }, true) when Same(method.ReturnType, method.ContainingType)
                    && generated.Emitted(method) && (generated.ValueObject(method.ContainingType) is not null || generated.SmartEnum(method.ContainingType)) =>
                    [Diagnostic.Create(Descriptors.s_throwingFactory, operation.Syntax.GetLocation(), $"({method.ContainingType.Name})", Hooked, Assigned)],
                (_, var hooked) when hooked || !lifting || Member(Enclosing(analysis.ContainingSymbol)) is IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true } => [],
                (IInvocationOperation invocation, _) when Throwing(invocation.TargetMethod)
                    && invocation.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).Select(Variable).FirstOrDefault(static held => held is not (null or ILocalSymbol { HasConstantValue: true })) is { } read =>
                    [Diagnostic.Create(Descriptors.s_throwingFactory, invocation.Syntax.GetLocation(), Label(invocation.TargetMethod), $"`{read.Name}` from the caller", Returned(invocation.TargetMethod))],
                (IMethodReferenceOperation group, _) when Throwing(group.Method) =>
                    [Diagnostic.Create(Descriptors.s_throwingFactory, group.Syntax.GetLocation(), Label(group.Method), $"`{Passed(group)}` from the caller", Returned(group.Method))],
                _ => [],
            })];
    }
}

public sealed class OneSidedBoundRule() : RuleSource(Descriptors.s_oneSidedBound) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<ISymbol> finiteness = Declared(compilation,
            "M:System.Numerics.INumberBase`1.IsFinite(`0)", "M:System.Numerics.INumberBase`1.IsNormal(`0)", "M:System.Numerics.INumberBase`1.IsInfinity(`0)",
            "M:System.Numerics.INumberBase`1.IsPositiveInfinity(`0)", "M:System.Numerics.INumberBase`1.IsNegativeInfinity(`0)");
        Generated generated = Generated.For(compilation);
        return !finiteness.IsEmpty && WellKnownTypeProvider.GetOrCreate(compilation).GetOrCreateTypeByMetadataName("System.Numerics.IFloatingPointIeee754`1") is { } floating
            ? [new BlockRule(block =>
                generated.ValidationHook(block.OwningSymbol) is { Parameters: [var error, .. var inputs] }
                    && block.OperationBlocks.SelectMany(static body => body.DescendantsAndSelf()).ToImmutableArray() is var operations
                    ? inputs.Where(input => input.Type.AllInterfaces.Any(face => Same(face, floating))
                            && !operations.Any(held => Refers(held, input) && Written(held))
                            && operations.Any(held => Bounded(held, input))
                            && new[] { double.NegativeInfinity, double.PositiveInfinity }.Any(infinity =>
                                block.OperationBlocks.SelectMany(body => Validation(body, (true, false), error, input, infinity)).Any(static result => result.Accepted is true)))
                        .Select(static input => Diagnostic.Create(Descriptors.s_oneSidedBound, input.Locations.FirstOrDefault(), input.Name, input.Type.ToDisplayString(s_shown)))
                    : [])]
            : [];

        bool? Condition(IOperation operation, IParameterSymbol input, double infinity)
            => Stripped(operation) switch {
                { ConstantValue.Value: bool known } => known,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var test } => !Condition(test, input, infinity),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } both =>
                    Both(Condition(both.LeftOperand, input, infinity), Condition(both.RightOperand, input, infinity)),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.Or, OperatorMethod: null } either =>
                    !Both(!Condition(either.LeftOperand, input, infinity), !Condition(either.RightOperand, input, infinity)),
                IBinaryOperation binary => Compare(binary.OperatorKind, Number(binary.LeftOperand, input, infinity), Number(binary.RightOperand, input, infinity)),
                IIsPatternOperation { Value: var value, Pattern: var pattern } => Pattern(pattern, Number(value, input, infinity)),
                IInvocationOperation { Arguments: [{ Value: var value }], TargetMethod: var method }
                    when Refers(value, input) && Fulfills(method, held => Among(held, finiteness)) => method.Name switch {
                        "IsInfinity" => true,
                        "IsPositiveInfinity" => double.IsPositiveInfinity(infinity),
                        "IsNegativeInfinity" => double.IsNegativeInfinity(infinity),
                        _ => false,
                    },
                _ => null,
            };

        IEnumerable<(bool? Accepted, bool Returned)> Validation(IOperation? operation, (bool? Accepted, bool Returned) path, IParameterSymbol error, IParameterSymbol input, double infinity)
            => (operation, path.Returned) switch {
                (null or IAnonymousFunctionOperation or ILocalFunctionOperation, _) or (_, true) => [path],
                (IMethodBodyBaseOperation { BlockBody: { } body }, _) => Validation(body, path, error, input, infinity),
                (IMethodBodyBaseOperation { ExpressionBody: { } body }, _) => Validation(body, path, error, input, infinity),
                (IBlockOperation body, _) => body.Operations.Aggregate(ImmutableArray.Create(path),
                    (paths, step) => [.. paths.SelectMany(held => Validation(step, held, error, input, infinity)).Distinct()]),
                (IExpressionStatementOperation statement, _) => Validation(statement.Operation, path, error, input, infinity),
                (IConditionalOperation { Type: null } branch, _) => Choices(Condition(branch.Condition, input, infinity), branch.WhenTrue, branch.WhenFalse)
                    .SelectMany(step => Validation(step, path, error, input, infinity)),
                (ISimpleAssignmentOperation { Target: var target, Value: var value }, _) when Refers(target, error) =>
                    Assigned(value, input, infinity).Select(static result => (result, false)),
                (IReturnOperation, _) => [(path.Accepted, true)],
                (IThrowOperation, _) => [],
                ( { } held, _) when held.DescendantsAndSelf().Any(item => item is IReturnOperation or IThrowOperation || (Refers(item, error) && Written(item))) => [(null, false)],
                _ => [path],
            };

        IEnumerable<bool?> Assigned(IOperation operation, IParameterSymbol input, double infinity)
            => Stripped(operation) switch {
                IConditionalOperation branch => Choices(Condition(branch.Condition, input, infinity), branch.WhenTrue, branch.WhenFalse)
                    .OfType<IOperation>().SelectMany(held => Assigned(held, input, infinity)),
                ISwitchExpressionOperation dispatched => Dispatched(dispatched, Number(dispatched.Value, input, infinity), input, infinity), { ConstantValue: { HasValue: true, Value: null } } or IDefaultValueOperation => [true],
                IObjectCreationOperation => [false],
                IThrowOperation => [],
                _ => [null],
            };

        IEnumerable<bool?> Dispatched(ISwitchExpressionOperation switched, double? value, IParameterSymbol input, double infinity)
            => switched.Arms.Aggregate((Matches: Enumerable.Empty<bool?>(), Remaining: true), (held, arm) =>
                held.Remaining && Both(Pattern(arm.Pattern, value), arm.Guard is null ? true : Condition(arm.Guard, input, infinity)) is var match && match is not false
                    ? (held.Matches.Concat(Assigned(arm.Value, input, infinity)), match is null)
                    : held).Matches;

        static IEnumerable<IOperation?> Choices(bool? condition, IOperation whenTrue, IOperation? otherwise)
            => condition switch { true => [whenTrue], false => [otherwise], null => [whenTrue, otherwise] };

        static bool? Both(bool? left, bool? right)
            => (left, right) switch { (false, _) or (_, false) => false, (true, true) => true, _ => null };

        static bool Refers(IOperation operation, IParameterSymbol parameter)
            => Stripped(operation) is IParameterReferenceOperation read && Same(read.Parameter, parameter);

        static double? Number(IOperation operation, IParameterSymbol input, double infinity)
            => Refers(operation, input) ? infinity : Constant(operation);

        static double? Constant(IOperation operation)
            => Stripped(operation).ConstantValue.Value is IConvertible value and not (string or bool or char) ? value.ToDouble(CultureInfo.InvariantCulture) : null;

        static bool Ordered(BinaryOperatorKind kind) => kind is BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual
            or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual;

        static bool? Compare(BinaryOperatorKind kind, double? left, double? right)
            => (left, right) is (var first and not null, var second and not null) ? kind switch {
                BinaryOperatorKind.LessThan => first < second,
                BinaryOperatorKind.LessThanOrEqual => first <= second,
                BinaryOperatorKind.GreaterThan => first > second,
                BinaryOperatorKind.GreaterThanOrEqual => first >= second,
                BinaryOperatorKind.Equals => first == second,
                BinaryOperatorKind.NotEquals => first != second,
                _ => null,
            } : null;

        static bool? Pattern(IPatternOperation pattern, double? number)
            => pattern switch {
                IDiscardPatternOperation => true,
                INegatedPatternOperation negated => !Pattern(negated.Pattern, number),
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And } both => Both(Pattern(both.LeftPattern, number), Pattern(both.RightPattern, number)),
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => !Both(!Pattern(either.LeftPattern, number), !Pattern(either.RightPattern, number)),
                IRelationalPatternOperation relational => Compare(relational.OperatorKind, number, Constant(relational.Value)),
                IConstantPatternOperation constant => Compare(BinaryOperatorKind.Equals, number, Constant(constant.Value)),
                _ => null,
            };

        static bool Bounded(IOperation operation, IParameterSymbol input)
            => operation switch {
                IBinaryOperation binary when Ordered(binary.OperatorKind) => Refers(binary.LeftOperand, input) || Refers(binary.RightOperand, input),
                IIsPatternOperation test when Refers(test.Value, input) => test.Pattern.DescendantsAndSelf().Any(static pattern => pattern is IRelationalPatternOperation),
                ISwitchExpressionOperation test when Refers(test.Value, input) => test.Arms.Any(static arm => arm.Pattern.DescendantsAndSelf().Any(static pattern => pattern is IRelationalPatternOperation)),
                _ => false,
            };
    }
}

public sealed class EnumScanRule() : RuleSource(Descriptors.s_enumScan) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        Generated generated = Generated.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        LanguageExtTypes languageExt = LanguageExtTypes.For(compilation);
        ImmutableArray<ISymbol> listings = Declared(compilation, "P:Thinktecture.ISmartEnum`3.Items");
        ImmutableArray<string> searches = [nameof(Enumerable.First), nameof(Enumerable.FirstOrDefault), nameof(Enumerable.Single), nameof(Enumerable.SingleOrDefault), nameof(Enumerable.Any)];
        ImmutableArray<IMethodSymbol> lookups = listings.IsEmpty
            ? []
            : [
                .. Members(types.Resolved(typeof(Enumerable)), searches),
                .. Members(types.GetOrCreateTypeByMetadataName("System.Linq.ImmutableArrayExtensions"), searches),
                .. languageExt.Methods("Find", "Exists"),
            ];
        ImmutableArray<IMethodSymbol> filters = Members(types.Resolved(typeof(Enumerable)), nameof(Enumerable.Where));
        ImmutableArray<IMethodSymbol> sequences = Members(languageExt.Prelude, "toSeq");
        ImmutableArray<ISymbol> keys = Declared(compilation, "M:Thinktecture.IConvertible`1.ToValue");
        ImmutableArray<ISymbol> stringEquals = Declared(compilation,
            "M:System.String.Equals(System.String,System.StringComparison)", "M:System.String.Equals(System.String,System.String,System.StringComparison)");
        ImmutableArray<ISymbol> ordinaryEquals = Declared(compilation,
            "M:System.Object.Equals(System.Object)", "M:System.Object.Equals(System.Object,System.Object)", "M:System.IEquatable`1.Equals(`0)", "M:System.String.Equals(System.String,System.String)");
        ImmutableArray<ISymbol> comparerEquals = Declared(compilation, "M:System.StringComparer.Equals(System.String,System.String)");
        ImmutableArray<ISymbol> ordinal = Declared(compilation, "P:System.StringComparer.Ordinal");
        ImmutableArray<ISymbol> ordinalIgnoreCase = Declared(compilation, "P:System.StringComparer.OrdinalIgnoreCase");
        INamedTypeSymbol? keyComparer = types.GetOrCreateTypeByMetadataName("Thinktecture.KeyMemberEqualityComparerAttribute`2");
        INamedTypeSymbol? ordinalAccessor = types.GetOrCreateTypeByMetadataName("Thinktecture.ComparerAccessors+StringOrdinal");
        INamedTypeSymbol? ordinalIgnoreCaseAccessor = types.GetOrCreateTypeByMetadataName("Thinktecture.ComparerAccessors+StringOrdinalIgnoreCase");
        bool Listed(IPropertySymbol property)
            => property.IsStatic && listings.Any(member => string.Equals(member.Name, property.Name, StringComparison.Ordinal))
            && property.ContainingType.AllInterfaces.SelectMany(face => face.GetMembers(property.Name))
                .Any(contract => Among(contract, listings) && Same(property.ContainingType.FindImplementationForInterfaceMember(contract), property));
        IPropertySymbol? Items(IOperation source) => Stripped(source) switch {
            IPropertyReferenceOperation { Property: var property } when Listed(property) => property,
            IInvocationOperation { TargetMethod: var method, Arguments: [{ Value: var input }] } when Among(method, sequences)
                && Stripped(input) is IPropertyReferenceOperation { Property: var property } && Listed(property) => property,
            _ => null,
        };
        bool Equates(IMethodSymbol method) => Fulfills(method, held => Among(held, ordinaryEquals));
        bool ReadsKey(IOperation read, IParameterSymbol item, ITypeSymbol owner) => Stripped(read) switch {
            IMemberReferenceOperation { Instance: { } instance, Member: var member } => Same(Variable(Stripped(instance)), item) && generated.KeyMember(owner, member),
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } when Among(method, keys)
                && owner is INamedTypeSymbol named && named.FindImplementationForInterfaceMember(method) is IMethodSymbol implementation
                && generated.Emitted(implementation) =>
                Same(Variable(Stripped(instance is IConversionOperation { Conversion.IsReference: true, Operand: var operand } ? operand : instance)), item),
            _ => false,
        };
        bool Keyed(IOperation read, IOperation value, IParameterSymbol item, ITypeSymbol owner, StringComparison comparison)
            => Stripped(read).Type is { } type && ReadsKey(read, item, owner)
            && Stripped(value) is { } probe && SymbolEqualityComparer.Default.Equals(probe.Type, type)
            && Chain(probe, static held => held is IMemberReferenceOperation { Instance: { } instance } ? Stripped(instance) : null).Last() is var root
            && (root is ILocalReferenceOperation or IParameterReferenceOperation or IInstanceReferenceOperation or IMemberReferenceOperation || probe.ConstantValue.HasValue)
            && !Same(Variable(root), item)
            && (type.SpecialType, Marked(owner, keyComparer)?.AttributeClass) switch {
                (SpecialType.System_String, null) => comparison is StringComparison.OrdinalIgnoreCase,
                (SpecialType.System_String, { TypeArguments: [var comparer, _] }) when Same(comparer, ordinalAccessor) => comparison is StringComparison.Ordinal,
                (SpecialType.System_String, { TypeArguments: [var comparer, _] }) when Same(comparer, ordinalIgnoreCaseAccessor) => comparison is StringComparison.OrdinalIgnoreCase,
                (_, null) => type.TypeKind is TypeKind.Enum || type.SpecialType is SpecialType.System_Boolean or SpecialType.System_Char
                    or SpecialType.System_Byte or SpecialType.System_SByte or SpecialType.System_Int16 or SpecialType.System_UInt16
                    or SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Int64 or SpecialType.System_UInt64,
                _ => false,
            };
        (IOperation Left, IOperation Right, StringComparison Comparison)? Compared(IOperation? body)
            => body is IInvocationOperation call
                ? (call, call.Arguments.Sort(static (first, second) => Nullable.Compare(first.Parameter?.Ordinal, second.Parameter?.Ordinal))) switch {
                    ( { Instance: { } read, TargetMethod: var method }, [var right, { Value.ConstantValue.Value: int kind }])
                        when Among(method, stringEquals) => (read, right.Value, (StringComparison)kind),
                    ( { Instance: null, TargetMethod: var method }, [var left, var right, { Value.ConstantValue.Value: int kind }])
                        when Among(method, stringEquals) => (left.Value, right.Value, (StringComparison)kind),
                    ( { Instance: IPropertyReferenceOperation { Property: var comparer }, TargetMethod: var method }, [var left, var right])
                        when Among(method, comparerEquals) && Among(comparer, ordinal) => (left.Value, right.Value, StringComparison.Ordinal),
                    ( { Instance: IPropertyReferenceOperation { Property: var comparer }, TargetMethod: var method }, [var left, var right])
                        when Among(method, comparerEquals) && Among(comparer, ordinalIgnoreCase) => (left.Value, right.Value, StringComparison.OrdinalIgnoreCase),
                    ( { Instance: { } read, TargetMethod: var method }, [var probe]) when Equates(method) => (read, probe.Value, StringComparison.Ordinal),
                    ( { Instance: null, TargetMethod: var method }, [var left, var right]) when Equates(method) => (left.Value, right.Value, StringComparison.Ordinal),
                    _ => null,
                } : body switch {
                    IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => (left, right, StringComparison.Ordinal),
                    IIsPatternOperation { Value: var read, Pattern: IConstantPatternOperation { Value: var probe } } => (read, probe, StringComparison.Ordinal),
                    _ => null,
                };
        return listings.IsEmpty
            ? []
            : [new Rule.Members<IInvocationOperation>([.. lookups], (call, _) =>
                Receiver(call) is { } receiver
                && (Stripped(receiver) is IInvocationOperation { TargetMethod: var filter } filtered && Among(filter, filters)
                    ? Parameterless(call) && Receiver(filtered) is { } input ? (Source: input, Predicate: Predicate(filtered, input)) : default
                    : (Source: receiver, Predicate: Predicate(call, receiver))) is ({ } source, { } predicate)
                && Items(source) is { } listed
                && Lambda(predicate.Value) is { Symbol.Parameters: [var item] } function && Compared(Sole(function.Body)) is (var left, var right, var comparison)
                && (Keyed(left, right, item, listed.ContainingType, comparison) ? right : Keyed(right, left, item, listed.ContainingType, comparison) ? left : null) is { } key
                && call.TargetMethod.Name switch {
                    nameof(Enumerable.First) or nameof(Enumerable.Single) => Edit.Bound(call, $"{listed.ContainingType}.Get({key})"),
                    nameof(Enumerable.Any) or "Exists" => Edit.Bound(call, $"{listed.ContainingType}.TryGet({key}, out _)"),
                    _ => [],
                } is var found
                    ? [Edit.Report(Descriptors.s_enumScan, call.Syntax.GetLocation(), found, call.TargetMethod.Name, listed.ContainingType.Name)]
                    : [])];

        static IArgumentOperation? Predicate(IInvocationOperation call, IOperation source) => call.Arguments switch {
            [var only] when only.Value != source => only,
            [var first, var second] when first.Value == source => second,
            [var first, var second] when second.Value == source => first,
            _ => null,
        };
    }
}

public sealed class SpanKeyLookupRule() : RuleSource(Descriptors.s_spanKeyLookup) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        Generated generated = Generated.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? readOnlySpan = types.Resolved(typeof(ReadOnlySpan<>));
        INamedTypeSymbol? comparer = types.GetOrCreateTypeByMetadataName("Thinktecture.KeyMemberEqualityComparerAttribute`2");
        INamedTypeSymbol? accessors = types.GetOrCreateTypeByMetadataName("Thinktecture.ComparerAccessors");
        ImmutableArray<ISymbol> texts = Declared(compilation, "M:System.ReadOnlySpan`1.ToString", "M:System.Span`1.ToString");
        ImmutableHashSet<string> lookups = Declared(compilation, "M:Thinktecture.ISmartEnum`3.Get(`0)", "M:Thinktecture.ISmartEnum`3.TryGet(`0,`1@)",
            "M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)").Select(static method => method.Name).ToImmutableHashSet(StringComparer.Ordinal);
        return readOnlySpan is null || comparer is null || accessors is null || texts.IsEmpty || lookups.IsEmpty
            ? []
            : [new SyntaxRule([SyntaxKind.InvocationExpression], (node, analysis) =>
                node is InvocationExpressionSyntax syntax && (syntax.Expression switch {
                    MemberAccessExpressionSyntax access => access.Name.Identifier.ValueText,
                    SimpleNameSyntax bare => bare.Identifier.ValueText,
                    _ => "",
                }) is var name && lookups.Contains(name)
                && analysis.SemanticModel.GetOperation(syntax, analysis.CancellationToken) is IInvocationOperation { TargetMethod: {
                    IsStatic: true, IsGenericMethod: false, ContainingType: var owner, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..],
                } method } call
                && Argument(call, 0) is IInvocationOperation {
                    Instance: { Syntax: ExpressionSyntax span, Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } }, TargetMethod: var materialize,
                } copy && Among(materialize, texts) && generated.SmartEnum(owner) && generated.Emitted(method)
                && (Marked(owner, comparer) switch {
                    null => true,
                    { AttributeClass.TypeArguments: [INamedTypeSymbol { ContainingType: var enclosing }, _] } => Same(enclosing, accessors),
                    _ => false,
                })
                && analysis.SemanticModel.GetSpeculativeSymbolInfo(syntax.SpanStart, syntax.ReplaceNode(copy.Syntax, span), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol {
                    ContainingType: var target, Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } key }, ..],
                } candidate && Same(target, owner) && Same(key, readOnlySpan) && generated.Emitted(candidate)
                    ? [Edit.Report(Descriptors.s_spanKeyLookup, copy.Syntax.GetLocation(), $"{span}", Label(method))]
                    : [])];
    }
}
