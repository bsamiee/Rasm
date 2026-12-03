using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.Analyzers;

// --- [CONSTANTS] -----------------------------------------------------------------------

internal static class Categories {
    internal const string LanguageExt = "LanguageExt";

    internal const string Thinktecture = "Thinktecture";

    internal const string RhinoCommon = "RhinoCommon";

    internal const string Eto = "Eto";

    internal const string CSharp = "CSharp";
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Semantics {

    // --- [REPORTS]

    internal static readonly SymbolDisplayFormat Shown = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    private static readonly string Help = typeof(Semantics).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().Single(static held => held.Key is nameof(Help)).Value;

    internal static string Link([CallerFilePath] string file = "", [CallerLineNumber] int line = 0) => $"{Help}{Path.GetFileName(file)}#L{line.ToString(CultureInfo.InvariantCulture)}";

    internal static ImmutableArray<string> Option(AnalyzerOptions options, string key) =>
        options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue(key, out string? value) ? [.. value.Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static held => held.Trim())] : [];

    internal static void Report<T>(CompilationStartAnalysisContext context, ImmutableArray<OperationKind> kinds, Func<T, OperationAnalysisContext, IEnumerable<Diagnostic>> found) where T : IOperation =>
        context.RegisterOperationAction(
            analysis => {
                foreach (Diagnostic diagnostic in found((T)analysis.Operation, analysis)) {
                    analysis.CancellationToken.ThrowIfCancellationRequested();
                    analysis.ReportDiagnostic(diagnostic);
                }
            },
            kinds);

    internal static void Report(SymbolStartAnalysisContext context, Func<SymbolAnalysisContext, IEnumerable<Diagnostic>> found) =>
        context.RegisterSymbolEndAction(end => {
            foreach (Diagnostic diagnostic in found(end)) {
                end.CancellationToken.ThrowIfCancellationRequested();
                end.ReportDiagnostic(diagnostic);
            }
        });

    internal static void Report<T>(CompilationStartAnalysisContext context, ImmutableArray<OperationKind> kinds, DiagnosticDescriptor rule, Func<T, OperationAnalysisContext, bool> found) where T : IOperation =>
        Report<T>(context, kinds, (operation, analysis) => found(operation, analysis) ? [Diagnostic.Create(rule, operation.Syntax.GetLocation(), operation.Syntax)] : []);

    internal static void Complete(CompilationStartAnalysisContext context, Action<CompilationAnalysisContext, ImmutableDictionary<SyntaxTree, SemanticModel>> action) {
        ConcurrentDictionary<SyntaxTree, SemanticModel> models = [];
        context.RegisterSemanticModelAction(analysis => models[analysis.SemanticModel.SyntaxTree] = analysis.SemanticModel);
        context.RegisterCompilationEndAction(end => action(end, models.ToImmutableDictionary()));
    }

