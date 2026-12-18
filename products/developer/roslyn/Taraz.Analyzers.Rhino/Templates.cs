using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class RhinoTemplateRule() : TemplateSource(Descriptors.s_definitionInUse);

public sealed class MeshAppendRule() : RuleSource(Descriptors.s_meshAppend) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> batch = host.Members("M:Rhino.Geometry.Mesh.Append(System.Collections.Generic.IEnumerable{Rhino.Geometry.Mesh})");
        INamedTypeSymbol? list = host.Type(typeof(List<>));
        return [
            new Rule.Call(batch, (found, analysis) => {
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
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_meshAppend, meshes.Syntax.GetLocation(), call.Syntax, refused));
            }),
        ];
    }
}

public sealed class ArchivePartRule() : RuleSource(Descriptors.s_archivePart) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> readers = host.Members("M:Rhino.FileIO.File3dm.Read(System.String)", "M:Rhino.FileIO.File3dm.ReadSettings(System.String)");
        ImmutableArray<ISymbol> notes = host.Members("P:Rhino.FileIO.File3dmNotes.Notes");
        ImmutableArray<ISymbol> text = host.Members("M:Rhino.FileIO.File3dm.ReadNotes(System.String)");
        ImmutableDictionary<ISymbol, IMethodSymbol?> actions = (
            from row in new[] {
                (Members: host.Members("P:Rhino.FileIO.File3dm.Notes"), Readers: text),
                (Members: host.Members("P:Rhino.FileIO.File3dm.ArchiveVersion"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadArchiveVersion(System.String)")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.EarthAnchorPoint"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadEarthAnchorPoint(System.String)")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.Settings", "P:Rhino.FileIO.File3dm.StartSectionComments"),
                    Readers: host.Members("M:Rhino.FileIO.File3dm.ReadSettings(System.String)")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.ApplicationName", "P:Rhino.FileIO.File3dm.ApplicationUrl", "P:Rhino.FileIO.File3dm.ApplicationDetails"),
                    Readers: host.Members("O:Rhino.FileIO.File3dm.ReadApplicationData")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.CreatedBy", "P:Rhino.FileIO.File3dm.LastEditedBy", "P:Rhino.FileIO.File3dm.Created",
                    "P:Rhino.FileIO.File3dm.LastEdited", "P:Rhino.FileIO.File3dm.Revision"), Readers: host.Members("O:Rhino.FileIO.File3dm.ReadRevisionHistory")),
            }
            from member in row.Members
            select (member, Reader: row.Readers.OfType<IMethodSymbol>().FirstOrDefault()))
            .ToImmutableDictionary(static row => row.member, static IMethodSymbol? (row) => row.Reader, SymbolEqualityComparer.Default);

        return [
            new Rule.Call(readers, (found, analysis) => {
                if (found is not IInvocationOperation call) return;
                IPropertyReferenceOperation? part = Consumer(call) switch {
                    IPropertyReferenceOperation { Instance: { } instance } read when Stripped(instance) == call => read,
                    IConditionalAccessOperation { Operation: var instance, WhenNotNull: var body } when Stripped(instance) == call
                        => body.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                            .FirstOrDefault(static read => read.Instance is IConditionalAccessInstanceOperation),
                    _ => null,
                };
                if (part is not null && actions.TryGetValue(part.Property.OriginalDefinition, out IMethodSymbol? reader)) {
                    string action = reader is not null && !Same(reader, call.TargetMethod)
                        && (!Among(reader, text) || (Consumer(part) is IPropertyReferenceOperation note && Among(note.Property, notes)))
                        ? Same(reader.ReturnType, call.TargetMethod.ReturnType)
                            ? $"keep the model from {Label(reader)} in a using scope and project the metadata there"
                            : $"use {Label(reader)} when its failure contract applies, or keep the model in a using scope"
                        : "keep the model in a using scope and project the metadata there";
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_archivePart, call.Syntax.GetLocation(), call.Syntax, action));
                }
            }),
        ];
    }
}

public sealed class MeshesShadedRule() : RuleSource(Descriptors.s_meshesShaded) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> single = host.Members("M:Rhino.Display.DisplayPipeline.DrawMeshShaded(Rhino.Geometry.Mesh,Rhino.Display.GrasshopperDisplayMaterial)");
        ISymbol? batch = host.Members(
            "M:Rhino.Display.DisplayPipeline.DrawMeshesShaded(System.Collections.Generic.IEnumerable{Rhino.Geometry.Mesh},Rhino.Display.GrasshopperDisplayMaterial)")
            .FirstOrDefault();
        ImmutableArray<ISymbol> repeats = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Repeat)}");

        return batch is null || single.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.Loop], (found, analysis) => {
                if (found is not IForEachLoopOperation {
                    LoopControlVariable: IVariableDeclaratorOperation { Symbol: var variable },
                    Collection: var collection, Body: var body, SemanticModel: { } model,
                } loop || (body is IBlockOperation block ? Sole(block) : body is IExpressionStatementOperation state ? state.Operation : body)
                        is not IInvocationOperation { Instance: { } pipeline } call
                    || !Among(call.TargetMethod, single) || Argument(call, 0) is not { } element || !Same(Variable(Stripped(element)), variable)
                    || Argument(call, 1) is not { } material || !Stable(pipeline) || !Stable(material)
                    || !(Stripped(collection) switch {
                        IInvocationOperation repeated => Among(repeated.TargetMethod, repeats)
                            && Argument(repeated, 1)?.ConstantValue is { HasValue: true, Value: int and > 1 },
                        IArrayCreationOperation { Initializer.ElementValues: [var first, var second, .. var remaining] }
                            => Stable(first) && Same(Variable(Stripped(first)), Variable(Stripped(second)))
                                && remaining.All(part => Same(Variable(Stripped(first)), Variable(Stripped(part)))),
                        _ => false,
                    })) return;

                analysis.ReportDiagnostic(Descriptors.s_meshesShaded.With(
                    loop.Syntax.GetLocation(), model, [Edits.Replace(loop.Syntax, $"{pipeline}.{batch}({collection}, {material});")],
                    analysis.CancellationToken, loop.Syntax, Label(batch)));
            }),
        ];

        static bool Stable(IOperation value) => Stripped(value) is ILocalReferenceOperation { Local.RefKind: RefKind.None }
            or IParameterReferenceOperation { Parameter.RefKind: RefKind.None };
    }
}

