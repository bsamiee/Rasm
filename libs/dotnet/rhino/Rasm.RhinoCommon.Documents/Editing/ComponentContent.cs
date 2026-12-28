using System.Collections.Specialized;
using System.Drawing;
using System.Globalization;
using System.IO.Hashing;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class ComponentContent {
    private static readonly Seq<PropertyInfo> s_dimensionSettings = Settings(typeof(DimensionStyle)).Filter(static setting => setting.Name is not nameof(DimensionStyle.Name)).Strict();

    // --- [SETTINGS]

    internal static Seq<PropertyInfo> Settings(Type component)
        => toSeq(component.GetProperties(BindingFlags.Public | BindingFlags.Instance)
            .Where(static property => property is { GetMethod.IsPublic: true, SetMethod.IsPublic: true } && !property.IsDefined(typeof(ObsoleteAttribute), inherit: false)
                && (property.PropertyType.IsValueType || property.PropertyType == typeof(string) || property.PropertyType == typeof(Rhino.DocObjects.Font))
                && (property.Name is nameof(ModelComponent.Name) || typeof(ModelComponent).GetProperty(property.Name) is null))
            .OrderBy(static property => property.Name, StringComparer.Ordinal)).Strict();

    // --- [EQUALITY]

    internal static bool Same<T>(T live, T staged) where T : CommonObject {
        return ReferenceEquals(live, staged) || Compared(live, staged).IfNone(() => (live, staged) switch {
            (ObjectAttributes left, ObjectAttributes right) => AttributeContent.Same(left, right),
            (DimensionStyle left, DimensionStyle right) => DimensionStyleSame(left, right),
            (HatchPattern left, HatchPattern right) => HatchPatternSame(left, right),
            (Layer left, Layer right) => LayerSame(left, right),
            (Linetype left, Linetype right) => LinetypeSame(left, right),
            (SectionStyle left, SectionStyle right) => SectionStyleSame(left, right),
            (GeometryBase left, GeometryBase right) => left.GetType() == right.GetType()
                && GeometryBase.GeometryEquals(left, right)
                && ((left, right) is not (ClippingPlaneSurface clip, ClippingPlaneSurface other) || (ClipParticipation.Of(clip) == ClipParticipation.Of(other)
                    && clip.Depth == other.Depth && toHashSet(clip.ViewportIds()) == toHashSet(other.ViewportIds())))
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right),
            (PageViewGroup left, PageViewGroup right) => PageViewGroupSame(left, right),
            (Markup left, Markup right) => MarkupSame(left, right),
            (ModelComponent left, ModelComponent right) when left.GetType() == right.GetType() =>
                SameId(left.Id, right.Id) && SameText(left.Name, right.Name) && left.DataCRC(0u) == right.DataCRC(0u) && UserDataSame(left, right),
            _ => false,
        });

        static Option<bool> Compared(T left, T right)
            => Native.Available && left is ObjectAttributes or DimensionStyle or HatchPattern or Linetype or SectionStyle
                ? Native.Value<bool>(left.GetType(), same => DocumentNative.rhino_component_same((ON_Object*)Native.ConstPointer(left), (ON_Object*)Native.ConstPointer(right), same), left, right).ToOption()
                : None;

        static bool DimensionStyleSame(DimensionStyle left, DimensionStyle right)
            => SameId(left.Id, right.Id)
                && left.ParentId == right.ParentId
                && SameText(left.Name, right.Name)
                && DimensionStyleContentHash(left) == DimensionStyleContentHash(right)
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right);

        static bool LayerSame(Layer left, Layer right) {
            using SectionStyle? leftSection = left.GetCustomSectionStyle();
            using SectionStyle? rightSection = right.GetCustomSectionStyle();
            bool leftHasOverrides = left.HasPerViewportSettings(Guid.Empty);
            bool rightHasOverrides = right.HasPerViewportSettings(Guid.Empty);
            return SameId(left.Id, right.Id)
                && left.ParentLayerId == right.ParentLayerId
                && SameText(left.Name, right.Name)
                && SameText(left.Description, right.Description)
                && left.IgesLevel == right.IgesLevel
                && SameColor(left.Color, right.Color)
                && SameColor(left.PlotColor, right.PlotColor)
                && SameDouble(left.PlotWeight, right.PlotWeight)
                && left.LinetypeIndex == right.LinetypeIndex
                && left.RenderMaterialIndex == right.RenderMaterialIndex
                && left.SectionStyleIndex == right.SectionStyleIndex
                && left.IsVisible == right.IsVisible
                && left.IsLocked == right.IsLocked
                && left.IsExpanded == right.IsExpanded
                && left.ModelIsVisible == right.ModelIsVisible
                && left.ModelPersistentVisibility == right.ModelPersistentVisibility
                && left.GetPersistentVisibility() == right.GetPersistentVisibility()
                && left.GetPersistentLocking() == right.GetPersistentLocking()
                && left.PerViewportIsVisibleInNewDetails == right.PerViewportIsVisibleInNewDetails
                && leftHasOverrides == rightHasOverrides
                && (!leftHasOverrides || PerViewportLayerSame(left, right))
                && ((leftSection is null && rightSection is null) || (leftSection is not null && rightSection is not null && Same(leftSection, rightSection)))
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right);

            static bool PerViewportLayerSame(Layer a, Layer b)
                => OpenViewportIds().ForAll(id => {
                    bool aHas = a.HasPerViewportSettings(id);
                    bool bHas = b.HasPerViewportSettings(id);
                    return aHas == bHas && (!aHas || (
                        SameColor(a.PerViewportColor(id), b.PerViewportColor(id))
                        && SameColor(a.PerViewportPlotColor(id), b.PerViewportPlotColor(id))
                        && SameDouble(a.PerViewportPlotWeight(id), b.PerViewportPlotWeight(id))
                        && a.PerViewportIsVisible(id) == b.PerViewportIsVisible(id)
                        && a.PerViewportPersistentVisibility(id) == b.PerViewportPersistentVisibility(id)));
                });
        }

        static bool PageViewGroupSame(PageViewGroup left, PageViewGroup right)
            => SameId(left.Id, right.Id)
                && SameText(left.Name, right.Name)
                && SameText(left.Description, right.Description)
                && left.IsExpanded == right.IsExpanded
                && left.MemberCount == right.MemberCount
                && Conversions.Rows(left.GetMembers()).Map(static page => page.MainViewport.Id).Strict()
                    == Conversions.Rows(right.GetMembers()).Map(static page => page.MainViewport.Id).Strict()
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right);

        static bool MarkupSame(Markup left, Markup right) {
            using ViewportInfo? leftViewport = left.Viewport;
            using ViewportInfo? rightViewport = right.Viewport;
            return SameId(left.Id, right.Id)
                && SameText(left.Name, right.Name)
                && SameText(left.Comments, right.Comments)
                && left.IsPageView == right.IsPageView
                && SameText(left.CreatedBy, right.CreatedBy)
                && SameText(left.ModifiedBy, right.ModifiedBy)
                && left.Created == right.Created
                && left.Modified == right.Modified
                && leftViewport?.Id == rightViewport?.Id
                && (left.GetBackgroundImageBytes() ?? []).AsSpan().SequenceEqual((right.GetBackgroundImageBytes() ?? []).AsSpan())
                && UserDataSame(left, right);
        }
    }

    private static bool HatchPatternSame(HatchPattern left, HatchPattern right)
        => SameId(left.Id, right.Id)
            && SameText(left.Name, right.Name)
            && SameText(left.Description, right.Description)
            && left.FillType == right.FillType
            && left.PatternUnitSystem == right.PatternUnitSystem
            && left.AlwaysModelDistances == right.AlwaysModelDistances
            && left.HatchLineCount == right.HatchLineCount
            && Enumerable.Range(0, left.HatchLineCount).All(index => {
                using HatchLine? a = left.HatchLineAt(index);
                using HatchLine? b = right.HatchLineAt(index);
                return (a is null && b is null) || (a is not null && b is not null
                    && SameDouble(a.Angle, b.Angle)
                    && SameDouble(a.BasePoint.X, b.BasePoint.X) && SameDouble(a.BasePoint.Y, b.BasePoint.Y)
                    && SameDouble(a.Offset.X, b.Offset.X) && SameDouble(a.Offset.Y, b.Offset.Y)
                    && a.DashCount == b.DashCount
                    && Enumerable.Range(0, a.DashCount).All(dash => SameDouble(a.DashAt(dash), b.DashAt(dash))));
            })
            && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
            && UserDataSame(left, right);

    private static bool LinetypeSame(Linetype left, Linetype right) {
        Point2d[] leftTaper = left.GetTaperPoints() ?? [];
        Point2d[] rightTaper = right.GetTaperPoints() ?? [];
        return SameId(left.Id, right.Id)
            && SameText(left.Name, right.Name)
            && left.LineCapStyle == right.LineCapStyle
            && left.LineJoinStyle == right.LineJoinStyle
            && SameDouble(left.Width, right.Width)
            && left.WidthUnits == right.WidthUnits
            && left.AlwaysModelDistances == right.AlwaysModelDistances
            && left.SegmentCount == right.SegmentCount
            && Enumerable.Range(0, left.SegmentCount).All(index => {
                left.GetSegment(index, out double aLength, out bool aSolid);
                right.GetSegment(index, out double bLength, out bool bSolid);
                return aSolid == bSolid && SameDouble(aLength, bLength);
            })
            && leftTaper.Length == rightTaper.Length
            && Enumerable.Range(0, leftTaper.Length).All(index => SameDouble(leftTaper[index].X, rightTaper[index].X) && SameDouble(leftTaper[index].Y, rightTaper[index].Y))
            && left.HasShapes == right.HasShapes
            && (!left.HasShapes || (
                SameDouble(left.ShapeSpacing, right.ShapeSpacing)
                && SameDouble(left.ShapeGap, right.ShapeGap)
                && SameDouble(left.ShapeLocalOffset.X, right.ShapeLocalOffset.X)
                && SameDouble(left.ShapeLocalOffset.Y, right.ShapeLocalOffset.Y)
                && LinetypeShapesSame(left, right)))
            && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
            && UserDataSame(left, right);
    }

    private static bool LinetypeShapesSame(Linetype left, Linetype right)
        => Linetypes.WithShapes(left, rows => Linetypes.WithShapes(right, others => rows.Count == others.Count
            && rows.Zip(others).ForAll(static pair => SameDouble(pair.First.LocalOffset, pair.Second.LocalOffset)
                && Same(pair.First.Geometry, pair.Second.Geometry)), static _ => false), static _ => false);

    private static bool SectionStyleSame(SectionStyle left, SectionStyle right) {
        using Linetype? leftBoundary = left.GetBoundaryLinetype();
        using Linetype? rightBoundary = right.GetBoundaryLinetype();
        return SameId(left.Id, right.Id)
            && SameText(left.Name, right.Name)
            && left.BackgroundFillMode == right.BackgroundFillMode
            && SameColor(left.BackgroundFillColor, right.BackgroundFillColor)
            && SameColor(left.BackgroundFillPrintColor, right.BackgroundFillPrintColor)
            && left.BoundaryVisible == right.BoundaryVisible
            && SameDouble(left.BoundaryWidthScale, right.BoundaryWidthScale)
            && SameDouble(left.BoundaryPlotWeightMillimeters, right.BoundaryPlotWeightMillimeters)
            && SameColor(left.BoundaryColor, right.BoundaryColor)
            && SameColor(left.BoundaryPrintColor, right.BoundaryPrintColor)
            && left.SectionFillRule == right.SectionFillRule
            && left.HatchIndex == right.HatchIndex
            && SameDouble(left.HatchScale, right.HatchScale)
            && SameDouble(left.HatchRotationRadians, right.HatchRotationRadians)
            && SameDouble(left.HatchPatternPlotWeightMillimeters, right.HatchPatternPlotWeightMillimeters)
            && SameColor(left.HatchPatternColor, right.HatchPatternColor)
            && SameColor(left.HatchPatternPrintColor, right.HatchPatternPrintColor)
            && left.BoundaryLinetypeIndex == right.BoundaryLinetypeIndex
            && ((leftBoundary is null && rightBoundary is null) || (leftBoundary is not null && rightBoundary is not null && LinetypeSame(leftBoundary, rightBoundary)))
            && UserDataSame(left, right);
    }

    // --- [HASHING]

    internal static UInt128 Hash<T>(T value) where T : CommonObject {
        return Digest(value).IfNone(() => value switch {
            ObjectAttributes attributes => AttributeContent.Hash(attributes),
            DimensionStyle style => DimensionStyleHash(style),
            HatchPattern pattern => HatchPatternHash(pattern),
            Layer layer => LayerHash(layer),
            Linetype linetype => ContentKeys.Of(nameof(Linetype), hash => AppendLinetype(hash.Id(linetype.Id), linetype)),
            SectionStyle section => ContentKeys.Of(nameof(SectionStyle), hash => AppendSectionStyle(hash.Id(section.Id), section)),
            GeometryBase geometry => ContentKeys.Of(nameof(GeometryBase), hash => AppendUserData(
                AppendUserStrings(hash.Integer((int)geometry.ObjectType).Integer(geometry.DataCRC(0u)), geometry.UserStringCount, geometry.GetUserStrings), geometry)),
            PageViewGroup group => PageViewGroupHash(group),
            Markup markup => MarkupHash(markup),
            ModelComponent component => ContentKeys.Of(component.GetType().Name,
                hash => AppendUserData(AppendText(hash.Id(component.Id), component.Name).Integer(component.DataCRC(0u)), component)),
            _ => ContentKeys.Of(value.GetType().Name, hash => AppendUserData(hash.Integer(value.GetHashCode()), value)),
        });

        static Option<UInt128> Digest(T component)
            => Native.Available && component is ObjectAttributes or DimensionStyle or HatchPattern or Linetype or SectionStyle
                ? Native.Value<rhino_sha1>(component.GetType(), hash => DocumentNative.rhino_component_hash_read((ON_Object*)Native.ConstPointer(component), hash), component)
                    .Map(hash => ContentKeys.Of(component.GetType().Name, new ReadOnlySpan<byte>(&hash, sizeof(rhino_sha1)))).ToOption()
                : None;

        static UInt128 DimensionStyleHash(DimensionStyle style)
            => ContentKeys.Of(nameof(DimensionStyle), hash => AppendUserData(
                AppendUserStrings(
                    AppendText(hash.Id(style.Id).Id(style.ParentId), style.Name).Integer(DimensionStyleContentHash(style)),
                    style.UserStringCount, style.GetUserStrings),
                style));

        static UInt128 HatchPatternHash(HatchPattern pattern)
            => ContentKeys.Of(nameof(HatchPattern), hash => {
                XxHash128 head = AppendText(AppendText(hash.Id(pattern.Id), pattern.Name), pattern.Description)
                    .Integer((int)pattern.FillType).Integer((int)pattern.PatternUnitSystem).Integer(Convert.ToInt32(pattern.AlwaysModelDistances))
                    .Integer(pattern.HatchLineCount);
                XxHash128 lined = toSeq(Enumerable.Range(0, pattern.HatchLineCount)).Fold(head, (held, index) => {
                    using HatchLine? line = pattern.HatchLineAt(index);
                    return line is null
                        ? held.Integer(0)
                        : toSeq(Enumerable.Range(0, line.DashCount)).Fold(
                            held.Integer(1).Number(line.Angle).Number(line.BasePoint.X).Number(line.BasePoint.Y)
                                .Number(line.Offset.X).Number(line.Offset.Y).Integer(line.DashCount),
                            (dashHash, dash) => dashHash.Number(line.DashAt(dash)));
                });
                return AppendUserData(AppendUserStrings(lined, pattern.UserStringCount, pattern.GetUserStrings), pattern);
            });

        static UInt128 LayerHash(Layer layer)
            => ContentKeys.Of(nameof(Layer), hash => {
                bool hasOverrides = layer.HasPerViewportSettings(Guid.Empty);
                XxHash128 head = AppendText(AppendText(hash.Id(layer.Id).Id(layer.ParentLayerId), layer.Name), layer.Description)
                    .Integer(layer.IgesLevel).Integer(layer.Color.ToArgb()).Integer(layer.PlotColor.ToArgb()).Number(layer.PlotWeight)
                    .Integer(layer.LinetypeIndex).Integer(layer.RenderMaterialIndex).Integer(layer.SectionStyleIndex)
                    .Integer(Convert.ToInt32(layer.IsVisible)).Integer(Convert.ToInt32(layer.IsLocked)).Integer(Convert.ToInt32(layer.IsExpanded))
                    .Integer(Convert.ToInt32(layer.ModelIsVisible)).Integer(Convert.ToInt32(layer.ModelPersistentVisibility))
                    .Integer(Convert.ToInt32(layer.GetPersistentVisibility())).Integer(Convert.ToInt32(layer.GetPersistentLocking()))
                    .Integer(Convert.ToInt32(layer.PerViewportIsVisibleInNewDetails)).Integer(Convert.ToInt32(hasOverrides));
                XxHash128 overridden = !hasOverrides
                    ? head
                    : OpenViewportIds().Filter(layer.HasPerViewportSettings).Fold(head, (held, id) => held.Id(id)
                        .Integer(layer.PerViewportColor(id).ToArgb()).Integer(layer.PerViewportPlotColor(id).ToArgb())
                        .Number(layer.PerViewportPlotWeight(id)).Integer(Convert.ToInt32(layer.PerViewportIsVisible(id)))
                        .Integer(Convert.ToInt32(layer.PerViewportPersistentVisibility(id))));
                using SectionStyle? customSection = layer.GetCustomSectionStyle();
                XxHash128 sectioned = customSection is null ? overridden.Integer(0) : AppendSectionStyle(overridden.Integer(1), customSection);
                return AppendUserData(AppendUserStrings(sectioned, layer.UserStringCount, layer.GetUserStrings), layer);
            });

        static UInt128 PageViewGroupHash(PageViewGroup group)
            => ContentKeys.Of(nameof(PageViewGroup), hash => AppendUserData(
                AppendUserStrings(
                    AppendText(AppendText(hash.Id(group.Id), group.Name), group.Description)
                        .Integer(Convert.ToInt32(group.IsExpanded))
                        .Rows(Conversions.Rows(group.GetMembers()).Map(static page => page.MainViewport.Id).Strict(), static (held, id) => held.Id(id)),
                    group.UserStringCount, group.GetUserStrings),
                group));

        static UInt128 MarkupHash(Markup markup)
            => ContentKeys.Of(nameof(Markup), hash => {
                using ViewportInfo? viewport = markup.Viewport;
                return AppendUserData(
                    AppendText(AppendText(AppendText(AppendText(hash.Id(markup.Id), markup.Name), markup.Comments)
                        .Integer(Convert.ToInt32(markup.IsPageView)), markup.CreatedBy), markup.ModifiedBy)
                        .Integer(markup.Created.Ticks).Integer(markup.Modified.Ticks)
                        .Id(viewport?.Id ?? Guid.Empty).Bytes(markup.GetBackgroundImageBytes() ?? []),
                    markup);
            });
    }

    private static UInt128 DimensionStyleContentHash(DimensionStyle style)
        => ContentKeys.Of(nameof(DimensionStyle), hash => s_dimensionSettings.Fold(hash.Number(style.DimensionScale), (held, setting) => setting.GetValue(style) switch {
            null => AppendText(held, null),
            string text => AppendText(held, text),
            double number => held.Number(number),
            Guid id => held.Id(id),
            Color color => held.Integer(color.ToArgb()),
            Rhino.DocObjects.Font font => held.Text(font.FamilyName).Text(font.PostScriptName).Text(font.RichTextFontName)
                .Integer((int)font.Weight).Integer((int)font.Style).Integer((int)font.Stretch)
                .Integer(Convert.ToInt32(font.Underlined)).Integer(Convert.ToInt32(font.Strikeout)).Number(font.PointSize),
            var value => held.Integer(Convert.ToInt32(value, CultureInfo.InvariantCulture)),
        }));

    internal static XxHash128 AppendLinetype(XxHash128 hash, Linetype linetype) {
        XxHash128 head = AppendText(hash, linetype.Name)
            .Integer((int)linetype.LineCapStyle).Integer((int)linetype.LineJoinStyle)
            .Number(linetype.Width).Integer((int)linetype.WidthUnits)
            .Integer(Convert.ToInt32(linetype.AlwaysModelDistances))
            .Integer(linetype.SegmentCount);
        XxHash128 segmented = toSeq(Enumerable.Range(0, linetype.SegmentCount)).Fold(head, (held, index) => {
            linetype.GetSegment(index, out double length, out bool solid);
            return held.Number(length).Integer(Convert.ToInt32(solid));
        });
        XxHash128 tapered = segmented.Rows(toSeq(linetype.GetTaperPoints() ?? []), static (held, pt) => held.Number(pt.X).Number(pt.Y));
        XxHash128 shaped = linetype.HasShapes ? AppendShapes(tapered.Integer(1).Number(linetype.ShapeSpacing).Number(linetype.ShapeGap)
            .Number(linetype.ShapeLocalOffset.X).Number(linetype.ShapeLocalOffset.Y)) : tapered.Integer(0);
        return AppendUserData(AppendUserStrings(shaped, linetype.UserStringCount, linetype.GetUserStrings), linetype);

        XxHash128 AppendShapes(XxHash128 held)
            => Linetypes.WithShapes(linetype, rows => held.Rows(rows, static (current, shape) => current.Number(shape.LocalOffset).Integer(Hash(shape.Geometry))),
                _ => held.Integer(linetype.DataCRC(0u)));
    }

    internal static XxHash128 AppendSectionStyle(XxHash128 hash, SectionStyle style) {
        using Linetype? boundary = style.GetBoundaryLinetype();
        XxHash128 head = AppendText(hash, style.Name)
            .Integer((int)style.BackgroundFillMode).Integer(style.BackgroundFillColor.ToArgb()).Integer(style.BackgroundFillPrintColor.ToArgb())
            .Integer(Convert.ToInt32(style.BoundaryVisible)).Number(style.BoundaryWidthScale).Number(style.BoundaryPlotWeightMillimeters)
            .Integer(style.BoundaryColor.ToArgb()).Integer(style.BoundaryPrintColor.ToArgb())
            .Integer((int)style.SectionFillRule).Integer(style.HatchIndex).Number(style.HatchScale).Number(style.HatchRotationRadians)
            .Number(style.HatchPatternPlotWeightMillimeters).Integer(style.HatchPatternColor.ToArgb()).Integer(style.HatchPatternPrintColor.ToArgb())
            .Integer(style.BoundaryLinetypeIndex);
        XxHash128 lined = boundary is null ? head.Integer(0) : AppendLinetype(head.Integer(1), boundary);
        return AppendUserData(lined, style);
    }

    // --- [METADATA]

    internal static Seq<Guid> OpenViewportIds()
        => !RhinoApp.IsOnMainThread
            ? []
            : toSeq(Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true))
                .Bind(static doc => Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.All)))
                .Bind(static view => view is RhinoPageView page
                    ? Seq(view.MainViewport.Id) + Conversions.Rows(page.GetDetailViews()).Map(static detail => detail.Viewport.Id)
                    : Seq(view.MainViewport.Id))
                .Distinct()
                .Order()).Strict();

    internal static bool UserStringsSame(int leftCount, int rightCount, Func<NameValueCollection?> readLeft, Func<NameValueCollection?> readRight)
        => leftCount == rightCount && UserStrings(leftCount, readLeft) == UserStrings(rightCount, readRight);

    internal static XxHash128 AppendUserStrings(XxHash128 hash, int count, Func<NameValueCollection?> read)
        => hash.Rows(UserStrings(count, read), static (held, row) => AppendText(held.Text(row.Key), row.Value));

    private static Seq<(string Key, string? Value)> UserStrings(int count, Func<NameValueCollection?> read)
        => count is 0 || read() is not { Count: > 0 } strings
            ? []
            : toSeq(strings.AllKeys.OfType<string>().Order(StringComparer.Ordinal).Select(key => (key, strings.Get(key)))).Strict();

    internal static bool UserDataSame(CommonObject left, CommonObject right)
        => (!left.HasUserData && !right.HasUserData) || UserDataRows(left) == UserDataRows(right);

    internal static XxHash128 AppendUserData(XxHash128 hash, CommonObject owner)
        => !owner.HasUserData
            ? hash.Integer(0)
            : UserDataRows(owner).Fold(hash.Integer(1), static (held, row) => held.Id(row.TypeId).Integer(row.DictCount).Integer(row.DictSerial)
                .Number(row.Xform.M00).Number(row.Xform.M01).Number(row.Xform.M02).Number(row.Xform.M03)
                .Number(row.Xform.M10).Number(row.Xform.M11).Number(row.Xform.M12).Number(row.Xform.M13)
                .Number(row.Xform.M20).Number(row.Xform.M21).Number(row.Xform.M22).Number(row.Xform.M23)
                .Number(row.Xform.M30).Number(row.Xform.M31).Number(row.Xform.M32).Number(row.Xform.M33));

    private static Seq<(Guid TypeId, int DictCount, uint DictSerial, Transform Xform)> UserDataRows(CommonObject owner)
        => !owner.HasUserData
            ? []
            : toSeq(owner.UserData.Where(static entry => entry?.ShouldWrite is true)
                .Select(static entry => entry is UserDictionary dictionary
                    ? (TypeId: entry.GetType().GUID, DictCount: dictionary.Dictionary.Count, DictSerial: dictionary.Dictionary.ChangeSerialNumber, Xform: entry.Transform)
                    : (TypeId: entry.GetType().GUID, DictCount: -1, DictSerial: 0u, Xform: entry.Transform))
                .OrderBy(static row => row.TypeId)).Strict();

    internal static XxHash128 AppendText(XxHash128 hash, string? value)
        => hash.Rows(Conversions.Present(value).ToSeq(), static (held, text) => held.Text(text));

    private static bool SameId(Guid left, Guid right) => left == right || left == Guid.Empty || right == Guid.Empty;

    internal static bool SameText(string? left, string? right)
        => (string.IsNullOrEmpty(left) && string.IsNullOrEmpty(right)) || string.Equals(left, right, StringComparison.Ordinal);

    internal static bool SameColor(Color left, Color right) => left.ToArgb() == right.ToArgb();

    internal static bool SameDouble(double left, double right) => left.Equals(right);
}

