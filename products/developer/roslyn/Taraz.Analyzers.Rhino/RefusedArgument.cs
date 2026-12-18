using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisplayModeOverrideRule() : CompilationStartAnalyzer(Descriptors.DisplayModeOverride) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static held => new RhinoCommonSymbols(held)).ModeOverrides, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 0) is { } mode
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(mode) is { IsEmpty: false } values
                    && values.All(Null))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DisplayModeOverride, call.Syntax.GetLocation(), call.Syntax));
            }),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LiteralToleranceRule() : CompilationStartAnalyzer(Descriptors.LiteralTolerance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.Geometry.Matrix.BackSolve", "O:Rhino.Geometry.Matrix.BackSolvePoints"), static (found, analysis) => {
                if (found is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is {
                        Parameter: { } tolerance, Value: { ConstantValue: { HasValue: true, Value: double value } } written,
                    } && !(value >= 0d))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.LiteralTolerance, written.Syntax.GetLocation(), written.Syntax, tolerance.Name, Label(call.TargetMethod)));
            }),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RefusedArgumentRule() : CompilationStartAnalyzer(Descriptors.RefusedArgument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> writers = host.Members("M:Rhino.Render.RenderContent.SetParameter(System.String,System.Object)");
        ImmutableArray<ISymbol> slots = host.Members("O:Rhino.Render.RenderContent.SetChildSlotParameter");
        ImmutableArray<ISymbol> variantOwners = host.Members("T:Rhino.Render.Fields.Field", "T:Rhino.Render.Variant");
        ImmutableHashSet<ISymbol> variantValues = [
            with(SymbolEqualityComparer.Default),
            .. host.Members(
                "T:System.Boolean", "T:System.Int32", "T:System.Single", "T:System.Double", "T:System.String", "T:System.Drawing.Color",
                "T:Rhino.Display.Color4f", "T:Rhino.Geometry.Vector2d", "T:Rhino.Geometry.Vector3d", "T:Rhino.Geometry.Point2d",
                "T:Rhino.Geometry.Point3d", "T:Rhino.Geometry.Point4d", "T:System.Guid", "T:Rhino.Geometry.Transform", "T:System.DateTime"),
        ];
        bool RefusedVariant(IOperation value)
            => value.Type switch {
                IArrayTypeSymbol { Rank: 1, IsSZArray: true, ElementType.SpecialType: SpecialType.System_Byte } => false,
                IArrayTypeSymbol => value is IArrayCreationOperation,
                { IsValueType: true, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T } type => !variantValues.Contains(type),
                INamedTypeSymbol type when value is IObjectCreationOperation or ILiteralOperation && !Null(value)
                    => !variantValues.Contains(type) && !Bases(type).Any(held => Among(held, variantOwners)),
                _ => false,
            };

        ILookup<ISymbol, (int Slot, Func<IOperation, ImmutableArray<IArgumentOperation>, bool> Refuses, string Effect)> contracts = (
            from row in host.Listed("Arguments", token)
            where row.Length is 4 && row[3].Length > 0
            let choices = row[2].Split('|').Select(choice => choice.Split('&')
                .Select(written => Refusal(written.Trim(), host)).ToImmutableArray()).ToImmutableArray()
            where choices.All(static choice => choice.All(static predicate => predicate is not null))
            let predicates = choices.Select(static choice => choice.OfType<Func<IOperation, ImmutableArray<IArgumentOperation>, bool>>().ToImmutableArray()).ToImmutableArray()
            from member in host.Members(row[0]).OfType<IMethodSymbol>()
            from parameter in member.Parameters
            where string.Equals(parameter.Name, row[1], StringComparison.Ordinal)
            select (Member: Declaration(member), Slot: parameter.Ordinal,
                Refuses: (Func<IOperation, ImmutableArray<IArgumentOperation>, bool>)((value, arguments) =>
                    predicates.Any(choice => choice.All(predicate => predicate(value, arguments)))), Effect: row[3]))
            .ToLookup(static row => row.Member, static row => (row.Slot, row.Refuses, row.Effect), SymbolEqualityComparer.Default);
        return [
            new AnalyzerAction.MemberReference([.. contracts.Select(static row => row.Key)], (found, analysis) => {
                if (Target(found) is IMethodSymbol member
                    && found.ChildOperations.OfType<IArgumentOperation>().ToImmutableArray() is { IsEmpty: false } arguments)
                    foreach (Diagnostic finding in
                        from contract in contracts[Declaration(member)]
                        from argument in arguments
                        let parameter = argument.Parameter
                        where parameter?.Ordinal + (member.ReducedFrom is null ? 0 : 1) == contract.Slot && contract.Refuses(Stripped(argument.Value), arguments)
                        let site = argument.ArgumentKind is ArgumentKind.Explicit ? argument.Value.Syntax : found.Syntax
                        group site by (Site: site, Parameter: parameter?.Name, contract.Effect) into reports
                        select Diagnostic.Create(Descriptors.RefusedArgument, reports.Key.Site.GetLocation(), Label(member),
                            reports.Key.Site, reports.Key.Parameter, reports.Key.Effect))
                        analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.MemberReference([.. writers, .. slots], (found, analysis) => {
                if (found is IInvocationOperation { Instance.Syntax: BaseExpressionSyntax } call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Object) is
                        { Parameter: { } parameter, Value: var written }
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(Stripped(written)) is { IsEmpty: false } values
                    && (Among(call.TargetMethod, slots)
                        ? values.All(static value => Null(value) || value.Type is { IsValueType: true } or IArrayTypeSymbol
                            || value.Type?.SpecialType is SpecialType.System_String)
                        : values.All(RefusedVariant)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.RefusedArgument, written.Syntax.GetLocation(), Label(call.TargetMethod),
                        written.Syntax, parameter.Name, Among(call.TargetMethod, slots)
                            ? "requires the Rhino variant itself"
                            : "cannot represent the value in a Rhino variant"));
            }),
        ];
    }

    private static Func<IOperation, ImmutableArray<IArgumentOperation>, bool>? Refusal(string written, CompilationStart host)
        => written switch {
            "default" => static (value, _) => value is IDefaultValueOperation
                or IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true, Arguments.IsEmpty: true, Initializer: null, Type.IsValueType: true },
            "literal" => static (value, _) => value is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation },
            ['f', 'r', 'o', 'm', ' ', .. var source] when Refusal(source, host) is { } converted
                => (value, arguments) => value is IConversionOperation { OperatorMethod: null, Operand: var operand } && converted(Stripped(operand), arguments),
            ['o', 'n', ' ', .. var source] when Refusal(source, host) is { } receiver
                => (value, arguments) => value is IMemberReferenceOperation { Instance: { } instance } && receiver(Stripped(instance), arguments),
            ['T', ':', ..] => host.Type(written) is { } type
                ? (value, _) => Derives(value.Type, type) || value.Type?.AllInterfaces.Any(face => Same(face, type)) is true
                : null,
            [_, ':', ..] => host.Members(written) is { IsEmpty: false } members ? (value, _) =>
                Among(Target(value), members) || (value.ConstantValue is { HasValue: true, Value: { } constant }
                    && members.OfType<IFieldSymbol>().Any(field =>
                        field.HasConstantValue && Equals(field.ConstantValue, constant) && Same(field.Type, value.Type)))
                : null,
            [('<' or '>') and var direction, .. var comparison] when comparison.Length > 0
                => Ordered(direction, comparison[0] == '=', comparison[(comparison[0] == '=' ? 1 : 0)..].Trim()),
            _ => null,
        };

    private static Func<IOperation, ImmutableArray<IArgumentOperation>, bool> Ordered(char direction, bool inclusive, string bound)
        => double.TryParse(bound, NumberStyles.Float, CultureInfo.InvariantCulture, out double number)
            ? (value, _) => Compare(Number(value), number, direction, inclusive)
            : (value, arguments) => Compare(Number(value), Number(arguments.FirstOrDefault(argument =>
                string.Equals(argument.Parameter?.Name, bound, StringComparison.Ordinal))?.Value), direction, inclusive);

    private static double? Number(IOperation? operation)
        => operation?.ConstantValue is { HasValue: true, Value: IConvertible numeric } && numeric is not (string or char or bool)
            ? numeric.ToDouble(CultureInfo.InvariantCulture)
            : null;

    private static bool Compare(double? value, double? bound, char direction, bool inclusive)
        => value is { } left && bound is { } right && !double.IsNaN(left) && !double.IsNaN(right)
            && (direction == '<' ? left.CompareTo(right) : right.CompareTo(left)) < (inclusive ? 1 : 0);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MeshAppendRule() : CompilationStartAnalyzer(Descriptors.MeshAppend) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> batch = host.Members("M:Rhino.Geometry.Mesh.Append(System.Collections.Generic.IEnumerable{Rhino.Geometry.Mesh})");
        INamedTypeSymbol? list = host.Type(typeof(List<>));
        return [
            new AnalyzerAction.MemberReference(batch, (found, analysis) => {
                if (found is not IInvocationOperation call || Argument(call, 0) is not { } argument) return;
                IOperation meshes = Stripped(argument);
                string? refused = meshes switch {
                    _ when Null(meshes) => "a null sequence",
                    IArrayCreationOperation { Initializer.ElementValues: var elements } when elements.Any(Null) => "a null mesh",
                    ICollectionExpressionOperation { Elements: var elements } when elements.Any(Null) => "a null mesh",
                    IObjectCreationOperation { Type: var type, Initializer.Initializers: var items } when Same(type, list)
                        && items.OfType<IInvocationOperation>().Any(static item => Argument(item, 0) is { } added && Null(added)) => "a null mesh",
                    _ => null,
                };
                if (refused is not null)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MeshAppend, meshes.Syntax.GetLocation(), call.Syntax, refused));
            }),
        ];
    }
}
