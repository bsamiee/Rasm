using System.Collections.Immutable;
using System.Globalization;
using System.Text.RegularExpressions;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DiscardedAwaitableAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM3003",
        "Discarded awaitable, await or return the value",
        "`_ =` discards awaitable `{0}`, await `{0}` or return `{0}` to an awaiting caller",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Await each awaitable value or return it to an awaiting caller in place of a `_ =` discard, outside a call whose declaring type raises an event carrying the awaited result.",
        Link("RASM3003"));

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            static ITypeSymbol? Result(IOperation value, OperationAnalysisContext analysis) {
                if (value.Type is not { } type || analysis.Operation.SemanticModel is not { } source) return null;
                int position = analysis.Operation.Syntax.SpanStart;
                SyntaxAnnotation mark = new();
                ExpressionStatementSyntax statement = SyntaxFactory.ExpressionStatement(
                    SyntaxFactory.AwaitExpression(SyntaxFactory.DefaultExpression(SyntaxFactory.ParseTypeName(type.ToMinimalDisplayString(source, position)))).WithAdditionalAnnotations(mark));
                return source.TryGetSpeculativeSemanticModel(position, statement, out SemanticModel? model)
                    && model.GetAwaitExpressionInfo(model.SyntaxTree.GetRoot(analysis.CancellationToken).GetAnnotatedNodes(mark).OfType<AwaitExpressionSyntax>().Single())
                        is { GetAwaiterMethod: not null, IsCompletedProperty: not null, GetResultMethod: { } result }
                    ? result.ReturnType
                    : null;
            }
            Report<ISimpleAssignmentOperation>(start, [OperationKind.SimpleAssignment], static (assignment, analysis) =>
                assignment is { Target: IDiscardOperation, Value: var value } && Stripped(value) is var awaited && Result(awaited, analysis) is { } result
                && !(result is INamedTypeSymbol { SpecialType: SpecialType.None } carried && awaited is IInvocationOperation { TargetMethod.ContainingType: var owner } && Raises(owner, carried))
                    ? [Diagnostic.Create(Rule, assignment.Syntax.GetLocation(), awaited.Syntax)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeParameterTestAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM3007",
        "Type test on a type parameter, declare a static virtual member",
        "`{0}` tests `{1}` for concrete `{2}`, declare behavior as a static virtual member of the `{1}` constraint",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Static virtual constraint members replace type-parameter tests (pattern, `is`, `as`, `typeof` equality outside external overrides) for concrete project types.",
        Link("RASM3007"));

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("System.Type") is not { } type) return;
            ImmutableArray<IAssemblySymbol> sources = NamespaceOwnerAnalyzer.Projects(start.Compilation, start.Options);
            IAssemblySymbol own = start.Compilation.Assembly;
            ControlFlow flow = ControlFlow.For(start.Compilation);
            ImmutableArray<IMethodSymbol> runtime = Members(start.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
            bool Concrete(ITypeSymbol? tested) =>
                tested is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } named
                && (Same(named.ContainingAssembly, own) || sources.Any(source => Same(named.ContainingAssembly, source)));
            static bool External(ISymbol owner) => Overridden(owner).Skip(1).LastOrDefault() is { } origin && !Sourced(origin);
            (IEnumerable<ControlFlow.Value> Next, IEnumerable<ITypeParameterSymbol?> Found) Visited(ControlFlow.Value current, CancellationToken token) =>
                Stripped(current.Operation) switch {
                    var value => (value, value is ILocalReferenceOperation or IParameterReferenceOperation or IFlowCaptureReferenceOperation ? flow.Values(current.With(value), token) : []) switch {
                        (ITypeOfOperation { TypeOperand: ITypeParameterSymbol input }, _) => ([], [input]),
                        (IInvocationOperation { Instance: { } instance } call, _) when Among(call.TargetMethod, runtime) && Stripped(instance).Type is ITypeParameterSymbol input => ([], [input]),
                        (_, { IsEmpty: false } definitions) when definitions.All(static definition => definition.HasValue) => (definitions.Select(static definition => definition.Value), []),
                        _ => ([], [null]),
                    },
                };
            ITypeParameterSymbol? Parameter(IOperation source, CancellationToken token) =>
                ControlFlow.Trace(flow.Evaluations(source, token), current => Visited(current, token), depthFirst: false, token)
                    .Distinct<ITypeParameterSymbol?>(SymbolEqualityComparer.Default).Take(2).ToArray() is { Length: 1 } origins ? origins[0] : null;
            static (IOperation Site, ITypeSymbol? Input, ITypeSymbol? Tested)? Test(IOperation operation) =>
                operation switch {
                    IDeclarationPatternOperation { MatchesNull: true } => null,
                    IPatternOperation { Parent: IIsPatternOperation test } pattern => (test, pattern.InputType, pattern.NarrowedType),
                    IPatternOperation pattern => (pattern, pattern.InputType, pattern.NarrowedType),
                    IIsTypeOperation test => (test, test.ValueOperand.Type, test.TypeOperand),
                    IConversionOperation { IsTryCast: true } cast => (cast, cast.Operand.Type, cast.Type),
                    _ => null,
                };
            Report<IOperation>(
                start,
                [OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion],
                (operation, _) =>
                    Test(operation) is ( { } site, ITypeParameterSymbol input, var tested) && Concrete(tested)
                        ? [Diagnostic.Create(Rule, site.Syntax.GetLocation(), site.Syntax, input.Name, tested!.Name)]
                        : []);
            Report<IBinaryOperation>(start, [OperationKind.Binary], (binary, analysis) =>
                binary is { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } && Same(binary.LeftOperand.Type, type) && Same(binary.RightOperand.Type, type)
                && !External(Member(analysis.ContainingSymbol))
                && (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                    (ITypeOfOperation typed, var other) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                    (var other, ITypeOfOperation typed) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                    _ => default,
                } is { Other: { } compared, Typed: { } concrete }
                && Parameter(compared, analysis.CancellationToken) is { } parameter
                    ? [Diagnostic.Create(Rule, binary.Syntax.GetLocation(), binary.Syntax, parameter.Name, concrete.Name)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnvisitedRecursionAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM3114",
        "Recursion over a keyed relation without a visited set, mark visited nodes",
        "`{0}` recurses into successors `{1}` looked up by `{2}` with no visited set, test a set of visited nodes or walk a graph traversal",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Successors read from an indexer or function keyed by the current node form a graph that can cycle, so recursion over them tests a set of visited nodes or walks a graph traversal.",
        Link("RASM3114"));

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => Report<IOperation>(start, [OperationKind.Invocation, OperationKind.MethodReference], static (site, analysis) =>
            Recursion(site) is ( { } target, var passed)
            && (Ancestor<ILocalFunctionOperation>(site, function => Same(function.Symbol, target)) is { } local ? (local.Symbol, local) : (analysis.ContainingSymbol, Root(site))) is (IMethodSymbol owner, var body)
            && Same(target, owner)
            && passed.Select(pair => (pair.Source, pair.Parameter, Relation: Relation(pair.Source, pair.Parameter, owner))).FirstOrDefault(static pair => pair.Relation is not null) is { Relation: var (relation, key) } found
            && !Visits(body, site, relation, found.Parameter.Type)
                ? [Diagnostic.Create(Rule, site.Syntax.GetLocation(), owner.Name, Stripped(found.Source).Syntax, key.Name)]
                : []));
    }

    // --- [ANALYSIS]

    private static (IMethodSymbol Target, ImmutableArray<(IOperation Source, IParameterSymbol Parameter)> Passed)? Recursion(IOperation site) =>
        site switch {
            IInvocationOperation call => (call.TargetMethod, [.. call.Arguments.Where(static argument => argument.Parameter is not null)
                .Select(argument => (Source: Successors(argument.Value, site), Parameter: argument.Parameter!)).Where(static pair => pair.Source is not null).Select(static pair => (pair.Source!, pair.Parameter))]),
            IMethodReferenceOperation { Method.Parameters: { Length: 1 } parameters } group when Consumer(group) is IDelegateCreationOperation creation
                && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation call } && Receiver(call) is { } receiver => (group.Method, [(receiver, parameters[0])]),
            _ => null,
        };

    private static IOperation? Successors(IOperation value, IOperation site) =>
        Stripped(value) switch {
            ILocalReferenceOperation local => Ancestor<IForEachLoopOperation>(site, loop => loop.Locals.Contains(local.Local, SymbolEqualityComparer.Default))?.Collection,
            IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } lambda } =>
                Ancestor<IAnonymousFunctionOperation>(site, function => Same(function.Symbol, lambda)) is { } function
                && Ancestor<IArgumentOperation>(function, static _ => true) is { Parent: IInvocationOperation call } ? Receiver(call) : null,
            _ => null,
        };

    private static (IOperation Relation, IParameterSymbol Key)? Relation(IOperation source, IParameterSymbol parameter, IMethodSymbol owner) =>
        Stripped(source) switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } relation, Arguments: { Length: 1 } arguments } => (relation, arguments[0].Value),
            IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } relation, Arguments: { Length: 1 } arguments } => (relation, arguments[0].Value),
            _ => default((IOperation, IOperation)?),
        } is var (held, key) && Stripped(key) is IParameterReferenceOperation { Parameter: var read } && Same(read.ContainingSymbol, owner) && read.Ordinal == parameter.Ordinal
        && Stripped(source).Type is { } successors && Enumerated(successors) is { TypeArguments: { Length: 1 } elements } && SymbolEqualityComparer.Default.Equals(elements[0], parameter.Type)
            ? (held, read)
            : null;

    private static bool Visits(IOperation body, IOperation site, IOperation relation, ITypeSymbol node) =>
        body.DescendantsAndSelf().OfType<IInvocationOperation>().Any(call => call != site
            && Receiver(call) is { } receiver && Stripped(receiver) is ILocalReferenceOperation or IParameterReferenceOperation or IFieldReferenceOperation or IPropertyReferenceOperation { Property.IsIndexer: false }
            && !receiver.Syntax.IsEquivalentTo(relation.Syntax)
            && receiver.Type is { } held && ((Enumerated(held) is { TypeArguments: { Length: 1 } elements } && SymbolEqualityComparer.Default.Equals(elements[0], node))
                || Bases(held).SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>().Any(indexer => indexer is { IsIndexer: true, Parameters.Length: 1 } && SymbolEqualityComparer.Default.Equals(indexer.Parameters[0].Type, node)))
            && call.Arguments.Any(argument => SymbolEqualityComparer.Default.Equals(Stripped(argument.Value).Type, node)));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EscapeCharacterAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM3116",
        "Escape character spelled by its code point, write `\\e`",
        "`{0}` spells the escape character by its code point, write `\\e`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "C# 13 and later write U+001B as `\\e` in character and string literals, in place of a `\\u001B`, `\\U0000001B`, or `\\x1B` escape, a cast of its code point to `char`, `Convert.ToChar`, or `char.ConvertFromUtf32`.",
        Link("RASM3116"));

    private static readonly Regex Escape = new(@"\\(?:u(?<code>[0-9A-Fa-f]{4})|U(?<code>[0-9A-Fa-f]{8})|x(?<code>[0-9A-Fa-f]{1,4})|.)", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture | RegexOptions.Singleline, TimeSpan.FromSeconds(1));

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (start.Compilation is not CSharpCompilation { LanguageVersion: >= LanguageVersion.CSharp13 }) return;
            ImmutableArray<ISymbol> spellings = Declared(start.Compilation, "M:System.Convert.ToChar(System.Int32)", "M:System.Char.ConvertFromUtf32(System.Int32)");
            start.RegisterSyntaxNodeAction(
                static analysis => {
                    SyntaxToken token = analysis.Node switch {
                        LiteralExpressionSyntax { Token: var literal } when literal.Kind() is SyntaxKind.CharacterLiteralToken or SyntaxKind.StringLiteralToken or SyntaxKind.Utf8StringLiteralToken && literal.Text[0] is not '@' => literal,
                        InterpolatedStringTextSyntax { TextToken: var text, Parent: InterpolatedStringExpressionSyntax { StringStartToken: var opening } } when opening.IsKind(SyntaxKind.InterpolatedStringStartToken) => text,
                        _ => default,
                    };
                    foreach (Match escape in Escape.Matches(token.Text).Cast<Match>().Where(static escape => escape.Groups["code"] is { Success: true, Value: var code } && int.Parse(code, NumberStyles.HexNumber, CultureInfo.InvariantCulture) is 0x1B))
                        analysis.ReportDiagnostic(Diagnostic.Create(Rule, Location.Create(analysis.Node.SyntaxTree, new TextSpan(token.SpanStart + escape.Index, escape.Length)), escape.Value));
                },
                SyntaxKind.CharacterLiteralExpression,
                SyntaxKind.StringLiteralExpression,
                SyntaxKind.Utf8StringLiteralExpression,
                SyntaxKind.InterpolatedStringText);
            Report<IOperation>(start, [OperationKind.Conversion, OperationKind.Invocation], (operation, _) =>
                operation switch {
                    IConversionOperation { IsImplicit: false, Type.SpecialType: SpecialType.System_Char, Operand: var code } => code,
                    IInvocationOperation { Arguments: { Length: 1 } arguments } call when Among(call.TargetMethod, spellings) => Stripped(arguments[0].Value),
                    _ => null,
                } is ILiteralOperation { ConstantValue: { HasValue: true, Value: 0x1B } }
                    ? [Diagnostic.Create(Rule, operation.Syntax.GetLocation(), operation.Syntax)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private const string Title = "Trailing comma out of place, end a list closing below its last element with one and a single-line list without";

    private const string Description = "A list's own opening and closing tokens decide its trailing comma: one whose closing token sits on a line below its last element ends that element with a comma, one whose tokens share a line ends without one, and one whose closing token follows its last element on that element's line takes either. Object, collection, array, and `with` initializers, collection expressions, anonymous objects, switch expressions, property patterns, and enums are lists.";

    private static readonly DiagnosticDescriptor Missing = new(
        "RASM3117",
        Title,
        "`{0}` closes a list on a line below its last element, end that element with a comma",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        Description,
        Link("RASM3117"));

    private static readonly DiagnosticDescriptor Stray = new(
        "RASM3117",
        Title,
        "`{0}` closes a single-line list, drop its trailing comma",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        Description,
        Link("RASM3117"));

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Missing, Stray];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterSyntaxNodeAction(
            static analysis => {
                if (Placed(Listed(analysis.Node), analysis.CancellationToken) is { } diagnostic)
                    analysis.ReportDiagnostic(diagnostic);
            },
            SyntaxKind.ObjectInitializerExpression,
            SyntaxKind.CollectionInitializerExpression,
            SyntaxKind.ArrayInitializerExpression,
            SyntaxKind.WithInitializerExpression,
            SyntaxKind.CollectionExpression,
            SyntaxKind.AnonymousObjectCreationExpression,
            SyntaxKind.SwitchExpression,
            SyntaxKind.PropertyPatternClause,
            SyntaxKind.EnumDeclaration);
    }

    // --- [ANALYSIS]

    private static (SyntaxToken Open, SyntaxNodeOrTokenList Items, SyntaxToken Close) Listed(SyntaxNode node) =>
        node switch {
            InitializerExpressionSyntax initializer => (initializer.OpenBraceToken, initializer.Expressions.GetWithSeparators(), initializer.CloseBraceToken),
            CollectionExpressionSyntax collection => (collection.OpenBracketToken, collection.Elements.GetWithSeparators(), collection.CloseBracketToken),
            AnonymousObjectCreationExpressionSyntax anonymous => (anonymous.OpenBraceToken, anonymous.Initializers.GetWithSeparators(), anonymous.CloseBraceToken),
            SwitchExpressionSyntax switched => (switched.OpenBraceToken, switched.Arms.GetWithSeparators(), switched.CloseBraceToken),
            PropertyPatternClauseSyntax pattern => (pattern.OpenBraceToken, pattern.Subpatterns.GetWithSeparators(), pattern.CloseBraceToken),
            EnumDeclarationSyntax declaration => (declaration.OpenBraceToken, declaration.Members.GetWithSeparators(), declaration.CloseBraceToken),
            _ => default,
        };

    private static Diagnostic? Placed((SyntaxToken Open, SyntaxNodeOrTokenList Items, SyntaxToken Close) list, CancellationToken token) =>
        list.Items.LastOrDefault() is { RawKind: not 0 } last && list.Close.SyntaxTree is { } tree
        && (Line(tree, list.Open.SpanStart, token), Line(tree, last.Span.End, token), Line(tree, list.Close.SpanStart, token)) is var (open, end, close)
            ? (last.IsToken, open == close, end < close) switch {
                (true, true, _) => Diagnostic.Create(Stray, last.GetLocation(), list.Close),
                (false, false, true) => Diagnostic.Create(Missing, Location.Create(tree, new TextSpan(last.Span.End, 0)), list.Close),
                _ => null,
            }
            : null;

    private static int Line(SyntaxTree tree, int position, CancellationToken token) => tree.GetLineSpan(new TextSpan(position, 0), token).StartLinePosition.Line;
}
