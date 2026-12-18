using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Thinktecture;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeParameterTestRule() : CompilationStartAnalyzer(Descriptors.TypeParameterTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? type = host.Type(typeof(Type));
        ImmutableArray<IMethodSymbol> runtime = Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        bool Concrete(ITypeSymbol? tested)
            => tested is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } && Same(tested.ContainingAssembly, host.Compilation.Assembly);
        ITypeParameterSymbol? Origin(IOperation produced)
            => Stripped(produced) switch {
                ITypeOfOperation { TypeOperand: ITypeParameterSymbol input } => input,
                IInvocationOperation { Instance: { } instance } call when Among(call.TargetMethod, runtime) => Stripped(instance).Type as ITypeParameterSymbol,
                _ => null,
            };
        return [
            new AnalyzerAction.Operation(
                [OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion],
                (found, analysis) => {
                    if (Test(found) is ({ } site, ITypeParameterSymbol input, { } tested) && Concrete(tested) && !External(Member(analysis.ContainingSymbol)))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeParameterTest, site.Syntax.GetLocation(), site.Syntax, input.Name, tested.Name));
                }),
            new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
                if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary
                    && Same(binary.LeftOperand.Type, type) && Same(binary.RightOperand.Type, type)
                    && (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                        (ITypeOfOperation typed, var other) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                        (var other, ITypeOfOperation typed) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                        _ => default,
                    } is { Other: { } compared, Typed: { } concrete }
                    && !External(Member(analysis.ContainingSymbol))
                    && host.Flow(compared, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(compared)
                        .Select(Origin).Distinct(SymbolEqualityComparer.Default).ToImmutableArray()
                        is [ITypeParameterSymbol parameter])
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeParameterTest, binary.Syntax.GetLocation(), binary.Syntax, parameter.Name, concrete.Name));
            }),
        ];
    }

    private static bool External(ISymbol owner) => Fulfilled(owner).Any(static contract => !IsInSource(contract));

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
                } && !Quoted(found, host))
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
        => Chain(read, static held => held.Parent).TakeWhile(held => held.Parent != arm)
            .All(static held => held.Parent is { } parent && parent.ChildOperations.First() == held
                && parent is not (IAnonymousFunctionOperation or INameOfOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                    or IArgumentOperation { Parameter.RefKind: not RefKind.None }));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchAllArmRule() : CompilationStartAnalyzer(Descriptors.CoveredCatchAll, Descriptors.FallbackCatchAll) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? flags = host.Type(typeof(FlagsAttribute));
        return [
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (found, analysis) => {
                foreach (Diagnostic finding in Armed((ISwitchExpressionOperation)found, flags, host, analysis)) analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.Operation([OperationKind.Conditional], (found, analysis) => {
                if (!Quoted(found, host) && Fallback((IConditionalOperation)found, flags) is ({ } subject, { } fallback, var unnamed))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.FallbackCatchAll, fallback.Syntax.GetLocation(), subject.Name, Listed(subject, unnamed)));
            }),
        ];
    }

    // --- [ARMS]

    private static IEnumerable<Diagnostic> Armed(ISwitchExpressionOperation switched, INamedTypeSymbol? flags, CompilationStart host, OperationAnalysisContext analysis)
        => switched.SemanticModel is { } model && Enumerated(switched, flags) is ( { } subject, var unnamed) && !Quoted(switched, host)
            ? from arm in switched.Arms
              where CatchesAll(arm.Pattern, arm.Guard) || (arm is { Guard: null, Pattern: INegatedPatternOperation { Pattern: var excluded } } && Constants(excluded).Any())
              where unnamed.IsEmpty
                  ? !(Stripped(arm.Value) is IThrowOperation && Decoded(switched.Value, host, analysis))
                  : (IsInSource(subject) || unnamed.Length is 1) && !Projects(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol)
              select unnamed.IsEmpty
                  ? Descriptors.CoveredCatchAll.With(
                      arm.Syntax.GetLocation(), model, [Edits.Remove(arm.Syntax, analysis.CancellationToken)], analysis.CancellationToken, subject.Name)
                  : Diagnostic.Create(Descriptors.FallbackCatchAll, arm.Syntax.GetLocation(), subject.Name, Listed(subject, unnamed))
            : [];

    private static bool Decoded(IOperation value, CompilationStart host, OperationAnalysisContext analysis)
        => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Any(static origin => origin.Type is { TypeKind: not TypeKind.Enum });

    // --- [ENUMS]

    private static (INamedTypeSymbol Subject, ImmutableArray<IFieldSymbol> Unnamed)? Enumerated(ISwitchExpressionOperation switched, INamedTypeSymbol? flags)
        => Exhaustible(switched.Value.Type, flags) is { } subject
        && switched.Arms.Where(static arm => arm.Guard is null).SelectMany(static arm => Constants(arm.Pattern)).ToImmutableHashSet() is { IsEmpty: false } named
            ? (subject, Unnamed(subject, named))
            : null;

    private static INamedTypeSymbol? Exhaustible(ITypeSymbol? type, INamedTypeSymbol? flags)
        => type is INamedTypeSymbol { TypeKind: TypeKind.Enum } subject && Marked(subject, flags) is null ? subject : null;

    private static ImmutableArray<IFieldSymbol> Unnamed(INamedTypeSymbol subject, ImmutableHashSet<object?> named)
        => [.. subject.GetMembers().OfType<IFieldSymbol>().Where(member => member.HasConstantValue && !named.Contains(member.ConstantValue))
            .GroupBy(static member => member.ConstantValue).Select(static aliases => aliases.First())];

    private static string Listed(INamedTypeSymbol subject, ImmutableArray<IFieldSymbol> unnamed) => string.Join(", ", unnamed.Select(member => $"`{subject.Name}.{member.Name}`"));

    private static IEnumerable<object?> Constants(IPatternOperation test)
        => test switch {
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true } constant } => [constant.Value],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => [.. Constants(either.LeftPattern), .. Constants(either.RightPattern)],
            _ => [],
        };

    // --- [BRANCHES]

    private static (INamedTypeSymbol Subject, IOperation Fallback, ImmutableArray<IFieldSymbol> Unnamed)? Fallback(IConditionalOperation top, INamedTypeSymbol? flags)
        => Opened(top.Condition) is ( { } opened, _) && Exhaustible(opened.Type, flags) is { } subject
        && !(top.Parent is IConditionalOperation outer && outer.WhenFalse == top && Retests(outer.Condition, opened))
        && !(Sibling(top, offset: -1) is IConditionalOperation { WhenFalse: null } previous && Exits(previous.WhenTrue) && Retests(previous.Condition, opened))
        && Chain(top, link => Successor(link) is IConditionalOperation next && Retests(next.Condition, opened) ? next : null).ToImmutableArray() is var links
        && Successor(links[^1]) is { } fallback
        && Unnamed(subject, [.. links.SelectMany(static link => Opened(link.Condition) is (_, var named) ? named : [])]) is { IsEmpty: false } unnamed
        && (unnamed.Length is 1 || (links.Length >= 2 && IsInSource(subject)))
        && !Projects(fallback, opened)
            ? (subject, fallback, unnamed)
            : null;

    private static (IOperation Subject, ImmutableArray<object?> Named)? Opened(IOperation condition)
        => Stripped(condition) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals } binary => (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                ( { ConstantValue.HasValue: false } subject, { ConstantValue: { HasValue: true } constant }) => (subject, [constant.Value]),
                ( { ConstantValue: { HasValue: true } constant }, { ConstantValue.HasValue: false } subject) => (subject, [constant.Value]),
                _ => null,
            },
            IIsPatternOperation { Value: var subject, Pattern: var pattern } when Disjunction(pattern) is { IsEmpty: false } named => (Stripped(subject), named),
            _ => null,
        };

    private static ImmutableArray<object?> Disjunction(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true } constant } => [constant.Value],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when Disjunction(either.LeftPattern) is { IsEmpty: false } left
                && Disjunction(either.RightPattern) is { IsEmpty: false } right => left.AddRange(right),
            _ => [],
        };

    private static bool Retests(IOperation condition, IOperation opened)
        => Opened(condition) is ( { } held, _) && Same(held.Type, opened.Type) && SameValue(held, opened);

    private static IOperation? Successor(IConditionalOperation link) => link.WhenFalse ?? (Exits(link.WhenTrue) ? Sibling(link, offset: 1) : null);

    private static IOperation? Sibling(IOperation link, int offset)
        => link.Parent is IBlockOperation { Operations: var steps } && steps.IndexOf(link) + offset is var at and >= 0 && at < steps.Length ? steps[at] : null;

    private static bool Exits(IOperation? branch)
        => branch switch {
            IReturnOperation or IThrowOperation or IBranchOperation or IExpressionStatementOperation { Operation: IThrowOperation } => true,
            IBlockOperation { Operations: [.., var last] } => Exits(last),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ClosedCatchAllRule() : CompilationStartAnalyzer(Descriptors.ClosedCatchAll) {
    private const string Arm = "Catch-all arm";

    private const string Conditional = "Conditional dispatch";

    private const string Called = "call generated `Switch`";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        ImmutableArray<ISymbol> payloads = host.Members("P:System.Runtime.CompilerServices.IUnion.Value");
        bool Switching(INamedTypeSymbol owner) => !generated.Switches(owner).IsEmpty;
        INamedTypeSymbol? Owned(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { IsTupleType: true } tuple
                    => tuple.TupleElements.Select(element => Owned(element.Type)).OfType<INamedTypeSymbol>().ToImmutableArray() is [var sole] ? sole : null,
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable => Owned(nullable.TypeArguments[0]),
                INamedTypeSymbol named when Native(named) || Switching(named) => named,
                _ => null,
            };
        (INamedTypeSymbol Owner, IOperation Value)? Subject(IOperation value)
            => Stripped(value) switch {
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol { IsUnion: true } owner } receiver, Property: var payload }
                    when Fulfilled(payload).Any(contract => Among(contract, payloads)) => (owner, Stripped(receiver)),
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol owner } receiver, Property: var payload } when generated.Payload(payload) && Switching(owner)
                    => (owner, Stripped(receiver)),
                { Type: { } type } held when Owned(type) is { } owner => (owner, held),
                _ => null,
            };
        bool Case(INamedTypeSymbol owner, ISymbol? held, CancellationToken token)
            => held switch {
                ITypeSymbol type when Native(owner)
                    => Reached<ITypeSymbol>(Cases(owner, token), known => Cases(known, token), SymbolEqualityComparer.Default)
                        .Any(known => Within(type, known)),
                ITypeSymbol type => generated.Cases(owner).Contains(type, SymbolEqualityComparer.Default) || (!Same(type, owner) && Derives(type, owner)),
                IFieldSymbol item => generated.SmartEnum(owner) && generated.Cases(owner).Contains(item, SymbolEqualityComparer.Default),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> Names)? Union(IOperation subject, CancellationToken token)
            => Stripped(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.KeyMember(owner, member) && Switching(owner)
                    => (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is (var owner, _)
                    => (owner, test => Case(owner, (test as IPatternOperation)?.NarrowedType ?? (test as IMemberReferenceOperation)?.Member, token)),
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
            new AnalyzerAction.Operation([OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                if (Dispatch(operation) is ({ } subject, var arms) && Union(subject, analysis.CancellationToken) is ({ } owner, var names)
                    && arms.Any(arm => !CatchesAll(arm.Test, arm.Guard) && new[] { arm.Test, arm.Guard }.OfType<IOperation>().Any(part => part.DescendantsAndSelf().Any(names))))
                    foreach (Diagnostic found in arms.Where(static arm => CatchesAll(arm.Test, arm.Guard))
                        .Select(arm => Caught(operation, subject, arm.Arm, owner, analysis.CancellationToken)).OfType<Diagnostic>())
                        analysis.ReportDiagnostic(found);
            }),
            new AnalyzerAction.Operation([OperationKind.Conditional, OperationKind.Coalesce], (operation, analysis) => {
                if (Choice(operation, analysis.CancellationToken) is (var test, var value, var owner, var held)
                    && !(Consumer(operation) is { } enclosing && Fallback(enclosing) == operation
                        && Choice(enclosing, analysis.CancellationToken) is (_, var before, var earlier, _) && Same(earlier, owner) && Reads(before, value))
                    && Chain(Fallback(operation), Fallback).Select(next => Choice(next, analysis.CancellationToken))
                        .TakeWhile(next => next is (_, var other, var target, _) && Same(target, owner) && Reads(other, value))
                        .Any(next => next is (_, _, _, var named) && !Same(named, held)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.ClosedCatchAll, test.Syntax.GetLocation(), Conditional, owner.Name, Native(owner) ? Expressed(value) : Called));
            }),
        ];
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

    private static IEnumerable<ITypeSymbol> Unnamed(
        ImmutableArray<ITypeSymbol> cases, ImmutableArray<ITypeSymbol> named, ImmutableHashSet<ITypeSymbol> path, CancellationToken token)
        => cases.Where(known => !named.Any(held => Within(known, held))).SelectMany(known =>
            !path.Contains(known) && Cases(known, token) is { IsEmpty: false } children
                && Unnamed(children, named, path.Add(known), token).ToImmutableArray() is var inner && inner.Length < children.Length ? inner : [known]);

    private static bool CoversNull(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation constant => Null(constant.Value),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => CoversNull(either.LeftPattern) || CoversNull(either.RightPattern),
            _ => false,
        };

    private static IEnumerable<ITypeSymbol> Listed(IPatternOperation pattern)
        => pattern switch {
            _ when CatchesAll(pattern, guard: null) => [],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => [.. Listed(either.LeftPattern), .. Listed(either.RightPattern)],
            IDeclarationPatternOperation { MatchedType: { } type } => [type],
            ITypePatternOperation { MatchedType: var type } => [type],
            IRecursivePatternOperation { MatchedType: var type } whole
                when whole.DeconstructionSubpatterns.Concat(whole.PropertySubpatterns.Select(static part => part.Pattern)).All(static part => CatchesAll(part, guard: null))
                => [type],
            _ => [],
        };

    // --- [ARMS]

    private static Diagnostic? Caught(IOperation switched, IOperation subject, IOperation arm, INamedTypeSymbol owner, CancellationToken token)
        => (Native(owner), switched, arm) switch {
            (true, ISwitchExpressionOperation expression, ISwitchExpressionArmOperation caught) when SymbolEqualityComparer.Default.Equals(Stripped(subject).Type, owner)
                => Covered(expression, caught, owner, token),
            (true, _, _) => Diagnostic.Create(Descriptors.ClosedCatchAll, arm.Syntax.GetLocation(), Arm, owner.Name, Expressed(subject)),
            _ => Diagnostic.Create(Descriptors.ClosedCatchAll, arm.Syntax.GetLocation(), Arm, owner.Name, Called),
        };

    private static Diagnostic? Covered(ISwitchExpressionOperation switched, ISwitchExpressionArmOperation arm, INamedTypeSymbol owner, CancellationToken token) {
        SemanticModel model = switched.SemanticModel!;
        ImmutableArray<IPatternOperation> patterns = [.. switched.Arms.Where(held => held != arm && held.Guard is null).Select(static held => held.Pattern)];
        ImmutableArray<ITypeSymbol> cases = Cases(owner, token);
        ImmutableArray<ITypeSymbol> unnamed = [.. Unnamed(cases, [.. patterns.SelectMany(Listed)],
            ImmutableHashSet.Create<ITypeSymbol>(SymbolEqualityComparer.Default, owner), token)];
        bool absent = switched.Value.Type is { IsReferenceType: true } && !patterns.Any(CoversNull)
            && model.GetTypeInfo(switched.Value.Syntax, token).Nullability.FlowState is not NullableFlowState.NotNull;
        Location site = arm.Syntax.GetLocation();
        return (unnamed, absent) switch {
            _ when cases.IsEmpty || (owner.IsClosed && !owner.GetClosedDerivedTypeInfo(token).IsComplete) => null,
            ([], false) => Descriptors.ClosedCatchAll.With(site, model, [Edits.Remove(arm.Syntax, token)], token, Arm, owner.Name, "delete it, as every case has an arm"),
            ([], true) => Descriptors.ClosedCatchAll.With(
                site, model, arm.Pattern is IDiscardPatternOperation ? [Edits.Replace(arm.Pattern.Syntax, $"null")] : [], token, Arm, owner.Name, "write `null` in its place"),
            _ when unnamed.Any(known => !model.IsAccessible(arm.Syntax.SpanStart, known))
                || Projects(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol) => null,
            _ => Descriptors.ClosedCatchAll.With(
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
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var first } => Test(Stripped(first)),
            IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation } or IIsTypeOperation { IsNegated: false }
                => operation,
            _ => null,
        };

    private static IOperation? Fallback(IOperation operation)
        => operation switch {
            IConditionalOperation { Type: not null, WhenFalse: { } fallback } => Stripped(fallback),
            ICoalesceOperation { WhenNull: var fallback } => Stripped(fallback),
            _ => null,
        };

    private static bool Reads(IOperation left, IOperation right)
        => Same(Variable(left), Variable(right))
        || (left is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
            && right is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance });
}
