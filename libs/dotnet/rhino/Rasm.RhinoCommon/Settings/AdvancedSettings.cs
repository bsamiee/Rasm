using System.Runtime.CompilerServices;
using Rasm.Editing;

namespace Rasm.RhinoCommon.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AdvancedSettings {
    private static readonly SettingsNode s_general = SettingsNode.Options.Child("General");
    private static readonly SettingsNode s_mouse = SettingsNode.Options.Child("Mouse");
    private static readonly SettingsNode s_modelAid = SettingsNode.Options.Child("ModelAid");
    private static readonly SettingsNode s_appearance = SettingsNode.Options.Child("Appearance");
    private static readonly SettingsNode s_graphics = SettingsNode.Options.Child("OpenGL");
    private static readonly SettingsNode s_themes = SettingsNode.Options.Child("Themes");
    private static readonly SettingsNode s_runtime = SettingsNode.Application.Child("UI").Child("Settings");

    private static Preference<Option<T>> Stored<T>(SettingsNode section, [CallerMemberName] string key = "") where T : notnull => Preference.Stored<T>(section, new Key.Named(key));

    // --- [GENERAL]

    public static Preference<Option<bool>> MouseOverHighlight { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> MouseOverHighlightSubObjects { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> SilhouetteHighlighting { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> ViewportXEdgesShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> SelectedObjectCornersShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> HiddenLineEnabled { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> HiddenLinesShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> DemoteRealtimeViewsToRenderedOnLoad { get; } = Stored<bool>(s_general);
    public static Preference<Option<int>> ViewportXEdgeThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> ViewportXEdgeStyle { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteMethod { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteHighlightOuterScale { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SelectedObjectCornerThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> HiddenLineMode { get; } = Stored<int>(s_general);
    public static Preference<Option<double>> ViewportXEdgeLength { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> ViewportXEdgeSensitivity { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SilhouetteHighlightInnerFactor { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SilhouetteHighlightInnerColorScale { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SelectedObjectCornerLength { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> HiddenLineColorMixingFactor { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> HiddenLineThicknessScale { get; } = Stored<double>(s_general);
    public static Preference<Option<System.Drawing.Color>> SelectedObjectCornerColor { get; } = Stored<System.Drawing.Color>(s_general);
    public static Preference<Option<System.Drawing.Color>> HiddenLineColor { get; } = Stored<System.Drawing.Color>(s_general);
    public static Preference<Option<bool>> IncludeDisplayModesInViewMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInViewMenu));
    public static Preference<Option<bool>> IncludeDisplayModesInObjectMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInObjectMenu));
    public static Preference<Option<bool>> IncludeDisplayModesInGripMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInGripMenu));

    // --- [MOUSE]

    public static Preference<Option<bool>> TransparentOccluders { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickOccluded { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickingIgnoresGrouping { get; } = Stored<bool>(s_mouse);

    // --- [MODELING_AIDS]

    public static Preference<Option<bool>> ShowOrthoHashMarks { get; } = Stored<bool>(s_modelAid);
    public static Preference<Option<bool>> DominantOrtho { get; } = Stored<bool>(s_modelAid);

    public static Preference<Option<bool>> AutoHideGuides { get; } = Stored<bool>(SettingsNode.Options.Child("SmartTrack"));

    // --- [APPEARANCE]

    public static Preference<Option<int>> DirectionArrowThickness { get; } = Stored<int>(s_appearance);

    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorU { get; } = Stored<System.Drawing.Color>(s_appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorV { get; } = Stored<System.Drawing.Color>(s_appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorW { get; } = Stored<System.Drawing.Color>(s_appearance);

    public static Preference<Option<bool>> ShowViewportBorder { get; } = Stored<bool>(s_appearance);

    // --- [GRAPHICS]

    public static Preference<Option<double>> WireThicknessScale { get; } = Stored<double>(s_graphics);
    public static Preference<Option<double>> SkylightShadowResolutionScale { get; } = Stored<double>(s_graphics);

    public static Preference<Option<bool>> AllowGpuProcedurals { get; } = Stored<bool>(s_graphics);
    public static Preference<Option<bool>> QuadBuffering { get; } = Stored<bool>(s_graphics);

    // --- [THEMES]

    public static Preference<Option<int>> ApplicationVisualTheme { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> CommandOptionsPresentationStyle { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> LeftSidebarWidth { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> RightSidebarWidth { get; } = Stored<int>(s_themes);

    public static Preference<Option<bool>> UseVibrancy { get; } = Stored<bool>(s_themes);
    public static Preference<Option<bool>> LeftSidebarIsOpen { get; } = Stored<bool>(s_themes);
    public static Preference<Option<bool>> RightSidebarIsOpen { get; } = Stored<bool>(s_themes);

    public static Preference<Option<string>> InspectorSidebarSections { get; } = Stored<string>(s_themes);

    // --- [EDIT_DELAYS]

    public static Preference<Option<NodaTime.Duration>> TextChangingDelay { get; } = Delay(Stored<double>(s_runtime, "TextChangingEventsDelay"));

    public static Preference<Option<NodaTime.Duration>> StepDelay { get; } = Delay(Stored<double>(s_runtime, "StepEventsDelay"));

    private static Preference<Option<NodaTime.Duration>> Delay(Preference<Option<double>> seconds)
        => seconds.Map(static stored => stored.Map(NodaTime.Duration.FromSeconds), static delay => delay.Map(static held => held.TotalSeconds));
}
