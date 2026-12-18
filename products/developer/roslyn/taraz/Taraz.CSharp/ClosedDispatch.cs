using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeParameterTestRule() : CompilationStartAnalyzer(Descriptors.TypeParameterTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? type = host.Type(typeof(Type));
        ImmutableArray<IMethodSymbol> runtime = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        bool Concrete(ITypeSymbol? tested)
            => tested is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } && IsSame(tested.ContainingAssembly, host.Compilation.Assembly);
        ITypeParameterSymbol? Origin(IOperation produced)
            => SkipConversions(produced) switch {
                ITypeOfOperation { TypeOperand: ITypeParameterSymbol input } => input,
                IInvocationOperation { Instance: { } instance } call when IsOneOf(call.TargetMethod, runtime) => SkipConversions(instance).Type as ITypeParameterSymbol,
                _ => null,
            };
        return [
            new AnalyzerAction.Operation(
                [OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion],
                (found, analysis) => {
                    if (Test(found) is ({ } site, ITypeParameterSymbol input, { } tested) && Concrete(tested) && !External(AssociatedMember(analysis.ContainingSymbol)))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeParameterTest, site.Syntax.GetLocation(), site.Syntax, input.Name, tested.Name));
                }),
            new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
                if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary
                    && IsSame(binary.LeftOperand.Type, type) && IsSame(binary.RightOperand.Type, type)
                    && (SkipConversions(binary.LeftOperand), SkipConversions(binary.RightOperand)) switch {
                        (ITypeOfOperation typed, var other) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                        (var other, ITypeOfOperation typed) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                        _ => default,
                    } is { Other: { } compared, Typed: { } concrete }
                    && !External(AssociatedMember(analysis.ContainingSymbol))
                    && host.Flow(compared, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(compared)
                        .Select(Origin).Distinct(SymbolEqualityComparer.Default).ToImmutableArray()
                        is [ITypeParameterSymbol parameter])
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeParameterTest, binary.Syntax.GetLocation(), binary.Syntax, parameter.Name, concrete.Name));
            }),
        ];
    }

    private static bool External(ISymbol owner) => OverriddenOrImplementedMembers(owner).Any(static contract => !IsInSource(contract));

    private static (IOperation Site, ITypeSymbol? Input, ITypeSymbol? Tested)? Test(IOperation operation)
        => operation switch {
            IDeclarationPatternOperation { MatchesNull: true } => null,
            IPatternOperation { Parent: IIsPatternOperation test } pattern => (test, pattern.InputType, pattern.NarrowedType),
            IPatternOperation pattern => (pattern, pattern.InputType, pattern.NarrowedType),
            IIsTypeOperation test => (test, test.ValueOperand.Type, test.TypeOperand),
            IConversionOperation { IsTryCast: true } cast => (cast, cast.Operand.Type, cast.Type),
            _ => null,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NamedValueRule() : CompilationStartAnalyzer(Descriptors.NamedValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.SwitchExpression], (found, analysis) => {
            if (found is ISwitchExpressionOperation {
                    IsExhaustive: true, Arms: [{ Guard: null } arm], Value: var subject, SemanticModel: { } model,
                    Syntax: SwitchExpressionSyntax { GoverningExpression: var governing, Arms: [{ Expression: var written }] } choice,
                } && arm.Pattern.DescendantsAndSelf().OfType<IPatternOperation>().All(static part => SymbolEqualityComparer.Default.Equals(part.InputType, part.NarrowedType))
                && !IsCapturedAsSyntax(found, host))
                analysis.ReportDiagnostic(arm switch {
                    { Pattern: IDiscardPatternOperation }
                        when subject is ILocalReferenceOperation or IParameterReferenceOperation or IInstanceReferenceOperation or ILiteralOperation
                        => Descriptors.NamedValue.With(
                            choice.GetLocation(), model, [Edits.Replace(choice, $"{written}")], analysis.CancellationToken, governing, "write the arm"),
                    { Pattern: IDeclarationPatternOperation { MatchesNull: true }, Locals: [var named] }
                        when References(arm, named).ToImmutableArray() is [var read] && FirstRead(read, arm)
                        => Descriptors.NamedValue.With(
                            choice.GetLocation(), model,
                            [Edits.Replace(choice, $"{written}"), Edits.Replace(read.Syntax, $"{governing}")],
                            analysis.CancellationToken, governing, $"write the value where `{named.Name}` is read"),
                    _ => Diagnostic.Create(Descriptors.NamedValue, choice.GetLocation(), governing, arm.Locals.IsEmpty
                        ? "preserve evaluation of the subject before the arm"
                        : $"declare {string.Join(", ", arm.Locals.Select(static local => $"`{local.Name}`"))} in a local or a query `let`"),
                });
        })];

    private static bool FirstRead(IOperation read, ISwitchExpressionArmOperation arm)
        => Iterate(read, static held => held.Parent).TakeWhile(held => held.Parent != arm)
            .All(static held => held.Parent is { } parent && parent.ChildOperations.First() == held
                && parent is not (IAnonymousFunctionOperation or INameOfOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                    or IArgumentOperation { Parameter.RefKind: not RefKind.None }));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchAllArmRule() : CompilationStartAnalyzer(Descriptors.CoveredCatchAll, Descriptors.FallbackCatchAll) {
    private const string Arm = "Catch-all arm";

    private const string Branch = "Fallback branch";

    private const string Conditional = "Conditional dispatch";

    private const string Called = "call generated `Switch`";

    private const string Vacant = "write `null` in its place";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? flags = host.Type(typeof(FlagsAttribute));
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        ImmutableArray<ISymbol> payloads = host.Members("P:System.Runtime.CompilerServices.IUnion.Value");
        bool Switching(INamedTypeSymbol owner) => !generated.Switches(owner).IsEmpty;
        INamedTypeSymbol? Owned(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { IsTupleType: true } tuple
                    => tuple.TupleElements.Select(element => Owned(element.Type)).OfType<INamedTypeSymbol>().ToImmutableArray() is [var sole] ? sole : null,
                _ => Unwrapped(type) is INamedTypeSymbol named && (Native(named) || Switching(named)) ? named : null,
            };
        (INamedTypeSymbol Owner, IOperation Value)? Subject(IOperation value)
            => SkipConversions(value) switch {
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol { IsUnion: true } owner } receiver, Property: var payload }
                    when OverriddenOrImplementedMembers(payload).Any(contract => IsOneOf(contract, payloads)) => (owner, SkipConversions(receiver)),
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol owner } receiver, Property: var payload } when generated.Payload(payload) && Switching(owner)
                    => (owner, SkipConversions(receiver)),
                { Type: { } type } held when Owned(type) is { } owner => (owner, held),
                _ => null,
            };
        bool Case(INamedTypeSymbol owner, ISymbol? held, CancellationToken token)
            => held switch {
                ITypeSymbol type when Native(owner)
                    => TraverseBreadthFirst<ITypeSymbol>(Cases(owner, token), known => Cases(known, token), SymbolEqualityComparer.Default)
                        .Any(known => Within(type, known)),
                ITypeSymbol type => generated.Cases(owner).Contains(type, SymbolEqualityComparer.Default) || (!IsSame(type, owner) && InheritsFrom(type, owner)),
                IFieldSymbol item => generated.SmartEnum(owner) && generated.Cases(owner).Contains(item, SymbolEqualityComparer.Default),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> Names)? Union(IOperation subject, CancellationToken token)
            => SkipConversions(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.KeyMember(owner, member) && Switching(owner)
                    => (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is (var owner, _)
                    => (owner, test => Case(owner, (test as IPatternOperation)?.NarrowedType ?? (test as IMemberReferenceOperation)?.Member, token)),
                _ => null,
            };
        (IOperation Test, IOperation Value, INamedTypeSymbol Owner, ITypeSymbol Case)? Choice(IOperation operation, CancellationToken token)
            => (operation switch {
                IConditionalOperation { Type: not null, Condition: var condition } => Test(SkipConversions(condition)),
                ICoalesceOperation { Value: var value } when SkipConversions(value) is IConversionOperation { IsTryCast: true } cast => cast,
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
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (found, analysis) => {
                foreach (Diagnostic finding in Armed((ISwitchExpressionOperation)found, flags, host, analysis)) analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.Operation([OperationKind.Conditional], (found, analysis) => {
                if (!IsCapturedAsSyntax(found, host) && Chained((IConditionalOperation)found, flags) is ({ } subject, { } opened, { } fallback, var unnamed)
                    && !Decoded(opened, subject, host, analysis))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.FallbackCatchAll, fallback.Syntax.GetLocation(), Branch, subject.Name, Naming([.. Listed(subject, unnamed)])));
            }),
            new AnalyzerAction.Operation([OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                if (SwitchArms(operation) is ({ } subject, var arms) && Union(subject, analysis.CancellationToken) is ({ } owner, var names)
                    && arms.Any(arm => !MatchesEverything(arm.Test, arm.Guard) && new[] { arm.Test, arm.Guard }.OfType<IOperation>().Any(part => part.DescendantsAndSelf().Any(names))))
                    foreach (Diagnostic found in arms.Where(static arm => MatchesEverything(arm.Test, arm.Guard))
                        .Select(arm => Caught(operation, subject, arm.Arm, owner, analysis.CancellationToken)).OfType<Diagnostic>())
                        analysis.ReportDiagnostic(found);
            }),
            new AnalyzerAction.Operation([OperationKind.Conditional, OperationKind.Coalesce], (operation, analysis) => {
                if (Choice(operation, analysis.CancellationToken) is (var test, var value, var owner, var held)
                    && !(ExplicitParent(operation) is { } enclosing && Fallback(enclosing) == operation
                        && Choice(enclosing, analysis.CancellationToken) is (_, var before, var earlier, _) && IsSame(earlier, owner) && Reads(before, value))
                    && Iterate(Fallback(operation), Fallback).Select(next => Choice(next, analysis.CancellationToken))
                        .TakeWhile(next => next is (_, var other, var target, _) && IsSame(target, owner) && Reads(other, value))
                        .Any(next => next is (_, _, _, var named) && !IsSame(named, held)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.FallbackCatchAll, test.Syntax.GetLocation(), Conditional, owner.Name, Native(owner) ? Expressed(value) : Called));
            }),
        ];
    }

    private static ITypeSymbol? Unwrapped(ITypeSymbol? type) => type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } ? held : type;

    // --- [PATTERNS]

    private static IEnumerable<IPatternOperation> Alternatives(IPatternOperation pattern)
        => pattern is IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either ? [.. Alternatives(either.LeftPattern), .. Alternatives(either.RightPattern)] : [pattern];

    private static IEnumerable<object?> Constants(IPatternOperation pattern)
        => Alternatives(pattern).OfType<IConstantPatternOperation>().Select(static part => part.Value.ConstantValue).Where(static constant => constant.HasValue)
            .Select(static constant => constant.Value);

    private static IEnumerable<ITypeSymbol> Listed(IPatternOperation pattern)
        => Alternatives(pattern).Where(static part => !MatchesEverything(part, guard: null)).Select(static part => part switch {
            IDeclarationPatternOperation { MatchedType: var type } => type,
            ITypePatternOperation { MatchedType: var type } => type,
            IRecursivePatternOperation { MatchedType: var type } whole
                when whole.DeconstructionSubpatterns.Concat(whole.PropertySubpatterns.Select(static member => member.Pattern)).All(static held => MatchesEverything(held, guard: null))
                => type,
            _ => null,
        }).OfType<ITypeSymbol>();

    private static bool Absent(ISwitchExpressionOperation switched, ISwitchExpressionArmOperation arm, CancellationToken token)
        => switched.Value.Type is { IsReferenceType: true } or { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T }
        && !(arm.Pattern is INegatedPatternOperation { Pattern: var excluded } && Constants(excluded).Contains(value: null))
        && !switched.Arms.Any(held => held != arm && held.Guard is null && Constants(held.Pattern).Contains(value: null))
        && switched.SemanticModel!.GetTypeInfo(switched.Value.Syntax, token).Nullability.FlowState is not NullableFlowState.NotNull;

    // --- [ENUMS]

    private static IEnumerable<Diagnostic> Armed(ISwitchExpressionOperation switched, INamedTypeSymbol? flags, CompilationStart host, OperationAnalysisContext analysis)
        => switched.SemanticModel is { } model && Exhaustible(Unwrapped(switched.Value.Type), flags) is { } subject
            && switched.Arms.Where(static arm => arm.Guard is null).SelectMany(static arm => Constants(arm.Pattern)).Where(static value => value is not null).ToImmutableHashSet()
                is { IsEmpty: false } named
            && Unnamed(subject, named) is var unnamed && !IsCapturedAsSyntax(switched, host) && !Decoded(switched.Value, subject, host, analysis)
            ? from arm in switched.Arms
              where MatchesEverything(arm.Pattern, arm.Guard) || (arm is { Guard: null, Pattern: INegatedPatternOperation { Pattern: var excluded } } && Constants(excluded).Any())
              where unnamed.IsEmpty || ((IsInSource(subject) || unnamed.Length is 1)
                  && !IsDerivedFrom(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol))
              select (unnamed.IsEmpty, Absent(switched, arm, analysis.CancellationToken)) switch {
                  (true, false) => Descriptors.CoveredCatchAll.With(
                      arm.Syntax.GetLocation(), model, [Edits.Remove(arm.Syntax, analysis.CancellationToken)], analysis.CancellationToken, subject.Name),
                  (true, true) => Descriptors.FallbackCatchAll.With(
                      arm.Syntax.GetLocation(), model, arm.Pattern is IDiscardPatternOperation ? [Edits.Replace(arm.Pattern.Syntax, $"null")] : [],
                      analysis.CancellationToken, Arm, subject.Name, Vacant),
                  (false, var absent) => Diagnostic.Create(
                      Descriptors.FallbackCatchAll, arm.Syntax.GetLocation(), Arm, subject.Name, Naming([.. Listed(subject, unnamed).Concat(absent ? ["`null`"] : [])])),
              }
            : [];

    private static bool Decoded(IOperation value, INamedTypeSymbol subject, CompilationStart host, OperationAnalysisContext analysis)
        => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Any(origin => origin switch {
            IArgumentOperation { Parameter.OriginalDefinition: { Type: ITypeParameterSymbol made, ContainingSymbol: IMethodSymbol reader } } => Deserializes(reader, made),
            IAwaitOperation { Operation: var pending } => Iterate(SkipConversions(pending), static held => held is IInvocationOperation call ? Receiver(call) : null).OfType<IInvocationOperation>()
                .Any(static call => call.TargetMethod.OriginalDefinition is { ReturnType: INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol made] } } reader && Deserializes(reader, made)),
            IInvocationOperation { TargetMethod.OriginalDefinition: { ReturnType: ITypeParameterSymbol made } reader } when Deserializes(reader, made) => true,
            IArgumentOperation or IAssignmentOperation => false,
            { Type: { } type } => !SymbolEqualityComparer.Default.Equals(Unwrapped(type), subject),
            _ => false,
        });

    private static bool Deserializes(IMethodSymbol reader, ITypeParameterSymbol made)
        => made.TypeParameterKind is TypeParameterKind.Method && !IsInSource(reader)
        && !reader.Parameters.Any(parameter => parameter.RefKind is not RefKind.Out && parameter.Type switch {
            INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var supplied } => ContainsTypeParameter(supplied, made),
            { OriginalDefinition.SpecialType: SpecialType.System_Collections_Generic_IEnumerable_T } items => ContainsTypeParameter(items, made),
            var type => SymbolEqualityComparer.Default.Equals(type, made) || type.AllInterfaces.Any(contract => ContainsTypeParameter(contract, made)),
        });

    private static INamedTypeSymbol? Exhaustible(ITypeSymbol? type, INamedTypeSymbol? flags)
        => type is INamedTypeSymbol { TypeKind: TypeKind.Enum } subject && FindAttribute(subject, flags) is null ? subject : null;

    private static ImmutableArray<IFieldSymbol> Unnamed(INamedTypeSymbol subject, ImmutableHashSet<object?> named)
        => [.. subject.GetMembers().OfType<IFieldSymbol>().Where(member => member.HasConstantValue && !named.Contains(member.ConstantValue))
            .GroupBy(static member => member.ConstantValue).Select(static aliases => aliases.First())];

    private static IEnumerable<string> Listed(INamedTypeSymbol subject, ImmutableArray<IFieldSymbol> unnamed) => unnamed.Select(member => $"`{subject.Name}.{member.Name}`");

    // --- [BRANCHES]

    private static (INamedTypeSymbol Subject, IOperation Opened, IOperation Fallback, ImmutableArray<IFieldSymbol> Unnamed)? Chained(IConditionalOperation top, INamedTypeSymbol? flags)
        => Opened(top.Condition) is ( { } opened, _) && Exhaustible(opened.Type, flags) is { } subject
        && !(top.Parent is IConditionalOperation outer && outer.WhenFalse == top && Retests(outer.Condition, opened))
        && !(Sibling(top, offset: -1) is IConditionalOperation { WhenFalse: null } previous && AlwaysExits(previous.WhenTrue) && Retests(previous.Condition, opened))
        && Iterate(top, link => Successor(link) is IConditionalOperation next && Retests(next.Condition, opened) ? next : null).ToImmutableArray() is var links
        && Successor(links[^1]) is { } fallback
        && Unnamed(subject, [.. links.SelectMany(static link => Opened(link.Condition) is (_, var named) ? named : [])]) is { IsEmpty: false } unnamed
        && (unnamed.Length is 1 || (links.Length >= 2 && IsInSource(subject)))
        && !IsDerivedFrom(fallback, opened)
            ? (subject, opened, fallback, unnamed)
            : null;

    private static (IOperation Subject, ImmutableArray<object?> Named)? Opened(IOperation condition)
        => SkipConversions(condition) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals } binary => (SkipConversions(binary.LeftOperand), SkipConversions(binary.RightOperand)) switch {
                ( { ConstantValue.HasValue: false } subject, { ConstantValue: { HasValue: true } constant }) => (subject, [constant.Value]),
                ( { ConstantValue: { HasValue: true } constant }, { ConstantValue.HasValue: false } subject) => (subject, [constant.Value]),
                _ => null,
            },
            IIsPatternOperation { Value: var subject, Pattern: var pattern }
                when Constants(pattern).ToImmutableArray() is { IsEmpty: false } named && named.Length == Alternatives(pattern).ToImmutableArray().Length => (SkipConversions(subject), named),
            _ => null,
        };

    private static bool Retests(IOperation condition, IOperation opened) => Opened(condition) is ( { } held, _) && IsSame(held.Type, opened.Type) && IsSameValue(held, opened);

    private static IOperation? Successor(IConditionalOperation link) => link.WhenFalse ?? (AlwaysExits(link.WhenTrue) ? Sibling(link, offset: 1) : null);

    private static IOperation? Sibling(IOperation link, int offset)
        => link.Parent is IBlockOperation { Operations: var steps } && steps.IndexOf(link) + offset is var at and >= 0 && at < steps.Length ? steps[at] : null;

    // --- [CASES]

    private static bool Native(ITypeSymbol type) => type.IsUnion || type.IsClosed;

    private static bool Within(ITypeSymbol type, ITypeSymbol known) => BaseTypesAndSelf(type).Concat(type.AllInterfaces).Contains(known, SymbolEqualityComparer.Default);

    private static ImmutableArray<ITypeSymbol> Cases(ITypeSymbol owner, CancellationToken token)
        => owner switch {
            { IsUnion: true } => [.. owner.UnionCaseTypes],
            { IsClosed: true } => [.. owner.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes],
            _ => [],
        };

    private static IEnumerable<ITypeSymbol> Unnamed(
        ImmutableArray<ITypeSymbol> cases, ImmutableArray<ITypeSymbol> named, ImmutableHashSet<ITypeSymbol> path, CancellationToken token)
        => cases.Where(known => !named.Any(held => Within(known, held))).SelectMany(known =>
            !path.Contains(known) && Cases(known, token) is { IsEmpty: false } children
                && Unnamed(children, named, path.Add(known), token).ToImmutableArray() is var inner && inner.Length < children.Length ? inner : [known]);

    // --- [ARMS]

    private static Diagnostic? Caught(IOperation switched, IOperation subject, IOperation arm, INamedTypeSymbol owner, CancellationToken token)
        => (Native(owner), switched, arm) switch {
            (true, ISwitchExpressionOperation expression, ISwitchExpressionArmOperation caught) when SymbolEqualityComparer.Default.Equals(Unwrapped(SkipConversions(subject).Type), owner)
                => Covered(expression, caught, owner, token),
            (true, _, _) => Diagnostic.Create(Descriptors.FallbackCatchAll, arm.Syntax.GetLocation(), Arm, owner.Name, Expressed(subject)),
            _ => Diagnostic.Create(Descriptors.FallbackCatchAll, arm.Syntax.GetLocation(), Arm, owner.Name, Called),
        };

    private static Diagnostic? Covered(ISwitchExpressionOperation switched, ISwitchExpressionArmOperation arm, INamedTypeSymbol owner, CancellationToken token) {
        SemanticModel model = switched.SemanticModel!;
        ImmutableArray<ITypeSymbol> cases = Cases(owner, token);
        ImmutableArray<ITypeSymbol> unnamed = [
            .. Unnamed(cases, [.. switched.Arms.Where(held => held != arm && held.Guard is null).SelectMany(static held => Listed(held.Pattern))],
                ImmutableHashSet.Create<ITypeSymbol>(SymbolEqualityComparer.Default, owner), token),
        ];
        Location site = arm.Syntax.GetLocation();
        return (unnamed, Absent(switched, arm, token)) switch {
            _ when cases.IsEmpty || (owner.IsClosed && !owner.GetClosedDerivedTypeInfo(token).IsComplete) => null,
            ([], false) => Descriptors.FallbackCatchAll.With(site, model, [Edits.Remove(arm.Syntax, token)], token, Arm, owner.Name, "delete it, as every case has an arm"),
            ([], true) => Descriptors.FallbackCatchAll.With(
                site, model, arm.Pattern is IDiscardPatternOperation ? [Edits.Replace(arm.Pattern.Syntax, $"null")] : [], token, Arm, owner.Name, Vacant),
            _ when unnamed.Any(known => !model.IsAccessible(arm.Syntax.SpanStart, known))
                || IsDerivedFrom(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol) => null,
            (_, var absent) => Descriptors.FallbackCatchAll.With(
                site, model, (arm.Pattern, absent) switch {
                    (IDiscardPatternOperation discard, true) => [Edits.Replace(discard.Syntax, $"{unnamed: or} or null")],
                    (IDiscardPatternOperation discard, false) => [Edits.Replace(discard.Syntax, $"{unnamed: or}")],
                    _ => [],
                }, token,
                Arm, owner.Name, Naming([.. unnamed.Select(known => $"`{known.ToMinimalDisplayString(model, arm.Syntax.SpanStart)}`").Concat(absent ? ["`null`"] : [])])),
        };
    }

    private static string Naming(ImmutableArray<string> cases)
        => cases switch {
            [var sole] => $"name {sole} in an arm of its own",
            _ => $"name {string.Join(separator: " and ", cases)} in arms of their own",
        };

    // --- [CONDITIONALS]

    private static string Expressed(IOperation value) => $"name every case in a `switch` expression over `{value.Syntax}`";

    private static IOperation? Test(IOperation operation)
        => operation switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var first } => Test(SkipConversions(first)),
            IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation } or IIsTypeOperation { IsNegated: false }
                => operation,
            _ => null,
        };

    private static IOperation? Fallback(IOperation operation)
        => operation switch {
            IConditionalOperation { Type: not null, WhenFalse: { } fallback } => SkipConversions(fallback),
            ICoalesceOperation { WhenNull: var fallback } => SkipConversions(fallback),
            _ => null,
        };

    private static bool Reads(IOperation left, IOperation right)
        => IsSame(Variable(left), Variable(right))
        || (left is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
            && right is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance });
}
