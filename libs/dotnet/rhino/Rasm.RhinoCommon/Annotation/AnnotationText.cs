using System.Collections.Generic;
using Rasm.RhinoCommon.Annotation.Styles;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AnnotationText {

    // --- [TEXT]

    public static IO<string> Text(RhinoDoc doc, DimensionObject owner)
        => (from style in DimensionStyles.Effective(doc, owner.AnnotationGeometry, None)
            let units = owner.Attributes.Space is ActiveSpace.PageSpace ? doc.PageUnits : doc.ModelUnits
            from text in IO.lift(Fin<string> () => owner.AnnotationGeometry switch {
                LinearDimension linear => linear.GetDistanceDisplayText(units, style),
                AngularDimension angular => angular.GetAngleDisplayText(style),
                RadialDimension radial => radial.GetDistanceDisplayText(units, style),
                OrdinateDimension ordinate => ordinate.GetDistanceDisplayText(units, style),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            select text).Bracket();

    public static IO<Transform> TextTransform(AnnotationBase annotation, DimensionStyle style, double scale, Option<RhinoViewport> viewport)
        => viewport.Traverse(static view => use(() => new ViewportInfo(view))).As().Bind(info => IO.lift(Fin<Transform> () => annotation switch {
            Dimension dimension => Conversions.Required(info).Map(view => dimension.GetTextTransform(view, style, scale, style.DrawForward)),
            TextEntity text => info.Match(Some: view => text.GetTextTransform(view, scale, style), None: () => text.GetTextTransform(scale, style)),
            var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
        })).Bracket();

    public static IO<Seq<Seq<T>>> Outlines<T>(RhinoDoc doc, TextEntity text, Option<Transform> placement, Func<TextEntity, DimensionStyle, IO<Seq<Seq<T>>>> create) where T : GeometryBase
        => (from copy in use(Products.Copied(text))
            from transformed in placement.Traverse(xform =>
                from placing in DimensionStyles.Effective(doc, copy, None)
                from moved in Products.Accepted(() => copy.Transform(xform, placing))
                from released in release(placing)
                select released).As()
            from style in DimensionStyles.Effective(doc, copy, None)
            from backward in IO.lift(() => { style.DrawForward = false; })
            from created in create(copy, style)
            select created).Bracket();

    extension(AnnotationBase annotation) {
        public (string PlainText, Seq<(int Run, int Start, int Length)> Runs) Runs {
            get {
                int[] map = [];
                string plainText = annotation.GetPlainTextWithRunMap(ref map);
                return (plainText, toSeq(map.Chunk(size: 3)).Map(static run => (Run: run[0], Start: run[1], Length: run[2])).Strict());
            }
        }
    }

    // --- [DISPLAY]

    public static IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(Dimension dimension, DimensionStyle style, double scale)
        => IO.lift(Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> () => dimension switch {
            LinearDimension linear => Shown(linear.GetTextRectangle(out Point3d[] corners), corners, linear.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            RadialDimension radial => Shown(radial.GetTextRectangle(out Point3d[] corners), corners, radial.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            OrdinateDimension ordinate => Shown(ordinate.GetTextRectangle(out Point3d[] corners), corners, ordinate.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            Centermark mark => Shown(texted: true, [], mark.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            AngularDimension angular => Shown(angular.GetTextRectangle(out Point3d[] corners), corners, angular.GetDisplayLines(style, scale, out Line[] lines, out Arc[] arcs), lines, arcs),
            var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
        });

    private static Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Shown(bool texted, Point3d[] corners, bool lined, IEnumerable<Line> lines, IEnumerable<Arc> arcs)
        => Fault.Unless(texted && lined, RhinoReason.Declined, (texted, lined))
            .Map(_ => (toSeq(lines).Filter(static line => line.IsValid).Strict(), toSeq(arcs).Filter(static arc => arc.IsValid).Strict(), toSeq(corners)));
}