    internal static Location Named(IOperation operation) =>
        operation.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } syntax
            ? Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(access.Name.SpanStart, syntax.Span.End))
            : operation.Syntax.GetLocation();

    // --- [SYMBOLS]

    internal static ImmutableArray<ISymbol> Declared(Compilation compilation, params string[] ids) =>
        [.. ids.SelectMany(id => DocumentationCommentId.GetSymbolsForDeclarationId(id, compilation))];

    internal static ImmutableArray<IMethodSymbol> Members(INamedTypeSymbol? owner, params string[] names) =>
        [.. names.SelectMany(name => owner?.GetMembers(name) ?? []).OfType<IMethodSymbol>()];

    internal static bool Same(ISymbol? symbol, ISymbol? other) =>
        symbol is not null && other is not null && SymbolEqualityComparer.Default.Equals(Declaration(symbol), Declaration(other));

    internal static bool Among<T>(ISymbol? symbol, ImmutableArray<T> members) where T : class, ISymbol {
        if (symbol is null || members.IsEmpty) return false;
        ISymbol declaration = Declaration(symbol);
        foreach (T member in members)
            if (SymbolEqualityComparer.Default.Equals(declaration, Declaration(member))) return true;
        return false;
    }

    internal static IEnumerable<ISymbol> Containers(ISymbol? symbol) {
        for (ISymbol? held = symbol; held is not null; held = held.ContainingSymbol) yield return held;
    }

    internal static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) {
        for (ITypeSymbol? held = type; held is not null; held = held.BaseType) yield return held;
    }

    internal static ISymbol Enclosing(ISymbol symbol) =>
        Containers(symbol).First(static held => held is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction });

    internal static bool Derives(ITypeSymbol? type, INamedTypeSymbol root) => Bases(type).Any(held => Same(held, root));

    internal static AttributeData? Marked(ISymbol symbol, INamedTypeSymbol? attribute) => symbol.GetAttributes().FirstOrDefault(data => attribute is not null && Same(data.AttributeClass, attribute));

    internal static AttributeData? Marked(ISymbol symbol, ImmutableArray<INamedTypeSymbol> attributes) => symbol.GetAttributes().FirstOrDefault(data => Among(data.AttributeClass, attributes));

    internal static bool Sourced(ISymbol symbol) => symbol.Locations.Any(static location => location.IsInSource);

    internal static bool Mentions(ITypeSymbol type, ITypeParameterSymbol held) =>
        SymbolEqualityComparer.Default.Equals(type, held)
        || (type is INamedTypeSymbol { TypeArguments: var arguments } && arguments.Any(argument => Mentions(argument, held)))
        || (type is IArrayTypeSymbol array && Mentions(array.ElementType, held));

    internal static bool Implements(IMethodSymbol method, ISymbol member) => Same(method, member) || Same(method.ContainingType?.FindImplementationForInterfaceMember(member), method);

    internal static ISymbol Member(ISymbol symbol) => symbol is IMethodSymbol { AssociatedSymbol: { } associated } ? associated : symbol;

    internal static IEnumerable<ISymbol> Overridden(ISymbol? member) {
        for (ISymbol? held = member; held is not null; held = held switch {
            IMethodSymbol method => method.OverriddenMethod,
            IPropertySymbol property => property.OverriddenProperty,
            IEventSymbol notification => notification.OverriddenEvent,
            _ => null,
        }) yield return held;
    }

    internal static string Label(IMethodSymbol method) =>
        method.MethodKind is MethodKind.Constructor ? $"new {method.ContainingType.Name}" : $"{method.ContainingType.Name}.{method.Name}";

    internal static string Label(IInvocationOperation call) =>
        call.TargetMethod.MethodKind is MethodKind.DelegateInvoke && call.Instance is { } handed ? handed.Syntax.ToString() : Label(call.TargetMethod);

    private static ISymbol Declaration(ISymbol value) =>
        (value is IMethodSymbol method ? method.AssociatedExtensionImplementation ?? method.ReducedFrom ?? method : value).OriginalDefinition;

    // --- [OPERATIONS]

    internal static T? Ancestor<T>(IOperation operation, Func<T, bool> wanted) where T : class, IOperation {
        for (IOperation? parent = operation.Parent; parent is not null; parent = parent.Parent)
            if (parent is T held && wanted(held)) return held;
        return null;
    }

    internal static bool Inside<T>(IOperation operation) where T : class, IOperation => Ancestor<T>(operation, static _ => true) is not null;

    internal static IOperation? Consumer(IOperation operation) {
        IOperation? parent = operation.Parent;
        while (parent is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion) parent = conversion.Parent;
        return parent;
    }

    internal static IOperation Stripped(IOperation operation) {
        while (operation is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion) operation = conversion.Operand;
        return operation;
    }

    internal static IAnonymousFunctionOperation? Lambda(IOperation value) => Stripped(value) is IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } ? function : null;

    internal static ISymbol? Variable(IOperation reference) =>
        reference switch {
            IParameterReferenceOperation parameter => parameter.Parameter,
            ILocalReferenceOperation local => local.Local,
            _ => null,
        };

    internal static IOperation? Sole(IBlockOperation body) =>
        body.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true }).ToImmutableArray() is { Length: 1 } steps
            ? steps[0] switch {
                IReturnOperation { ReturnedValue: { } returned } => Stripped(returned),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                var step => step,
            }
            : null;

    internal static IOperation? Receiver(IInvocationOperation call) =>
        call.Instance ?? call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value;

    internal static IOperation? Expressed(IOperation block) =>
        block switch {
            IFieldInitializerOperation { Value: var value } => value,
            IMethodBodyOperation { BlockBody: { } body } => Expressed(body),
            IMethodBodyOperation { BlockBody: null, ExpressionBody: { } body } => Expressed(body),
            IBlockOperation { Operations: { Length: 1 } held } when held[0] is IReturnOperation { ReturnedValue: { } value } => value,
            IBlockOperation { Operations: { IsEmpty: false } held } when held[0] is IExpressionStatementOperation { Operation: var value } && held.Skip(1).All(static rest => rest.IsImplicit) => value,
            _ => null,
        };

    internal static bool Parameterless(IInvocationOperation call) => (call.Instance is not null || call.TargetMethod.IsExtensionMethod) && call.Arguments.Length == (call.Instance is null ? 1 : 0);

    internal static IOperation Root(IOperation operation) {
        while (operation.Parent is { } parent) operation = parent;
        return operation;
    }

    internal static bool Written(IOperation reference) {
        while (reference.Parent is ITupleOperation tuple) reference = tuple;
        return reference.Parent switch {
            IAssignmentOperation assignment => assignment.Target == reference,
            IIncrementOrDecrementOperation or IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } => true,
            _ => false,
        };
    }

    internal static ISymbol? Target(IOperation operation) =>
        operation switch {
            IInvocationOperation call => call.TargetMethod,
            IMemberReferenceOperation reference => reference.Member,
            IObjectCreationOperation creation => creation.Constructor,
            _ => null,
        };

    internal static string Key(AttributeData mark) {
        bool Selected(string option, string member) => mark.NamedArguments.FirstOrDefault(named => string.Equals(named.Key, option, StringComparison.Ordinal)).Value is { Type: INamedTypeSymbol type, Value: { } value }
            && type.GetMembers(member).OfType<IFieldSymbol>().Any(field => Equals(field.ConstantValue, value));
        return mark.NamedArguments.Where(static named => named.Key is "KeyMemberName").Select(static named => named.Value.Value).OfType<string>().FirstOrDefault()
            ?? (Selected("KeyMemberAccessModifier", "Private") && Selected("KeyMemberKind", "Field") ? "_key" : "Key");
    }

    internal static (IOperation Subject, ImmutableArray<(IOperation Arm, IOperation? Test, IOperation? Guard)> Arms)? Dispatch(IOperation operation) =>
        operation switch {
            ISwitchExpressionOperation expression => (expression.Value, [.. expression.Arms.Select(static arm => ((IOperation)arm, (IOperation?)arm.Pattern, arm.Guard))]),
            ISwitchOperation statement => (statement.Value, [
                .. statement.Cases.SelectMany(static section => section.Clauses).Select(static clause => clause switch {
                    IPatternCaseClauseOperation patterned => ((IOperation)patterned, (IOperation?)patterned.Pattern, patterned.Guard),
                    ISingleValueCaseClauseOperation valued => (valued, valued.Value, null),
                    IDefaultCaseClauseOperation => (clause, null, null),
                    _ => (clause, clause, null),
                }),
            ]),
            _ => null,
        };
}
