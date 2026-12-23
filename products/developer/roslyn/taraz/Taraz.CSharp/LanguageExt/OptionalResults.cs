using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionHandlerRule() : CompilationStartAnalyzer(Descriptors.OptionHandlerPassed, Descriptors.OptionHandlerNullable) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Matches.IsEmpty) return [];

        ISymbol? toNullable = host.Members("O:LanguageExt.OptionExtensions.ToNullable").FirstOrDefault();
        ISymbol? valueUnsafe = host.Members("O:LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions.ValueUnsafe")
            .FirstOrDefault(member => member is IMethodSymbol { Parameters: [{ Type: var type }, ..] } && IsSame(type, package.Option));
        ImmutableArray<ISymbol> identities = host.Members("O:LanguageExt.Prelude.identity");
        ISymbol? caseProperty = host.Members("P:LanguageExt.Option`1.Case").FirstOrDefault();

        // --- [HANDLERS]

        static bool IsNull(IOperation value)
            => SkipConversions(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function }
                    => SingleOperation(function.Body) is { } result && IsNull(result),
                IDefaultValueOperation { Type: { IsReferenceType: true } or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } }
                    or { ConstantValue: { HasValue: true, Value: null } } => true,
                _ => false,
            };
        static bool IsNullableOf(ITypeSymbol element, ITypeSymbol? type)
            => element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(type, element)
            : type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] }
                && SymbolEqualityComparer.Default.Equals(underlying, element);
        bool ReturnsInput(IArgumentOperation handler, CancellationToken token)
            => SkipConversions(handler.Value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: [var parameter] } function } => IsSame(parameter, SingleOperation(function.Body) switch {
                    IConversionOperation { OperatorMethod: null, Conversion.IsNullable: true, Operand: IParameterReferenceOperation input } => input.Parameter,
                    IParameterReferenceOperation input => input.Parameter,
                    _ => null,
                }),
                IDelegateCreationOperation { Target: IMethodReferenceOperation reference } => IsOneOf(reference.Method, identities),
                { Syntax: ExpressionSyntax expression, SemanticModel: { } model } when handler.Parameter?.Type.TypeKind is TypeKind.Delegate
                    => IsOneOf(model.GetSymbolInfo(expression, token).Symbol, identities),
                _ => false,
            };

        // --- [NULLABLE_READS]

        static bool IsImported(ISymbol extension, IOperation receiver)
            => receiver.SemanticModel?.LookupSymbols(receiver.Syntax.SpanStart, receiver.Type, extension.Name, includeReducedExtensionMethods: true)
                .Any(found => IsSame(found, extension)) is true;
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? NullableRead(IOperation site, IOperation option, ITypeSymbol element)
            => (element.IsReferenceType ? valueUnsafe : toNullable) is not { ContainingType: var extensions } conversion ? null
                : IsImported(conversion, option)
                    ? (Descriptors.OptionHandlerNullable, Edits.Replace(site.Syntax, $"{option}.{conversion}()"), [option.Syntax, $"{option.Syntax}.{conversion.Name}()"])
                    : (Descriptors.OptionHandlerNullable, Edits.Replace(site.Syntax, $"{extensions}.{conversion}({option})"),
                        [option.Syntax, $"{extensions.ToDisplayString()}.{conversion.Name}({option.Syntax})"]);
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? NullFallback(IInvocationOperation call, IOperation option, CancellationToken token)
            => call.TargetMethod.ContainingType is { TypeArguments: [var element] } type && IsSame(type, package.Option) && IsNullableOf(element, call.Type)
            && call.Arguments switch {
                [{ Value: var fallback }] => IsOneOf(call.TargetMethod, package.Fallbacks) && IsNull(fallback),
                [var first, var second] => IsOneOf(call.TargetMethod, package.Matches)
                    && ((ReturnsInput(first, token) && IsNull(second.Value)) || (ReturnsInput(second, token) && IsNull(first.Value))),
                _ => false,
            } ? NullableRead(call, option, element) : null;
        static bool IsAutomatic(IMethodSymbol getter, CancellationToken token)
            => getter.IsImplicitlyDeclared
            || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                && declarations.All(reference => reference.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null }));
        static bool ReadsSameValue(IOperation? first, IOperation? second, CancellationToken token)
            => (first, second) switch {
                (IFieldReferenceOperation { Field: { IsVolatile: false } field } left, IFieldReferenceOperation right) when IsSame(field, right.Field)
                    => ReadsSameValue(left.Instance, right.Instance, token),
                (IPropertyReferenceOperation { Property: { GetMethod: { } getter } property } left, IPropertyReferenceOperation right)
                    when IsSame(property, right.Property) && IsNonVirtual(getter) && HasBackingField(property) && IsAutomatic(getter, token)
                    => ReadsSameValue(left.Instance, right.Instance, token),
                (ILocalReferenceOperation left, ILocalReferenceOperation right) => IsSame(left.Local, right.Local),
                (IParameterReferenceOperation left, IParameterReferenceOperation right) => IsSame(left.Parameter, right.Parameter),
                (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
                _ => false,
            };
        static bool IsCastOf(IOperation value, IOperation option, CancellationToken token)
            => SkipConversions(value) is IConversionOperation { IsImplicit: false, Operand: var operand } && ReadsSameValue(operand, option, token);
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? TestedCast(IConditionalOperation conditional, CancellationToken token)
            => conditional is {
                Condition: IPropertyReferenceOperation { Instance: { } option, Property: { ContainingType: { TypeArguments: [var element] } type } test },
                WhenTrue: var whenTrue,
                WhenFalse: { } whenFalse,
            }
            && IsSame(type, package.Option) && IsNullableOf(element, conditional.Type)
            && ((IsOneOf(test, package.SuccessTests) && IsCastOf(whenTrue, option, token) && IsNull(whenFalse))
                || (IsOneOf(test, package.FailureTests) && IsCastOf(whenFalse, option, token) && IsNull(whenTrue)))
                ? NullableRead(conditional, option, element)
                : null;
        IOperation? CaseOwner(IOperation value)
            => SkipConversions(value) is IPropertyReferenceOperation { Instance: { } option, Property: var property } && IsSame(property, caseProperty) ? option : null;
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? CastCase(IConversionOperation cast)
            => !cast.IsImplicit && CaseOwner(cast.Operand) is { Type: INamedTypeSymbol { TypeArguments: [var element] } } option && IsNullableOf(element, cast.Type)
                ? NullableRead(cast, option, element)
                : null;
        static (IOperation Site, IOperation Value)? TestedValue(IOperation test)
            => test switch {
                IIsTypeOperation { ValueOperand: var value } => (test, value),
                IIsPatternOperation { Value: var value } => (test, value),
                _ => SwitchArms(test) is ( { } subject, _) ? (subject, subject) : null,
            };

        // --- [PASSED_HANDLERS]

        static SymbolEqualityComparer AnnotationComparer(ITypeSymbol type)
            => type.NullableAnnotation is NullableAnnotation.None ? SymbolEqualityComparer.Default : SymbolEqualityComparer.IncludeNullability;
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? PassedHandler(IInvocationOperation call, IOperation receiver, CancellationToken token)
            => call is { Arguments: [_, _] arguments, TargetMethod: { ContainingType: var type, ReturnType: var result } match } && IsOneOf(match, package.Matches)
            && arguments.FirstOrDefault(argument => ReturnsInput(argument, token))
                is { Parameter: { Name: var name, Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var input }] } } } identity
            && SymbolEqualityComparer.Default.Equals(input, result) && arguments.Remove(identity) is [{ Value: var handler, Parameter.Type: var accepted }]
            && type.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters: [{ Type: var parameter }] } && !IsSame(member, match)
                && AnnotationComparer(result).Equals(parameter, accepted) && AnnotationComparer(result).Equals(member.ReturnType, result)).ToImmutableArray() is [var single]
                ? (Descriptors.OptionHandlerPassed, Edits.Replace(call.Syntax, $"{receiver}.{single}({handler})"),
                    [match.Name, name, $"{receiver.Syntax}.{single.Name}({handler.Syntax})"])
                : null;

        // --- [FINDINGS]

        IEnumerable<Diagnostic> Find(
            IOperation operation, (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? replacement, CancellationToken token)
            => replacement is (var rule, var edit, var arguments) && !IsCapturedAsSyntax(operation, host) && operation.SemanticModel is { } model
                ? [rule.With(operation.Syntax.GetLocation(), model, [edit], token, arguments)]
                : [];
        return [
            new AnalyzerAction.MemberReference([.. package.Matches, .. package.Fallbacks], (operation, analysis) =>
                operation is IInvocationOperation { Instance: { } receiver } call
                    ? Find(call, NullFallback(call, receiver, analysis.CancellationToken) ?? PassedHandler(call, receiver, analysis.CancellationToken), analysis.CancellationToken)
                    : []),
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis) => Find(operation, CastCase((IConversionOperation)operation), analysis.CancellationToken)),
            new AnalyzerAction.Operation([OperationKind.Conditional], (operation, analysis) =>
                Find(operation, TestedCast((IConditionalOperation)operation, analysis.CancellationToken), analysis.CancellationToken)),
            new AnalyzerAction.Operation([OperationKind.IsType, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, _) =>
                TestedValue(operation) is (var site, var value) && CaseOwner(value) is { Syntax: var option } && !IsCapturedAsSyntax(operation, host)
                    ? [Diagnostic.Create(Descriptors.OptionHandlerNullable, site.Syntax.GetLocation(), option, $"{option}.Match(Some: <present>, None: <absent>)")]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionalFailureFieldRule() : CompilationStartAnalyzer(Descriptors.OptionalFailureField) {
    private sealed record Write(ISymbol Member, IMethodSymbol? Constructor, IOperation? Value, Location Site);

    private sealed class Outcomes(LanguageExtSymbols package, ImmutableArray<ISymbol> members) : ScopeAnalyzer<Write, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.SimpleAssignment, OperationKind.FieldInitializer, OperationKind.PropertyInitializer];

        protected override IEnumerable<Write> Facts(IOperation operation, OperationAnalysisContext analysis)
            => DeclaredOperations.MemberWrite(operation) is (var member, var value) && IsOneOf(member, members)
                ? operation is ISymbolInitializerOperation ? [new(member, Constructor: null, value, operation.Syntax.GetLocation())]
                    : analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                        ? [new(member, constructor, operation.Parent is IExpressionStatementOperation { Parent.Parent: IConstructorBodyOperation } ? value : null, operation.Syntax.GetLocation())]
                        : []
                : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Write> facts, SymbolAnalysisContext end) {
            ILookup<ISymbol?, Write> writes = facts.ToLookup(static ISymbol? (write) => write.Constructor, SymbolEqualityComparer.Default);
            ImmutableArray<(Write Target, ISymbol Flag, ISymbol Failure, bool Failed)> pairs = [
                .. from target in facts
                   from source in writes[target.Constructor]
                   where IsFlag(target.Member) != IsFlag(source.Member)
                   let failed = Relationship(target, source)
                   where failed is not null
                   let flag = IsFlag(target.Member)
                   select (target, flag ? target.Member : source.Member, flag ? source.Member : target.Member, failed.GetValueOrDefault()),
            ];
            return from pair in pairs
                   where pair.Failure.ContainingType.InstanceConstructors.Where(static constructor => !constructor.IsImplicitlyDeclared).All(constructor =>
                       writes[constructor].Count(write => IsSame(write.Member, pair.Flag) || IsSame(write.Member, pair.Failure)) switch {
                           2 => pairs.Any(other => IsSame(other.Target.Constructor, constructor) && IsSame(other.Flag, pair.Flag) && IsSame(other.Failure, pair.Failure) && other.Failed == pair.Failed),
                           0 => pair.Target.Constructor is null || constructor.DeclaringSyntaxReferences.Any(reference =>
                               reference.GetSyntax(end.CancellationToken) is ConstructorDeclarationSyntax { Initializer.RawKind: (int)SyntaxKind.ThisConstructorInitializer }),
                           _ => false,
                       })
                   select Diagnostic.Create(Descriptors.OptionalFailureField, pair.Target.Site, pair.Failure.Name, pair.Flag.Name,
                       package.Fin is null ? "a union with one case per result state" : "a `Fin<T>` or a union with one case per result state");
        }

        private bool? Relationship(Write target, Write source)
            => source.Value is { } stored && target.Value is { } value && Test(SkipConversions(value)) is (var input, var failed)
                && SkipConversions(input) switch {
                    IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member }
                        => IsSame(member, source.Member) && source.Site.SourceSpan.Start < target.Site.SourceSpan.Start,
                    IParameterReferenceOperation { Parameter: var parameter } read => IsSame(Variable(SkipConversions(stored)), parameter) && !References(read, parameter).Any(IsWrite),
                    _ => false,
                } ? failed : null;

        private (IOperation Input, bool Failed)? Test(IOperation value)
            => value switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } when Test(SkipConversions(operand)) is (var input, var failed) => (input, !failed),
                IPropertyReferenceOperation { Property: var property, Instance: { } instance } when IsOneOf(property, package.SuccessTests) => (instance, IsSame(instance.Type, package.Option)),
                IPropertyReferenceOperation { Property: var property, Instance: { } instance } when IsOneOf(property, package.FailureTests) => (instance, !IsSame(instance.Type, package.Option)),
                IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                    when IsNullConstant(left) || IsNullConstant(right) => (IsNullConstant(right) ? left : right, kind is BinaryOperatorKind.NotEquals),
                IIsPatternOperation { Value: var input, Pattern: IConstantPatternOperation { Value: var constant } } when IsNullConstant(constant) => (input, false),
                IIsPatternOperation { Value: var input, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation { Value: var constant } } }
                    when IsNullConstant(constant) => (input, true),
                IConditionalOperation { Condition: var condition, WhenTrue: var yes, WhenFalse: { } no }
                    when HoldsFailure(yes) is { } failed && HoldsFailure(no) == !failed
                    => SkipConversions(condition) is IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Not, Operand: var operand } ? (operand, !failed) : (condition, failed),
                _ => null,
            };

        private bool? HoldsFailure(IOperation value)
            => SkipConversions(value) switch {
                var constant when IsNullConstant(constant) => false,
                var absent when package.IsNone(absent) => false,
                var failure when package.IsRefusal(failure) => true,
                IInvocationOperation { TargetMethod: var method } when IsOneOf(method, package.Somes) => true,
                IObjectCreationOperation { Type: var type } when package.IsFailure(type) => true,
                _ => null,
            };
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        bool IsOptionalFailure(ITypeSymbol? type)
            => type switch {
                { IsReferenceType: true, NullableAnnotation: NullableAnnotation.Annotated } => package.IsFailure(type),
                INamedTypeSymbol { TypeArguments: [var element] } when IsSame(type, package.Option) => package.IsFailure(element),
                INamedTypeSymbol { TypeArguments: [var element] } when IsSame(type, package.Fin) => IsSame(element, package.Unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } when IsSame(type, package.Either) || IsSame(type, package.Validation)
                    => package.IsFailure(left) && IsSame(right, package.Unit),
                _ => false,
            };
        return [
            new AnalyzerAction.NamedType(owner => {
                ImmutableArray<ISymbol> members = [
                    .. from field in owner.GetMembers().OfType<IFieldSymbol>()
                       where field is { IsStatic: false, IsReadOnly: true }
                       let member = field.AssociatedSymbol ?? field
                       where (member is IFieldSymbol || (member is IPropertySymbol { SetMethod: null, GetMethod: { } getter } && IsNonVirtual(getter)))
                           && (IsFlag(member) || IsOptionalFailure(field.Type))
                       select member,
                ];
                return members.Any(IsFlag) && members.Any(static member => !IsFlag(member)) ? new Outcomes(package, members) : null;
            }),
        ];
    }

    private static bool IsFlag(ISymbol member) => MemberType(member)?.SpecialType is SpecialType.System_Boolean;
}
