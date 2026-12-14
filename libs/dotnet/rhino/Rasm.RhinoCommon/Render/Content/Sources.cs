using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Contents {

    // --- [KINDS]

    internal static RenderContentKind KindOf(RenderContent content)
        => ByKind(content, static _ => RenderContentKind.Material, static _ => RenderContentKind.Environment, static _ => RenderContentKind.Texture);

    private static TResult ByKind<TResult>(RenderContent content, Func<RenderMaterial, TResult> material, Func<RenderEnvironment, TResult> environment, Func<RenderTexture, TResult> texture)
        => content switch {
            RenderMaterial found => material(found),
            RenderEnvironment found => environment(found),
            RenderTexture found => texture(found),
            _ => throw new UnreachableException(),
        };

    // --- [ROWS]

    public static IO<Seq<RenderContent>> Rows(RhinoDoc doc, RenderContentKind kinds)
        => IO.lift(() => toSeq(Listed(doc, kinds)).Strict());

    private static IEnumerable<RenderContent> Listed(RhinoDoc doc, RenderContentKind kinds)
        => Seq<(RenderContentKind Kind, IEnumerable<RenderContent> Table)>(
                (RenderContentKind.Material, doc.RenderMaterials), (RenderContentKind.Environment, doc.RenderEnvironments), (RenderContentKind.Texture, doc.RenderTextures))
            .Where(row => kinds.HasFlag(row.Kind))
            .SelectMany(static row => row.Table);

    public static IO<RenderContent> Resolve(RhinoDoc doc, RenderContentKind kinds, ComponentRef<RenderContent> row, Seq<string> slots)
        => row.Switch(
                (Doc: doc, Kinds: kinds),
                byId: static (state, byId) => IO.lift(() => Optional(RenderContent.FromId(state.Doc, byId.Id)).Filter(found => state.Kinds.HasFlag(KindOf(found)))),
                byIndex: static (state, byIndex) => IO.lift(() => Optional(Listed(state.Doc, state.Kinds).ElementAtOrDefault(byIndex.Index))),
                byName: static (state, byName) => Rows(state.Doc, state.Kinds)
                    .Map(rows => rows.Filter(content => string.Equals(content.Name, byName.Name, StringComparison.Ordinal)))
                    .Bind(named => named.Count > 1
                        ? IO.fail<Option<RenderContent>>(Fault.Of(RhinoReason.Repeated, (state.Kinds, byName.Name)))
                        : IO.pure(named.Head)))
            .Bind(found => IO.lift(() => Conversions.Required(found, subject: (kinds, row))
                .Bind(top => slots.FoldM(top, static (content, slot) => Conversions.Required(content.FindChild(slot), subject: (content.Id, slot))).As())));

    // --- [LIFECYCLE]

    public static RenderContent? FromXml([StringSyntax(StringSyntaxAttribute.Xml)] string xml, RhinoDoc? doc)
        => RenderContent.FromXml(xml, doc) is { } floating ? AutoDeleting(floating, autoDelete: true) : null;

    internal static RenderContent AutoDeleting(RenderContent content, bool autoDelete) {
        AutoDelete(content, autoDelete);
        return content;
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_AutoDelete")]
    private static extern void AutoDelete(RenderContent content, bool autoDelete);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    internal static extern ref int RuntimeSerialNumber(RenderContent content);

    // --- [TABLES]

    public static IO<Unit> Attach(RhinoDoc doc, params Seq<RenderContent> contents)
        => WithinTableChange(doc, Products.Each(contents.Map(content =>
            Products.Accepted(() => ByKind(content, doc.RenderMaterials.Add, doc.RenderEnvironments.Add, doc.RenderTextures.Add))))).Map(unit);

    public static IO<Seq<Guid>> Purge(RhinoDoc doc, RenderContentKind kinds)
        => (from rows in Rows(doc, kinds)
            from undo in use(() => new ContentUndoHelper(doc))
            from purged in WithinTableChange(doc, Products.Each(rows
                .Filter(static content => content.UseCount() is 0 && !content.IsDefaultInstance && !content.IsHiddenByAutoDelete)
                .Map(content => Removed(doc, undo, content))))
            select purged).Bracket();

    private static IO<Guid> Removed(RhinoDoc doc, ContentUndoHelper undo, RenderContent content)
        => (from recorded in IO.lift(() => undo.ModifyContent(content))
            from removed in use(Products.Accepted(() => ByKind(content, doc.RenderMaterials.Remove, doc.RenderEnvironments.Remove, doc.RenderTextures.Remove)).Map(_ => content))
            select removed.Id).Bracket();

    private static IO<T> WithinTableChange<T>(RhinoDoc doc, IO<T> body)
        => (Products.Acquired(IO.lift(() => {
            RenderMaterialTable table = doc.RenderMaterials;
            table.BeginChange(RenderContent.ChangeContexts.Program);
            return table;
        }), static table => IO.lift(table.EndChange)) >> body).Bracket();

    // --- [EDITS]

    public static IO<RenderContent> Edit(RenderContent content, RenderContent.ChangeContexts cc, Seq<Step<RenderContent>> steps)
        => (from undo in IO.lift(() => Optional(content.DocumentOwner)).Bind(static owner => owner.Traverse(static doc => use(() => new ContentUndoHelper(doc))).As())
            from recorded in IO.lift(() => undo.Iter(held => held.ModifyContent(content)))
            from edited in (Products.Acquired(IO.lift(() => content.BeginChange(cc)).Map(content), static begun => IO.lift(begun.EndChange))
                            >> Edits.Apply(Stage.InPlace<RenderContent>(), content, steps)).Bracket()
            select edited).Bracket();

    public static Step<RenderContent> Child(Func<RenderContent?> make, string slot, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => new(target => Products.Transfer(make, child => Products.Accepted(() => target.SetChild(child, slot), member, line), member, line).Map(_ => target), (member, line));

    // --- [CHOOSERS]

    public static IO<(Utilities.ContentNewExistingResults Choice, Seq<Guid> Contents)> ShowContentNewExistingBrowser(
        RhinoDoc doc, Option<Guid> defaultType, Option<Guid> defaultInstance, RenderContentKind kinds, Utilities.ContentNewExistingFlags flags,
        Option<string> presetCategory, Seq<string> categories, Seq<Guid> types)
        => IO.lift(() => Utilities.ShowContentNewExistingBrowser(
                doc, Conversions.Unset(defaultType), Conversions.Unset(defaultInstance), kinds, flags, Conversions.Unset(presetCategory), categories, types, out Guid[] contents)
            is not Utilities.ContentNewExistingResults.None and var choice ? Fin.Succ((Choice: choice, Contents: toSeq(contents))) : Errors.Cancelled);
}
