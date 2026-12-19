using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Contents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentFileMetrics(Option<FilePath> Path, Option<long> FileLength, bool Modified);

public sealed record PurgeAudit(
    int BlockDefinitions, int AnnotationStyles, int HatchPatterns, int Linetypes, int SectionStyles, int LayoutGroups) {
    public int Total => BlockDefinitions + AnnotationStyles + HatchPatterns + Linetypes + SectionStyles + LayoutGroups;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentAudit {

    // --- [FILES]

    public static IO<DocumentFileMetrics> FileMetrics(RhinoDoc doc)
        => from metadata in IO.lift(() => (
               RawPath: Conversions.Present(doc.Path),
               Modified: doc.Modified)).OnMainThread
           from length in metadata.RawPath.Traverse(static path => IO.liftAsync(env => Task.Run(() => FileSize(path), env.Token))).As().Map(static size => size.Flatten())
           select new DocumentFileMetrics(
               metadata.RawPath.Bind(static path => FilePath.From(path).ToOption()),
               length,
               metadata.Modified);

    internal static Option<long> FileSize(string path) {
        FileInfo file = new(path);
        return file.Exists ? Some(file.Length) : None;
    }

    // --- [PURGE]

    public static IO<PurgeAudit> Unused(RhinoDoc doc, PurgeFilter filter = PurgeFilter.All)
        => IO.lift(() => new PurgeAudit(
            BlockDefinitions: filter.HasFlag(PurgeFilter.BlockDefinitions) ? UnusedBlocks(doc) : 0,
            AnnotationStyles: filter.HasFlag(PurgeFilter.AnnotationStyles) ? UnusedDimensionStyles(doc) : 0,
            HatchPatterns: filter.HasFlag(PurgeFilter.HatchPatterns) ? UnusedHatchPatterns(doc) : 0,
            Linetypes: filter.HasFlag(PurgeFilter.Linetypes) ? UnusedLinetypes(doc) : 0,
            SectionStyles: filter.HasFlag(PurgeFilter.SectionStyles) ? UnusedSectionStyles(doc) : 0,
            LayoutGroups: filter.HasFlag(PurgeFilter.LayoutGroups) ? UnusedLayoutGroups(doc) : 0)).OnMainThread;

    private static int UnusedBlocks(RhinoDoc doc)
        => Conversions.Rows(doc.InstanceDefinitions)
            .Count(static definition => !definition.IsDeleted && !definition.IsReference && !definition.InUse(1));

    private static int UnusedDimensionStyles(RhinoDoc doc) {
        HashSet<Guid> used = toHashSet(ObjectTarget.All.Every(ObjectType.Annotation | ObjectType.ClipPlane).Settings
            .Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings)))
            .Choose(static user => user switch {
                AnnotationObjectBase annotation => Some(annotation.AnnotationGeometry.DimensionStyleId),
                ClippingPlaneObject plane => Some(plane.ClippingPlaneGeometry.DimensionStyleId),
                _ => Option<Guid>.None,
            }));
        Seq<DimensionStyle> live = DimensionStyles.Table.Live(doc);
        HashSet<Guid> parents = toHashSet(live.Choose(static style => Conversions.Present(style.ParentId)));
        int current = doc.DimStyles.CurrentIndex;
        return live.Count(style => !style.IsReference && style.Index != current && !used.Contains(style.Id) && !parents.Contains(style.Id));
    }

    private static int UnusedHatchPatterns(RhinoDoc doc) {
        Func<HatchPattern, bool> styled = SectionStyles.Uses<HatchPattern>(doc, static style => style.HatchIndex);
        int current = doc.HatchPatterns.CurrentHatchPatternIndex;
        return HatchPatterns.Table.Live(doc)
            .Count(pattern => !pattern.IsReference && !pattern.InUse && pattern.Index != current && !styled(pattern));
    }

    private static int UnusedLinetypes(RhinoDoc doc) {
        Func<Linetype, bool> styled = SectionStyles.Uses<Linetype>(doc, static style => style.BoundaryLinetypeIndex);
        int current = doc.Linetypes.CurrentLinetypeIndex;
        return Linetypes.Table.Live(doc)
            .Count(linetype => !linetype.IsReference && !linetype.InUse && linetype.Index != current && !styled(linetype));
    }

    private static int UnusedSectionStyles(RhinoDoc doc)
        => SectionStyles.Table.Live(doc).Count(static style => !style.IsReference && !style.InUse);

    private static int UnusedLayoutGroups(RhinoDoc doc)
        => Conversions.Rows(doc.PageViewGroups).Count(static group => !group.IsDeleted && !group.IsReference && group.MemberCount is 0);

    // --- [FONTS]

    public static IO<MissingFontReading> MissingFonts(RhinoDoc doc) => Fonts.Missing(doc);
}