public sealed class VectorAngleRule() : RuleSource(Descriptors.s_vectorAngle) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> unitize = host.Members("M:Rhino.Geometry.Vector3d.Unitize");
        ImmutableArray<ISymbol> acos = host.Members("M:System.Math.Acos(System.Double)", "M:System.Double.Acos(System.Double)");
        ImmutableArray<ISymbol> clamp = host.Members("M:System.Math.Clamp(System.Double,System.Double,System.Double)");
        ImmutableArray<ISymbol> dot = host.Members("M:Rhino.Geometry.Vector3d.Multiply(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)",
            "M:Rhino.Geometry.Vector3d.op_Multiply(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)");
        ImmutableArray<ISymbol> unset = host.Members("F:Rhino.RhinoMath.UnsetValue");
        IMethodSymbol? angle = host.Members("M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)")
            .OfType<IMethodSymbol>().FirstOrDefault();

        return angle is null || unitize.IsEmpty || acos.IsEmpty || clamp.IsEmpty || dot.IsEmpty || unset.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.Conditional], (found, analysis) => {
                if (found is not IConditionalOperation { SemanticModel: { } model } formula
                    || Ancestor<IBlockOperation>(formula, static _ => true) is not { } body) return;
                bool returned = body.Operations switch {
                    [_, _, IReturnOperation { ReturnedValue: var value }] => value == formula,
                    [_, _, IVariableDeclarationGroupOperation {
                            Declarations: [{ Declarators: [{ Symbol: { RefKind: RefKind.None } local, Initializer: null }], Initializer: null }],
                        },
                        IExpressionStatementOperation { Operation: ISimpleAssignmentOperation { IsRef: false, Target: var stored, Value: var value } },
                        IReturnOperation { ReturnedValue: { } result }]
                        => value == formula && Same(Variable(Stripped(stored)), local) && Same(Variable(Stripped(result)), local),
                    _ => false,
                };
                if (!returned
                    || Copied(body.Operations[0], angle.ContainingType) is not { } first || Copied(body.Operations[1], angle.ContainingType) is not { } second
                    || second.Value.DescendantsAndSelf().Any(held => Same(Variable(held), first.Local))
                    || formula is not { Condition: IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null,
                        LeftOperand: IInvocationOperation { Instance: { } left } initFirst, RightOperand: IInvocationOperation { Instance: { } right } initSecond },
                        WhenTrue: IInvocationOperation arc, WhenFalse: { } failure }
                    || !Among(initFirst.TargetMethod, unitize) || !Same(Variable(Stripped(left)), first.Local)
                    || !Among(initSecond.TargetMethod, unitize) || !Same(Variable(Stripped(right)), second.Local)
                    || !Among(Target(Stripped(failure)), unset) || !Among(arc.TargetMethod, acos)
                    || Argument(arc, 0) is not IInvocationOperation bounded || !Among(bounded.TargetMethod, clamp)
                    || Argument(bounded, 1)?.ConstantValue is not { HasValue: true, Value: -1d }
                    || Argument(bounded, 2)?.ConstantValue is not { HasValue: true, Value: 1d }
                    || Argument(bounded, 0) is not { } product || !Among(Target(product), dot)
                    || !(product switch {
                        IBinaryOperation multiplied => Same(Variable(Stripped(multiplied.LeftOperand)), first.Local)
                            && Same(Variable(Stripped(multiplied.RightOperand)), second.Local),
                        IInvocationOperation multiplied => Argument(multiplied, 0) is { } a && Argument(multiplied, 1) is { } b
                            && Same(Variable(Stripped(a)), first.Local) && Same(Variable(Stripped(b)), second.Local),
                        _ => false,
                    })) return;

                analysis.ReportDiagnostic(Descriptors.s_vectorAngle.With(
                    formula.Syntax.GetLocation(), model,
                    [
                        Edits.Replace(body.Operations[0].Syntax, $"return {angle.ContainingType}.{angle}({first.Value}, {second.Value});"),
                        .. body.Operations.Skip(1).Select(step => Edits.Remove(step.Syntax, analysis.CancellationToken)),
                    ],
                    analysis.CancellationToken, formula.Syntax, Label(angle)));
            }),
        ];

        static (ILocalSymbol Local, IOperation Value)? Copied(IOperation statement, ITypeSymbol vector)
            => statement is IVariableDeclarationGroupOperation {
                Declarations: [{ Declarators: [{ Symbol: { RefKind: RefKind.None, Type: var type } local, Initializer.Value: var held }] }],
            } && Same(type, vector) ? (local, held) : null;
    }
}
