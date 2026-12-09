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
public sealed class TypeParameterTestAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM3007",
        "Type test on a type parameter, declare a static virtual member",
        "`{0}` tests `{1}` for concrete `{2}`, declare behavior as a static virtual member of the `{1}` constraint",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Static virtual constraint members replace type-parameter tests (pattern, `is`, `as`, `typeof` equality outside external overrides) for concrete project types.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("System.Type") is not { } type) return;
            ControlFlow flow = ControlFlow.For(start.Compilation);
            ImmutableArray<IMethodSymbol> runtime = Members(start.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
            bool Concrete(ITypeSymbol? tested) => tested is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } && Same(tested.ContainingAssembly, start.Compilation.Assembly);
            static bool External(ISymbol owner) => Overridden(owner).LastOrDefault() is { } origin && !Sourced(origin);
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
                        ? [Diagnostic.Create(s_rule, site.Syntax.GetLocation(), site.Syntax, input.Name, tested!.Name)]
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
                    ? [Diagnostic.Create(s_rule, binary.Syntax.GetLocation(), binary.Syntax, parameter.Name, concrete.Name)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EscapeCharacterAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM3116",
        "Escape character spelled by its code point, write `\\e`",
        "`{0}` spells the escape character by its code point, write `\\e`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "C# 13 and later write U+001B as `\\e` in character and string literals, in place of a `\\u001B`, `\\U0000001B`, or `\\x1B` escape, a cast of its code point to `char`, `Convert.ToChar`, or `char.ConvertFromUtf32`.",
        Link());

    private static readonly Regex s_escape = new(@"\\(?:u(?<code>[0-9A-Fa-f]{4})|U(?<code>[0-9A-Fa-f]{8})|x(?<code>[0-9A-Fa-f]{1,4})|.)", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture | RegexOptions.Singleline, TimeSpan.FromSeconds(1));

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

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
                    foreach (Match escape in s_escape.Matches(token.Text).Cast<Match>().Where(static escape => escape.Groups["code"] is { Success: true, Value: var code } && int.Parse(code, NumberStyles.HexNumber, CultureInfo.InvariantCulture) is 0x1B))
                        analysis.ReportDiagnostic(Diagnostic.Create(s_rule, Location.Create(analysis.Node.SyntaxTree, new TextSpan(token.SpanStart + escape.Index, escape.Length)), escape.Value));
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
                    ? [Diagnostic.Create(s_rule, operation.Syntax.GetLocation(), operation.Syntax)]
                    : []);
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private const string Title = "Trailing comma out of place, end a list closing below its last element with one and a single-line list without";

    private const string Description = "A list's own opening and closing tokens decide its trailing comma: one whose closing token sits on a line below its last element ends that element with a comma, one whose tokens share a line ends without one, and one whose closing token follows its last element on that element's line takes either. Object, collection, array, and `with` initializers, collection expressions, anonymous objects, switch expressions, property patterns, and enums are lists.";

    private static readonly DiagnosticDescriptor s_missing = new(
        "RASM3117",
        Title,
        "`{0}` closes a list on a line below its last element, end that element with a comma",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        Description,
        Link());

    private static readonly DiagnosticDescriptor s_stray = new(
        "RASM3117",
        Title,
        "`{0}` closes a single-line list, drop its trailing comma",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        Description,
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_missing, s_stray];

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
                (true, true, _) => Diagnostic.Create(s_stray, last.GetLocation(), list.Close),
                (false, false, true) => Diagnostic.Create(s_missing, Location.Create(tree, new TextSpan(last.Span.End, 0)), list.Close),
                _ => null,
            }
            : null;

    private static int Line(SyntaxTree tree, int position, CancellationToken token) => tree.GetLineSpan(new TextSpan(position, 0), token).StartLinePosition.Line;
}
