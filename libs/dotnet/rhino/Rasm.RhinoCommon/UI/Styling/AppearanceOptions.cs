using System.ComponentModel.DataAnnotations;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rhino.ApplicationSettings;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AppearanceOptions(
    Option<RhinoTheme> Theme,
    bool DarkMode,
    CommandPromptLocation Prompt,
    CommandPromptStyle PromptStyle,
    bool Autocomplete,
    bool Fuzzy,
    [property: Range(Appearance.IconMinimum, Appearance.IconMaximum)] int ToolbarIcons,
    [property: Range(Appearance.IconMinimum, Appearance.IconMaximum)] int TabIcons,
    [property: Range(Appearance.IconMinimum, Appearance.PanelIconMaximum)] int PanelButtons,
    [property: Range(Appearance.PaddingMinimum, Appearance.PaddingMaximum)] int ToolbarPadding,
    bool Sidebar,
    ChromeOptions Chrome,
    CrosshairOptions Crosshair) : IDomains<AppearanceOptions> {

    private Seq<RhinoTheme> Themes { get; init; }

    public static Seq<DomainRule<AppearanceOptions>> Domains { get; } = [
        DomainRule.Of<AppearanceOptions, RhinoTheme>(static options => options.Theme, static options => options.Themes),
    ];

    private static readonly Preference<(Option<RhinoTheme> Current, Seq<RhinoTheme> Available)> s_theme = Preference.Of(
        from listed in RhinoTheme.Listed
        let available = toSeq(listed.DistinctBy(static theme => theme.Name, StringComparer.Ordinal)).Strict()
        from name in available.IsEmpty ? IO.pure(Option<string>.None) : RhinoTheme.Current.Read
        select (Current: name.Bind(named => available.Find(theme => string.Equals(theme.Name, named, StringComparison.Ordinal))), Available: available),
        static choice =>
            from listed in RhinoTheme.Listed
            from admitted in IO.lift(() => Fault.Unless(choice.Current.ForAll(theme => listed.Exists(registered => registered == theme)), RhinoReason.Missing, choice.Current))
            from saved in RhinoTheme.Current.Write(choice.Current.Map(static theme => theme.Name))
            select unit);

    public static StateSource<AppearanceOptions> Source { get; } = Preference.Of(
        from theme in s_theme.Read
        from dark in Appearance.DarkMode.Read
        from prompt in Appearance.PromptLocation.Read
        from style in Appearance.PromptStyle.Read
        from autocomplete in Appearance.AutocompleteCommands.Read
        from fuzzy in Appearance.FuzzyAutocomplete.Read
        from toolbar in Appearance.ToolBarImageSize.Read
        from tab in Appearance.TabIconSize.Read
        from panel in Appearance.PanelButtonSize.Read
        from padding in Appearance.ButtonPadding.Read
        from sidebar in OpenToolbars.Sidebar.Read
        from chrome in Appearance.Chrome.Read
        from crosshair in Appearance.Crosshair.Read
        select new AppearanceOptions(theme.Current, dark, prompt, style, autocomplete, fuzzy, toolbar, tab, panel, padding, sidebar, chrome, crosshair) { Themes = theme.Available },
        static options => Preference.Swap(
            s_theme.Swap((options.Theme, options.Themes)),
            Appearance.DarkMode.Swap(options.DarkMode),
            Appearance.PromptLocation.Swap(options.Prompt),
            Appearance.PromptStyle.Swap(options.PromptStyle),
            Appearance.AutocompleteCommands.Swap(options.Autocomplete),
            Appearance.FuzzyAutocomplete.Swap(options.Fuzzy),
            Appearance.ToolBarImageSize.Swap(options.ToolbarIcons),
            Appearance.TabIconSize.Swap(options.TabIcons),
            Appearance.PanelButtonSize.Swap(options.PanelButtons),
            Appearance.ButtonPadding.Swap(options.ToolbarPadding),
            OpenToolbars.Sidebar.Swap(options.Sidebar),
            Appearance.Chrome.Swap(options.Chrome),
            Appearance.Crosshair.Swap(options.Crosshair)).Map(unit),
        Some(RhinoAppearance.Changed + AppSettings.Changed + SettingsNode.Application.Saved)).State;
}