internal static class AttributeContent {
    internal static bool Same(ObjectAttributes left, ObjectAttributes right)
        => string.Equals(left.ToJSON(options: null), right.ToJSON(options: null), StringComparison.Ordinal);

    internal static UInt128 Hash(ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using Linetype? customLinetype = attributes.GetCustomLinetype();
            using SectionStyle? customSection = attributes.GetCustomSectionStyle();
            using MeshingParameters? customMesh = attributes.CustomMeshingParameters;
            bool hasActive = attributes.GetActiveInViewportOverrides(out Guid[]? activeIds, out bool active);
            Plane frame = attributes.ObjectFrame();
            XxHash128 head = ComponentContent.AppendText(ComponentContent.AppendText(hash.Id(attributes.ObjectId), attributes.Name), attributes.Url)
                .Integer(attributes.LayerIndex).Integer(attributes.LinetypeIndex).Integer(attributes.MaterialIndex).Integer(attributes.SectionStyleIndex)
                .Integer(attributes.DisplayOrder).Integer(attributes.WireDensity).Id(attributes.ViewportId).Id(attributes.MarkupId)
                .Integer((int)attributes.Mode).Integer(Convert.ToInt32(attributes.Visible))
                .Integer(Convert.ToInt32(attributes.CastsShadows)).Integer(Convert.ToInt32(attributes.ReceivesShadows))
                .Integer((int)attributes.Space).Integer((int)attributes.ColorSource).Integer((int)attributes.PlotColorSource)
                .Integer((int)attributes.PlotWeightSource).Integer((int)attributes.MaterialSource).Integer((int)attributes.LinetypeSource)
                .Integer((int)attributes.SectionAttributesSource).Integer((int)attributes.ObjectDecoration).Integer((int)attributes.ClippingPlaneLabelStyle)
                .Integer(attributes.ObjectColor.ToArgb()).Integer(attributes.PlotColor.ToArgb()).Number(attributes.PlotWeight)
                .Number(attributes.LinetypePatternScale).Integer(attributes.HatchBackgroundFillColor.ToArgb()).Integer(attributes.HatchBackgroundFillPrintColor.ToArgb())
                .Integer(Convert.ToInt32(attributes.HatchBoundaryVisible)).Integer(attributes.HatchBoundaryColor.ToArgb()).Integer(attributes.HatchBoundaryPlotColor.ToArgb())
                .Integer((int)attributes.HatchBoundaryColorSource).Integer((int)attributes.HatchBoundaryPlotColorSource)
                .Number(attributes.HatchBoundaryPlotWeightMillimeters).Integer(Convert.ToInt32(attributes.DetailBackgroundVisible))
                .Rows((Seq(Guid.Empty) + ComponentContent.OpenViewportIds()).Filter(attributes.HasDisplayModeOverride).Strict(),
                    (held, viewport) => held.Id(viewport).Id(attributes.GetDisplayModeOverride(viewport)))
                .Integer(Convert.ToInt32(attributes.EnableCustomMeshingParameters))
                .Rows(toSeq(attributes.GetGroupList() ?? []), static (held, group) => held.Integer(group))
                .Rows(toSeq((attributes.GetHideInDetailOverrides() ?? []).Order()), static (held, id) => held.Id(id))
                .Integer(Convert.ToInt32(hasActive))
                .Integer(Convert.ToInt32(hasActive && active))
                .Rows(hasActive ? toSeq((activeIds ?? []).Order()) : Seq<Guid>(), static (held, id) => held.Id(id))
                .Rows(toSeq(attributes.Decals).Strict(), static (held, decal) => {
                    using Decal read = decal;
                    return held.Integer(read.CRC);
                })
                .Rows(toSeq(attributes.MaterialRefs.OrderBy(static entry => entry.Key)).Strict(), static (held, entry) => {
                    using MaterialRef row = entry.Value;
                    return held.Id(row.PlugInId).Id(row.FrontFaceMaterialId).Id(row.BackFaceMaterialId)
                        .Integer((int)row.MaterialSource).Integer(row.FrontFaceMaterialIndex).Integer(row.BackFaceMaterialIndex);
                });
            XxHash128 framed = frame.IsValid
                ? head.Integer(1).Number(frame.Origin.X).Number(frame.Origin.Y).Number(frame.Origin.Z)
                    .Number(frame.XAxis.X).Number(frame.XAxis.Y).Number(frame.XAxis.Z)
                    .Number(frame.YAxis.X).Number(frame.YAxis.Y).Number(frame.YAxis.Z)
                : head.Integer(0);
            XxHash128 lined = customLinetype is null ? framed.Integer(0) : ComponentContent.AppendLinetype(framed.Integer(1), customLinetype);
            XxHash128 sectioned = customSection is null ? lined.Integer(0) : ComponentContent.AppendSectionStyle(lined.Integer(1), customSection);
            XxHash128 meshed = customMesh is null
                ? sectioned.Integer(0)
                : sectioned.Integer(1).Number(customMesh.Tolerance).Number(customMesh.RelativeTolerance).Number(customMesh.MinimumTolerance)
                    .Number(customMesh.MinimumEdgeLength).Number(customMesh.MaximumEdgeLength).Number(customMesh.GridAspectRatio)
                    .Number(customMesh.GridAngle).Number(customMesh.GridAmplification).Number(customMesh.RefineAngle)
                    .Integer(customMesh.GridMinCount).Integer(customMesh.GridMaxCount).Integer((int)customMesh.TextureRange)
                    .Integer(Convert.ToInt32(customMesh.JaggedSeams)).Integer(Convert.ToInt32(customMesh.RefineGrid))
                    .Integer(Convert.ToInt32(customMesh.SimplePlanes)).Integer(Convert.ToInt32(customMesh.ComputeCurvature))
                    .Integer(Convert.ToInt32(customMesh.ClosedObjectPostProcess)).Integer(Convert.ToInt32(customMesh.DoublePrecision));
            return ComponentContent.AppendUserData(ComponentContent.AppendUserStrings(meshed, attributes.UserStringCount, attributes.GetUserStrings), attributes);
        });
}
