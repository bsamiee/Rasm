using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class LanguageExtTypes {
    private static readonly ConditionalWeakTable<Compilation, LanguageExtTypes> s_compilations = new();
    private readonly ImmutableArray<IMethodSymbol> _narrowings;

    private LanguageExtTypes(WellKnownTypeProvider types) {
        Prelude = types.GetOrCreateTypeByMetadataName("LanguageExt.Prelude");
        Fin = types.GetOrCreateTypeByMetadataName("LanguageExt.Fin`1");
        Validation = types.GetOrCreateTypeByMetadataName("LanguageExt.Validation`2");
        Either = types.GetOrCreateTypeByMetadataName("LanguageExt.Either`2");
        Try = types.GetOrCreateTypeByMetadataName("LanguageExt.Try`1");
        Option = types.GetOrCreateTypeByMetadataName("LanguageExt.Option`1");
        Seq = types.GetOrCreateTypeByMetadataName("LanguageExt.Seq`1");
        IOModule = types.GetOrCreateTypeByMetadataName("LanguageExt.IO");
        IO = types.GetOrCreateTypeByMetadataName("LanguageExt.IO`1");
        Kind = types.GetOrCreateTypeByMetadataName("LanguageExt.Traits.K`2");
        Error = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.Error");
        ManyErrors = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.ManyErrors");
        Lower = types.GetOrCreateTypeByMetadataName("LanguageExt.Lower");
        ApplicativeExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.ApplicativeExtensions");
        OptionExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.OptionExtensions");
        UnsafeValueAccessExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions");
        _narrowings = [.. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
            .Where(method => method.Parameters.Skip(1).All(parameter => Same(parameter.Type, Lower)))];
    }

    internal INamespaceSymbol? Root => Prelude?.ContainingNamespace;

    internal INamedTypeSymbol? Prelude { get; }

    internal INamedTypeSymbol? Fin { get; }

    internal INamedTypeSymbol? Validation { get; }

    internal INamedTypeSymbol? Either { get; }

    internal INamedTypeSymbol? Try { get; }

    internal INamedTypeSymbol? Option { get; }

    internal INamedTypeSymbol? Seq { get; }

    internal INamedTypeSymbol? IOModule { get; }

    internal INamedTypeSymbol? IO { get; }

    internal INamedTypeSymbol? Kind { get; }

    internal INamedTypeSymbol? Error { get; }

    internal INamedTypeSymbol? ManyErrors { get; }

    internal INamedTypeSymbol? Lower { get; }

    internal INamedTypeSymbol? ApplicativeExtensions { get; }

    internal INamedTypeSymbol? OptionExtensions { get; }

    internal INamedTypeSymbol? UnsafeValueAccessExtensions { get; }

    internal static LanguageExtTypes For(Compilation compilation) => s_compilations.GetValue(compilation, static held => new(WellKnownTypeProvider.GetOrCreate(held)));

    internal ImmutableArray<IMethodSymbol> Methods(params string[] names) => Root is null ? [] : [.. Root.GetTypeMembers().SelectMany(type => Members(type, names))];

    internal IOperation? Narrowed(IOperation operation) =>
        operation switch {
            IInvocationOperation call when Parameterless(call) && Among(call.TargetMethod, _narrowings) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Among(method, _narrowings) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Among(method, _narrowings) => binary.LeftOperand,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ResultLiftAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1001",
        "Explicit result lift, write the value",
        "`{0}` restates implicit conversion of `{1}` to `{2}`, write `{1}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Implicit conversions replace `Fin`, `Either`, `Validation`, or `Try` factory calls, case constructions, and arm casts when overloads and arm types hold.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { Fin: { } fin, Validation: { } validation, Either: { } either, Try: { } attempt }) return;
            ImmutableArray<ISymbol> factories = Declared(
                start.Compilation,
                "M:LanguageExt.Fin.Succ``1(``0)",
                "M:LanguageExt.Fin.Fail``1(LanguageExt.Common.Error)",
                "M:LanguageExt.Either.Right``2(``1)",
                "M:LanguageExt.Either.Left``2(``0)",
                "M:LanguageExt.Validation.Success``2(``1)",
                "M:LanguageExt.Validation.Fail``2(``0)",
                "M:LanguageExt.Try.Fail``1(LanguageExt.Common.Error)",
                "M:LanguageExt.Prelude.FinSucc``1(``0)",
                "M:LanguageExt.Prelude.FinFail``1(LanguageExt.Common.Error)",
                "M:LanguageExt.Prelude.Right``1(``0)",
                "M:LanguageExt.Prelude.Left``1(``0)",
                "M:LanguageExt.Prelude.Pure``1(``0)",
                "M:LanguageExt.Prelude.Fail``1(``0)",
                "M:LanguageExt.Prelude.Success``2(``1)",
                "M:LanguageExt.Prelude.Fail``2(``0)");
            ImmutableArray<INamedTypeSymbol> targets = [fin, either, validation, attempt];
            ImmutableArray<INamedTypeSymbol> cases = [.. targets.SelectMany(static target => target.GetTypeMembers().Where(nested => Derives(nested, target)))];
            (IOperation Lift, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope)? Candidate(IOperation operation) {
                IParameterSymbol? parameter = operation switch {
                    IInvocationOperation { Arguments: { Length: 1 } arguments } call when Among(call.TargetMethod, factories) => arguments[0].Parameter,
                    IObjectCreationOperation { Arguments: { Length: 1 } arguments, Initializer: null, Constructor: { } made } when Among(made.ContainingType, cases) => arguments[0].Parameter,
                    IConversionOperation { IsImplicit: false, Syntax: CastExpressionSyntax, OperatorMethod.Parameters: { Length: 1 } operands, Parent: IConditionalOperation or ISwitchExpressionArmOperation } => operands[0],
                    _ => null,
                };
                return parameter is not null
                    && (operation.Parent is IConversionOperation { IsImplicit: true } converted ? converted.Type : operation.Type) is INamedTypeSymbol target
                    && Among(target, targets)
                    && Unlifted(operation.Syntax) is { } value
                    && operation.SemanticModel?.ClassifyConversion(value, target) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: { Parameters: { Length: 1 } sources } conversion }
                    && SymbolEqualityComparer.Default.Equals(sources[0].Type, parameter.Type)
                    && !Inferred(operation)
                    && Scope(operation.Syntax) is { } scope
                    ? (operation, target, conversion, value, scope)
                    : null;
            }
            start.RegisterOperationBlockAction(block => {
                IEnumerable<Diagnostic> found =
                    from scope in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())
                        .Where(static operation => operation.Kind is OperationKind.Invocation or OperationKind.ObjectCreation or OperationKind.Conversion)
                        .Select(Candidate).OfType<(IOperation Lift, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope)>()
                        .GroupBy(static candidate => candidate.Scope)
                    let lifts = scope.OrderByDescending(static lift => lift.Lift.Syntax.SpanStart).ThenBy(static lift => lift.Lift.Syntax.Span.Length).ToImmutableArray()
                    let calls = Calls(lifts[0].Lift.SemanticModel!.GetOperation(scope.Key, block.CancellationToken))
                    from lift in Removable(scope.Key, calls, lifts, block.CancellationToken) ?? (lifts.Length is 1 ? [] : lifts.Aggregate(
                        ImmutableArray<(IOperation Lift, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope)>.Empty,
                        (held, next) => Removable(scope.Key, calls, held.Add(next), block.CancellationToken) ?? held))
                    select Diagnostic.Create(s_rule, lift.Lift.Syntax.GetLocation(), lift.Lift.Syntax, lift.Value, lift.Target.ToDisplayString(s_shown));
                foreach (Diagnostic diagnostic in found) block.ReportDiagnostic(diagnostic);
            });
        });
    }

    // --- [LIFTS]

    private static ExpressionSyntax? Unlifted(SyntaxNode lift) =>
        lift switch {
            InvocationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments } => arguments[0].Expression,
            BaseObjectCreationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments, Initializer: null } => arguments[0].Expression,
            CastExpressionSyntax cast => cast.Expression,
            _ => null,
        };

    private static bool Inferred(IOperation lift) {
        IOperation? consumer = Consumer(lift);
        if (consumer is IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation function } } && Sole(function.Body) == lift)
            consumer = Consumer(function) is IDelegateCreationOperation creation ? Consumer(creation) : null;
        return consumer switch {
            IVariableInitializerOperation { Parent.Syntax: VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Type.IsVar: true } } } => true,
            IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { IsGenericMethod: true } method } call, Parameter: { } parameter }
                when call.Syntax is InvocationExpressionSyntax { Expression: not (GenericNameSyntax or MemberAccessExpressionSyntax { Name: GenericNameSyntax }) }
                && (method.ReducedFrom ?? method).OriginalDefinition is { } definition
                && definition.Parameters[parameter.Ordinal + (method.ReducedFrom is null ? 0 : 1)] is var held =>
                definition.TypeParameters.Any(type => Mentions(held.Type, type) && !definition.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Mentions(other.Type, type))),
            _ => false,
        };
    }

    private static SyntaxNode? Scope(SyntaxNode node) {
        while (node.Ancestors().FirstOrDefault(static held => held is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or MemberDeclarationSyntax or AttributeSyntax) is AnonymousFunctionExpressionSyntax callback) node = callback;
        return node.Ancestors().FirstOrDefault(static held => held is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
                ? scope
                : null;
    }

    private static ImmutableArray<(IOperation Lift, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope)>? Removable(
        SyntaxNode scope, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, ImmutableArray<(IOperation Lift, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope)> removed, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        SemanticModel model = removed[0].Lift.SemanticModel!;
        ImmutableDictionary<SyntaxNode, SyntaxAnnotation> marked = removed.ToImmutableDictionary(static lift => lift.Lift.Syntax, static _ => new SyntaxAnnotation());
        SyntaxAnnotation outer = new();
        SyntaxNode unlifted = scope.ReplaceNodes(marked.Keys, (site, rewritten) => SyntaxFactory.ParenthesizedExpression(Unlifted(rewritten)!.WithoutTrivia()).WithTriviaFrom(rewritten).WithAdditionalAnnotations(marked[site]))
            .WithAdditionalAnnotations(outer);
        SemanticModel? speculative = unlifted switch {
            StatementSyntax statement when model.TryGetSpeculativeSemanticModel(scope.SpanStart, statement, out SemanticModel? held) => held,
            ArrowExpressionClauseSyntax arrow when model.TryGetSpeculativeSemanticModel(scope.SpanStart, arrow, out SemanticModel? held) => held,
            EqualsValueClauseSyntax initializer when model.TryGetSpeculativeSemanticModel(scope.SpanStart, initializer, out SemanticModel? held) => held,
            _ => null,
        };
        if (speculative is null) return null;
        SyntaxNode rebound = speculative.SyntaxTree.GetRoot(token).GetAnnotatedNodes(outer).First();
        return removed.Select(lift => (Lift: lift, Site: (ExpressionSyntax)rebound.GetAnnotatedNodes(marked[lift.Lift.Syntax]).First()))
            .All(held => speculative.GetConversion(held.Site, token) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: var conversion }
                && SymbolEqualityComparer.Default.Equals(conversion, held.Lift.Conversion)
                && SymbolEqualityComparer.Default.Equals(speculative.GetTypeInfo(held.Site, token).ConvertedType, held.Lift.Target))
            && calls.Where(call => !marked.ContainsKey(call.Site)).Select(static call => call.Symbol).SequenceEqual(
                Calls(speculative.GetOperation(rebound, token)).Select(static call => call.Symbol), SymbolEqualityComparer.Default)
            ? removed
            : null;
    }

    private static ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> Calls(IOperation? scope) =>
        scope is null ? [] : [.. scope.DescendantsAndSelf().Select(static (SyntaxNode? Site, ISymbol? Symbol) (operation) => operation switch {
            IInvocationOperation { Syntax: InvocationExpressionSyntax site } call => (site, call.TargetMethod),
            IObjectCreationOperation { Syntax: BaseObjectCreationExpressionSyntax site } made => (site, made.Constructor),
            _ => (null, null),
        }).Where(static call => call.Site is not null).Select(static call => (call.Site!, call.Symbol))];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorTypeTestAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private const string Title = "Type test on `Error`, call `IsType` or `Filter`";

    private const string Description = "Classify `Error` values able to hold `ManyErrors` with `IsType` or `Filter` over casts, type tests, switch arms, or `GetType()`.";

    private static readonly DiagnosticDescriptor s_narrowing = new(
        "RASM1003",
        Title,
        "Narrowing `{0}` to `{1}` misses errors inside `ManyErrors`, call `{0}.IsType<{1}>()` or bind fields through `{0}.Filter<{1}>().Head is {1} <name>`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        Description,
        Link());

    private static readonly DiagnosticDescriptor s_reflected = new(
        "RASM1003",
        Title,
        "`{0}.GetType()` misses errors inside `ManyErrors`, call `{0}.IsType<E>()` per case type `E` or bind fields through `{0}.Filter<E>().Head is E <name>`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        Description,
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_narrowing, s_reflected];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { Error: { } error, ManyErrors: { } many }) return;
            ImmutableArray<ISymbol> leaves = Declared(
                start.Compilation,
                "P:LanguageExt.Common.Error.Head",
                "M:LanguageExt.Common.Error.AsIterable",
                "M:LanguageExt.Common.Error.FoldM``2(System.Func{LanguageExt.Common.Error,LanguageExt.Traits.K{``0,``1}})",
                "M:LanguageExt.Common.Error.ForAllM``2(System.Func{LanguageExt.Common.Error,LanguageExt.Traits.K{``0,``1}})",
                "P:LanguageExt.Common.ManyErrors.Errors");
            ISymbol? runtime = start.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
            bool Typed(IOperation value) => Same(value.Type, error);
            bool Case(ITypeSymbol? type) => !Same(type, error) && !Derives(type, many) && Derives(type, error);
            bool Narrows(IOperation pattern, Func<ITypeSymbol?, bool> wanted) =>
                pattern.DescendantsAndSelf().OfType<IPatternOperation>().Any(nested => Same(nested.InputType, error) && wanted(nested.NarrowedType));
            ITypeSymbol? Narrowed(IOperation pattern) =>
                pattern.DescendantsAndSelf().OfType<IPatternOperation>().Where(nested => Same(nested.InputType, error)).Select(static nested => nested.NarrowedType).FirstOrDefault(Case);
            bool Visits(ISymbol member) => Overridden(member).Any(held => Among(held, leaves));
            bool Iterated(IOperation? source) =>
                source is not null && Stripped(source) switch {
                    IInvocationOperation call => Visits(call.TargetMethod) || Iterated(Receiver(call)),
                    IPropertyReferenceOperation reference => Visits(reference.Property),
                    _ => false,
                };
            bool Leaf(IOperation tested) =>
                Stripped(tested) switch {
                    IPropertyReferenceOperation reference => Visits(reference.Property),
                    IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback } reference =>
                        Ancestor<IAnonymousFunctionOperation>(reference, held => Same(held.Symbol, callback)) is { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } }
                        && (Visits(call.TargetMethod) || Iterated(Receiver(call))),
                    ILocalReferenceOperation reference => Ancestor<IForEachLoopOperation>(reference, loop => loop.Locals.Any(local => Same(local, reference.Local))) is { } loop && Iterated(loop.Collection),
                    _ => false,
                };
            IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Tests(IOperation operation) =>
                operation switch {
                    IIsTypeOperation test when Typed(test.ValueOperand) && Case(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                    IIsPatternOperation test when Typed(test.Value) && Narrowed(test.Pattern) is { } type && !Narrows(test.Pattern, held => Derives(held, many)) => [(test, test.Value, type)],
                    IConversionOperation { IsImplicit: false } cast when Typed(cast.Operand) && Case(cast.Type) => [(cast, cast.Operand, cast.Type)],
                    IInvocationOperation { Instance: { } instance } call when Typed(instance) && Same(call.TargetMethod, runtime) => [(call, instance, null)],
                    _ when Dispatch(operation) is ( { } subject, var arms) && Typed(subject) =>
                        arms.Select(static arm => arm.Test).OfType<IPatternOperation>().TakeWhile(pattern => !Narrows(pattern, held => Derives(held, many)))
                            .Select(pattern => (Site: (IOperation)pattern, Tested: subject, Type: Narrowed(pattern))).Where(static test => test.Type is not null),
                    _ => [],
                };
            Report<IOperation>(
                start,
                [OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Invocation, OperationKind.SwitchExpression, OperationKind.Switch],
                (operation, _) => Tests(operation).Where(test => !Leaf(test.Tested)).Select(static test => test.Type is { } type
                    ? Diagnostic.Create(s_narrowing, test.Site.Syntax.GetLocation(), test.Tested.Syntax, type.ToDisplayString(s_shown))
                    : Diagnostic.Create(s_reflected, test.Site.Syntax.GetLocation(), test.Tested.Syntax)));
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValidationRoundTripAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1004",
        "`Fin` round trip through `Validation`, delete both conversions",
        "`{0}` round-trips `Fin` through `Validation`, delete each `{1}()` and the closing `{2}()`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Compose `Fin` operands as `Fin` over a parameterless `Validation` round trip, direct or through `Apply`, `Traverse`, or `TraverseM`.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { Fin: { } fin, Validation: { } validation, Kind: { } kind } package) return;
            ImmutableArray<IMethodSymbol> applies = Members(package.ApplicativeExtensions, "Apply");
            ImmutableArray<IMethodSymbol> traversals = package.Methods("Traverse", "TraverseM");
            IOperation? Source(IOperation operation, INamedTypeSymbol from, INamedTypeSymbol to) =>
                operation is IInvocationOperation call && Same(call.TargetMethod.ContainingAssembly, fin.ContainingAssembly) && Parameterless(call)
                && Receiver(call) is { } held && Same(held.Type, from) && Same(call.Type, to) ? Stripped(held) : null;
            ImmutableArray<IOperation>? Hops(IOperation operand, ImmutableArray<IOperation>? walked, CancellationToken token) {
                if (walked is not { } hops) return null;
                token.ThrowIfCancellationRequested();
                IOperation held = Stripped(operand);
                return Source(held, fin, validation) is not null ? hops.Add(held)
                    : Source(held, kind, validation) is not IInvocationOperation lifted ? null
                    : Among(lifted.TargetMethod, applies) && Receiver(lifted) is { } tupled && Stripped(tupled) is ITupleOperation tuple
                        ? tuple.Elements.Aggregate(walked, (prior, element) => Hops(element, prior, token))
                    : Among(lifted.TargetMethod, traversals)
                        && lifted.Arguments.FirstOrDefault(static argument => argument.Parameter!.Type.TypeKind is TypeKind.Delegate)?.Value is { } mapped
                        && Lambda(mapped) is { } function && Sole(function.Body) is { } returned
                        ? Hops(returned, hops, token)
                    : null;
            }
            Report<IInvocationOperation>(start, [OperationKind.Invocation], (exit, analysis) =>
                Source(exit, validation, fin) is { } inner && Hops(inner, ImmutableArray<IOperation>.Empty, analysis.CancellationToken) is { IsEmpty: false } hops
                && (Source(inner, kind, validation) ?? inner) is IInvocationOperation named
                    ? [Diagnostic.Create(
                        s_rule,
                        Named(exit),
                        [.. hops.Select(static hop => hop.Syntax.GetLocation()), exit.Syntax.GetLocation()],
                        named.TargetMethod.Name,
                        ((IInvocationOperation)hops[0]).TargetMethod.Name,
                        exit.TargetMethod.Name)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SeqSpreadAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1005",
        "`Seq` accumulator copied per step, call `Add`",
        "`{0}` copies `{1}` on every step, write `{1}.Add({2})`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Seq` fold accumulators and loop locals append through `Add` in place of `[.. <seq>, <item>]`.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation).Seq is not { } seq) return;
            static bool Stepped(IOperation operation, ISymbol held) =>
                Ancestor<IOperation>(operation, static step => step is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation) switch {
                    IAnonymousFunctionOperation { Symbol: { Parameters: var parameters } folder } => Same(parameters[0], held) && SymbolEqualityComparer.Default.Equals(parameters[0].Type, folder.ReturnType),
                    ILoopOperation => held is ILocalSymbol,
                    _ => false,
                };
            Report<ICollectionExpressionOperation>(start, [OperationKind.CollectionExpression], (collection, _) =>
                Same(collection.Type, seq) && collection.Elements is { Length: 2 } elements && elements[0] is ISpreadOperation { Operand: var spread } && elements[1] is not ISpreadOperation
                && SymbolEqualityComparer.Default.Equals(spread.Type, collection.Type) && Variable(Stripped(spread)) is { } held && Stepped(collection, held)
                && (held is IParameterSymbol || (Consumer(collection) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation target } && Same(target.Local, held)))
                    ? [Diagnostic.Create(s_rule, collection.Syntax.GetLocation(), collection.Syntax, held.Name, elements[1].Syntax)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantNarrowingAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1007",
        "Redundant `As` or downcast operator, delete the narrowing",
        "`{0}` narrows `{1}` to itself, write `{2}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Delete `As()`, unary `+`, and `>> lower` narrowings of a `K<F, A>` conversion returning the converted value's type.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { Kind: { } kind } package) return;
            Report<IOperation>(start, [OperationKind.Invocation, OperationKind.Unary, OperationKind.Binary], (operation, _) =>
                package.Narrowed(operation) is IConversionOperation { IsImplicit: true, Type: var trait, Operand: { Type: { } held } narrowed }
                && Same(trait, kind) && SymbolEqualityComparer.Default.Equals(held, operation.Type)
                    ? [Diagnostic.Create(s_rule, Named(operation), operation.Syntax, held.ToDisplayString(s_shown), narrowed.Syntax)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionHandlerAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_passed = new(
        "RASM1008",
        "`Match` passing one case through, call the one-handler member",
        "`{0}` returns `{1}` value unchanged, write `{2}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Call a member taking the non-identity handler alone with `Match` result type over `Match` with an identity handler.",
        Link());

    private static readonly DiagnosticDescriptor s_nullable = new(
        "RASM1009",
        "`Option` to nullable outside its conversion member, call `ValueUnsafe` or `ToNullable` by element kind",
        "`Option` value `{0}` reaches a nullable outside its conversion member, write `{1}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Option` converts to a nullable through `ValueUnsafe` for a reference element and `ToNullable` for a value element. `Match`, `Case` casts, and `IsSome` or `IsNone` conditionals restate the conversion, and `ValueUnsafe` on a value element returns `default` for `None`.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_passed, s_nullable];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { Fin: { } fin, Option: { } option, Either: { } either, Validation: { } validation, Try: { } attempt } package) return;
            ISymbol? identity = Declared(start.Compilation, "M:LanguageExt.Prelude.identity``1(``0)").FirstOrDefault();
            ISymbol? matched = Declared(start.Compilation, "P:LanguageExt.Option`1.Case").FirstOrDefault();
            ISymbol? some = Declared(start.Compilation, "P:LanguageExt.Option`1.IsSome").FirstOrDefault();
            ISymbol? none = Declared(start.Compilation, "P:LanguageExt.Option`1.IsNone").FirstOrDefault();
            IMethodSymbol? toNullable = Members(package.OptionExtensions, "ToNullable").SingleOrDefault();
            IMethodSymbol? unsafeValue = Members(package.UnsafeValueAccessExtensions, "ValueUnsafe").FirstOrDefault(method => Same(method.Parameters[0].Type, option));
            ImmutableArray<IMethodSymbol> maps = Members(option, "Map");
            ImmutableArray<INamedTypeSymbol> results = [fin, option, either, validation, attempt];
            ImmutableArray<IMethodSymbol> matches = [.. results.SelectMany(static result => Members(result, "Match"))];
            ImmutableArray<IMethodSymbol> fallbacks = Members(option, "IfNone");
            ITypeSymbol? Identity(IOperation value) =>
                Stripped(value) switch {
                    IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: { Length: 1 } parameters } function }
                        when Sole(function.Body) is IParameterReferenceOperation reference && Same(reference.Parameter, parameters[0]) => parameters[0].Type,
                    IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: { Parameters: { Length: 1 } parameters } method } } when Same(method, identity) => parameters[0].Type,
                    _ => null,
                };
            static bool Empty(IOperation value) =>
                Stripped(value) switch {
                    IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function } => Sole(function.Body) is { } returned && Empty(returned),
                    IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => true,
                    _ => false,
                };
            bool Nulled(ITypeSymbol element, ITypeSymbol? produced) =>
                element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(produced, element)
                : produced is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable && SymbolEqualityComparer.Default.Equals(nullable.TypeArguments[0], element);
            object[] Read(IOperation holder, ITypeSymbol element) => [holder.Syntax, $"{holder.Syntax}.{(element.IsReferenceType ? unsafeValue : toNullable)!.Name}()"];
            bool Held(IOperation? first, IOperation? second, CancellationToken token) {
                while ((first, second) is (IMemberReferenceOperation one, IMemberReferenceOperation other) && Same(one.Member, other.Member) && one switch {
                    IFieldReferenceOperation field => !field.Field.IsVolatile,
                    IPropertyReferenceOperation property => property.Property.GetMethod is { } getter
                        && (getter.IsImplicitlyDeclared || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                            && declarations.All(declared => declared.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null })))
                        && property.Property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property.Property)),
                    _ => false,
                })
                    (first, second) = (one.Instance, other.Instance);
                return (first, second) switch {
                    (ILocalReferenceOperation one, ILocalReferenceOperation other) => Same(one.Local, other.Local),
                    (IParameterReferenceOperation one, IParameterReferenceOperation other) => Same(one.Parameter, other.Parameter),
                    (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
                    _ => false,
                };
            }
            bool Unwraps(IOperation value, IOperation tested, CancellationToken token) => Stripped(value) is IConversionOperation { IsImplicit: false, Operand: var source } && Held(source, tested, token);
            (DiagnosticDescriptor Rule, object[] Arguments)? Handled(IInvocationOperation call) {
                if (Receiver(call) is not { } receiver || call.TargetMethod.ContainingType is not { } owner || !Among(owner, results)) return null;
                ImmutableArray<IArgumentOperation> handled = [.. call.Arguments.Where(argument => argument.Value != receiver)];
                bool optional = Same(owner, option);
                ITypeSymbol element = owner.TypeArguments[0];
                object[] unwrapped = Read(receiver, element);
                if (optional && Among(call.TargetMethod, fallbacks) && handled.Length is 1 && Empty(handled[0].Value) && Nulled(element, call.Type))
                    return (s_nullable, unwrapped);
                if (handled.Length is not 2 || !Among(call.TargetMethod, matches)) return null;
                IArgumentOperation? kept = handled.FirstOrDefault(argument => Identity(argument.Value) is not null);
                IArgumentOperation other = handled.First(argument => argument != kept);
                return (kept, optional && Empty(other.Value) && Nulled(element, call.Type)) switch {
                    (not null, true) => (s_nullable, unwrapped),
                    (null, _) when optional && handled.FirstOrDefault(static argument => !Empty(argument.Value) && argument.Parameter?.Type is INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }) is { } mapped
                        && handled.Any(static argument => Empty(argument.Value))
                        && call.Type is { IsReferenceType: true } or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } =>
                        (s_nullable, [receiver.Syntax, $"{receiver.Syntax}.{maps[0].Name}<{call.Type.ToDisplayString(s_shown)}>({mapped.Value.Syntax}).{unsafeValue!.Name}()"]),
                    ( { Value: var value, Parameter: var parameter }, false) when SymbolEqualityComparer.Default.Equals(Identity(value), call.Type)
                        && owner.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters.Length: 1 } && !Same(member, call.TargetMethod)
                            && SymbolEqualityComparer.IncludeNullability.Equals(member.Parameters[0].Type, other.Parameter!.Type)
                            && SymbolEqualityComparer.IncludeNullability.Equals(member.ReturnType, call.Type)).ToImmutableArray() is { Length: 1 } fits =>
                        (s_passed, [call.TargetMethod.Name, parameter!.Name, $"{receiver.Syntax}.{fits[0].Name}({other.Value.Syntax})"]),
                    _ => null,
                };
            }
            Report<IOperation>(start, [OperationKind.Invocation, OperationKind.Conversion, OperationKind.Conditional], (operation, analysis) =>
                operation switch {
                    IInvocationOperation call when Handled(call) is { } handled => [Diagnostic.Create(handled.Rule, call.Syntax.GetLocation(), handled.Arguments)],
                    IInvocationOperation { TargetMethod.TypeArguments: { Length: 1 } elements } call when Same(call.TargetMethod, unsafeValue) && elements[0].IsValueType
                        && elements[0].OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T && Receiver(call) is { } holder =>
                        [Diagnostic.Create(s_nullable, call.Syntax.GetLocation(), Read(holder, elements[0]))],
                    IConversionOperation { IsImplicit: false, Type: { } target } cast when Stripped(cast.Operand) is IPropertyReferenceOperation { Instance: { } holder, Property.ContainingType: var owner } read
                        && Same(read.Property, matched) && Nulled(owner.TypeArguments[0], target) =>
                        [Diagnostic.Create(s_nullable, cast.Syntax.GetLocation(), Read(holder, owner.TypeArguments[0]))],
                    IConditionalOperation { Condition: IPropertyReferenceOperation { Instance: { } tested, Property.ContainingType: var owner } test, WhenTrue: var present, WhenFalse: { } absent } conditional
                        when ((Same(test.Property, some) && Unwraps(present, tested, analysis.CancellationToken) && Empty(absent))
                                || (Same(test.Property, none) && Unwraps(absent, tested, analysis.CancellationToken) && Empty(present)))
                            && Nulled(owner.TypeArguments[0], conditional.Type) =>
                        [Diagnostic.Create(s_nullable, conditional.Syntax.GetLocation(), Read(tested, owner.TypeArguments[0]))],
                    _ => [],
                });
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LiftedContinuationAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1011",
        "`IO.lift` thunk, `IO.pure` value, or `Pure` value returned from a continuation, write the value",
        "`{0}` continuation returns `{1}`, write `{2}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IO` `Bind` and `SelectMany` continuations return no `IO.lift` thunk, `IO.pure` value, or `Pure` value as their whole result, a body with no call or side effect becomes `Map` under `Bind` and `let` in a later `from` clause, a body returning its parameter leaves the `Bind` receiver, a `Fin` or `Either` thunk lifts its value.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { IOModule: { } io, IO: { } effect } package) return;
            (ImmutableArray<IMethodSymbol> lifts, ImmutableArray<IMethodSymbol> binds, ImmutableArray<IMethodSymbol> maps) = (Members(io, "lift"), Members(effect, "Bind"), Members(effect, "Map"));
            ImmutableArray<IMethodSymbol> pures = [.. Members(io, "pure"), .. Members(package.Prelude, "Pure")];
            ImmutableArray<IMethodSymbol> continuations = [.. binds, .. Members(effect, "SelectMany")];
            ImmutableArray<ITypeSymbol> values = [.. lifts.Where(static lift => lift.Parameters is { Length: 1 } parameters && parameters[0].Type.TypeKind is not TypeKind.Delegate).Select(static lift => lift.Parameters[0].Type.OriginalDefinition)];
            if (lifts.IsEmpty || maps.IsEmpty) return;
            bool Valued(ITypeSymbol? type) => type is not null && values.Contains(type.OriginalDefinition, SymbolEqualityComparer.Default);
            bool Held(IOperation? receiver, CancellationToken token) {
                IOperation? source = receiver is null ? null : Stripped(receiver);
                source = source is not null && package.Narrowed(source) is { } inner ? Stripped(inner) : source;
                if (source is ILocalReferenceOperation { Local.DeclaringSyntaxReferences: { Length: 1 } declared } local
                    && declared[0].GetSyntax(token) is VariableDeclaratorSyntax { Initializer.Value: var initial }) source = local.SemanticModel?.GetOperation(initial, token);
                return source is IInvocationOperation { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: GenericNameSyntax } } } lifted
                    && Among(lifted.TargetMethod, lifts) && Valued(lifted.TargetMethod.TypeArguments[0]);
            }
            Report<IInvocationOperation>(start, [OperationKind.Invocation], (step, analysis) => {
                if (step.Arguments is not { Length: 1 } arguments) return [];
                IAnonymousFunctionOperation? thunk = Lambda(arguments[0].Value) is { Symbol.Parameters.IsEmpty: true, Syntax: LambdaExpressionSyntax { ExpressionBody: not null } and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null } } function
                    ? function
                    : null;
                (IOperation? body, ExpressionSyntax? syntax) = thunk is { Syntax: LambdaExpressionSyntax { ExpressionBody: { } thunked } } && Among(step.TargetMethod, lifts) ? (Sole(thunk.Body), thunked)
                    : thunk is null && Among(step.TargetMethod, pures) && arguments[0].Value.Syntax is ExpressionSyntax given ? (Stripped(arguments[0].Value), given)
                    : (null, null);
                if (body is null || syntax is null
                    || Consumer(step) is not IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation outer } } || Sole(outer.Body) != step
                    || Consumer(outer) is not IDelegateCreationOperation creation || Consumer(creation) is not IArgumentOperation { Parent: IInvocationOperation bind } || !Among(bind.TargetMethod, continuations))
                    return [];
                ITypeSymbol accepted = step.TargetMethod.OriginalDefinition.Parameters[0].Type;
                ITypeSymbol? produced = accepted is INamedTypeSymbol { DelegateInvokeMethod: { } invoke } ? invoke.ReturnType : accepted;
                IParameterSymbol? parameter = outer.Symbol.Parameters.FirstOrDefault();
                string shown = syntax.ToString();
                bool projected = !body.DescendantsAndSelf().Any(static operation => operation is IInvocationOperation or IDynamicInvocationOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                    or IEventAssignmentOperation or IRaiseEventOperation or IDynamicObjectCreationOperation or ITypeParameterObjectCreationOperation or IObjectCreationOperation { Type.IsRecord: false });
                (LambdaExpressionSyntax Continuation, ExpressionSyntax Lifted, ExpressionSyntax Receiver, ITypeSymbol Bound, bool Inferred)? mapped = produced is ITypeParameterSymbol && projected
                    && outer.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: { } lifted } continuation and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
                    && Among(bind.TargetMethod, binds) && bind.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } && bind.TargetMethod.TypeArguments is { Length: 1 } bound
                        ? (continuation, lifted, access.Expression, bound[0], SymbolEqualityComparer.Default.Equals(body.Type, bound[0]))
                        : null;
                (string Text, ImmutableDictionary<string, string?> Properties, Location Location)? written = (produced, step.Syntax.Parent, mapped, body) switch {
                    (ITypeParameterSymbol, FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause, _, _)
                        when projected && !Among(bind.TargetMethod, binds) && SymbolEqualityComparer.Default.Equals(body.Type, step.TargetMethod.TypeArguments[0]) =>
                        ($"let {clause.Identifier.Text} = {shown}", ImmutableDictionary<string, string?>.Empty.Add(nameof(LetClauseSyntax), value: null), step.Syntax.GetLocation()),
                    (_, _, { Inferred: true } map, IParameterReferenceOperation reference) when Same(reference.Parameter, parameter) =>
                        (map.Receiver.ToString(), ImmutableDictionary<string, string?>.Empty.Add(nameof(IParameterReferenceOperation), value: null), Named(bind)),
                    (_, _, { Inferred: true } map, _) =>
                        ($"{maps[0].Name}({map.Continuation.ToString().Substring(0, map.Lifted.SpanStart - map.Continuation.SpanStart)}{shown})",
                            ImmutableDictionary<string, string?>.Empty.Add(nameof(IMethodSymbol), maps[0].Name), Named(bind)),
                    (_, _, { } map, _) => map.Bound.ToMinimalDisplayString(step.SemanticModel!, step.Syntax.SpanStart) switch {
                        var type => ($"{maps[0].Name}<{type}>({map.Continuation.ToString().Substring(0, map.Lifted.SpanStart - map.Continuation.SpanStart)}{shown})",
                            ImmutableDictionary<string, string?>.Empty.Add(nameof(IMethodSymbol), maps[0].Name).Add(nameof(ITypeSymbol), type), Named(bind)),
                    },
                    (INamedTypeSymbol, _, _, _) when Valued(produced) && !Held(Receiver(bind), analysis.CancellationToken) =>
                        (FormattableString.Invariant($"{((InvocationExpressionSyntax)step.Syntax).Expression}({shown})"), ImmutableDictionary<string, string?>.Empty, step.Syntax.GetLocation()),
                    _ => null,
                };
                return written is { } found ? [Diagnostic.Create(s_rule, found.Location, found.Properties, bind.TargetMethod.Name, step.Syntax, found.Text)] : [];
            });
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MapFlattenAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1012",
        "`Map` then `Flatten`, call `Bind`",
        "`{0}` spells `Bind` as `Map` then `Flatten`, call `Bind` with a lambda return type over untyped parameters (`Fin<T> (x) => …`)",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "LanguageExt `Map` over a one-parameter function followed by `Flatten` restates `Bind`, a lambda return type over untyped parameters binds the continuation once against the `Bind` overloads.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
            (ImmutableArray<IMethodSymbol> maps, ImmutableArray<IMethodSymbol> flattens) = (package.Methods("Map"), package.Methods("Flatten"));
            if (maps.IsEmpty || flattens.IsEmpty) return;
            Report<IInvocationOperation>(start, [OperationKind.Invocation], (flatten, _) =>
                Parameterless(flatten) && Among(flatten.TargetMethod, flattens) && Receiver(flatten) is { } receiver && Stripped(receiver) is IInvocationOperation map && Among(map.TargetMethod, maps)
                && map.Arguments.Where(argument => argument.Value != Receiver(map)).ToImmutableArray() is { Length: 1 } stepped
                && stepped[0].Parameter?.Type is INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }
                    ? [Diagnostic.Create(s_rule, flatten.Syntax.GetLocation(), flatten.Syntax)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchPredicateAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM1013",
        "`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`",
        "`Catch` ignores its predicate for an evaluated failure, use `| @catch(...)`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IO` failure cases bypass the predicate passed to `Catch`, the catch operator applies the predicate before invoking recovery.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (LanguageExtTypes.For(start.Compilation) is not { IOModule: { } module, IO: { } io } package) return;
            ControlFlow flow = ControlFlow.For(start.Compilation);
            ImmutableArray<IParameterSymbol> predicates = [.. Members(io, "Catch").SelectMany(static method => method.Parameters)
                .Where(static parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean })];
            ImmutableArray<IMethodSymbol> suspended = [
                .. Members(module, "pure"),
                .. Members(module, "lift", "liftAsync", "liftVAsync").Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
                .. Members(io, "Uninterruptible", "Timeout", "ApplyBack"),
            ];
            ImmutableArray<IMethodSymbol> recoveries = Members(io, "Catch", "IfFail", "Match", "Combine");
            bool Evaluated(IOperation source, CancellationToken token) =>
                ControlFlow.Trace<ControlFlow.Value, IOperation>([ControlFlow.At(source)], current => current.Operation switch {
                    IConversionOperation { OperatorMethod.ContainingType: { } owner } when Same(owner, io) => ([], []),
                    IDelegateCreationOperation { Target: IAnonymousFunctionOperation handler } creation
                        when Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation recovery } && Among(recovery.TargetMethod, recoveries) && Sole(handler.Body) is { } returned =>
                        ([ControlFlow.At(returned)], []),
                    IInvocationOperation call when Among(call.TargetMethod, suspended) => ([], []),
                    IInvocationOperation call when Among(call.TargetMethod, recoveries) => (call.Arguments
                        .Where(argument => argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol parameter &&
                            (Same(parameter, io) || (parameter.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned &&
                                (Same(returned, io) || Same(returned, package.Kind)))))
                        .Select(argument => current.With(argument.Value)), []),
                    IInvocationOperation { Instance: { } receiver } call when Same(call.TargetMethod.ContainingType, io) => ([current.With(receiver)], []),
                    _ when package.Narrowed(current.Operation) is { } narrowed => ([current.With(narrowed)], []),
                    _ when flow.Sources(current, token) is var sources && sources.All(static source => source.HasValue) => (sources.Select(static source => source.Value), []),
                    _ => ([], [current.Operation]),
                }, depthFirst: true, token).Any();
            Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, analysis) =>
                call is { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax }, Instance: { } source }
                && call.Arguments.FirstOrDefault(argument => Among(argument.Parameter, predicates)) is { } predicate
                && !(Lambda(predicate.Value) is { } function && Sole(function.Body)?.ConstantValue is { HasValue: true, Value: true })
                && Evaluated(source, analysis.CancellationToken)
                    ? [Diagnostic.Create(s_rule, call.Syntax.GetLocation())]
                    : []);
        });
    }
}
