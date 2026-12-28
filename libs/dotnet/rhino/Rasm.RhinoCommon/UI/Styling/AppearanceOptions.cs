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

    public static StateSource<AppearanceOptions> Source { get; } = StateSource.Join(
        Preference.Of(
            from listed in RhinoTheme.Listed
            let available = toSeq(listed.DistinctBy(static theme => theme.Name, StringComparer.Ordinal)).Strict()
            from name in available.IsEmpty ? IO.pure(Option<string>.None) : RhinoTheme.Current.Read
            select (Current: name.Bind(named => available.Find(theme => string.Equals(theme.Name, named, StringComparison.Ordinal))), Available: available),
            static choice =>
                from listed in RhinoTheme.Listed
                from admitted in IO.lift(() => Fault.Unless(choice.Current.ForAll(theme => listed.Exists(registered => registered == theme)), RhinoReason.Missing, choice.Current))
                from saved in RhinoTheme.Current.Write(choice.Current.Map(static theme => theme.Name))
                select unit,
            Some(RhinoAppearance.Changed)).State,
        Appearance.Choices,
        OpenToolbars.Sidebar.State,
        Appearance.Chrome.State,
        Appearance.Crosshair.State,
        static (theme, choices, sidebar, chrome, crosshair) => new AppearanceOptions(
            theme.Current, choices.Dark, choices.Prompt, choices.Style, choices.Autocomplete, choices.Fuzzy,
            choices.ToolbarIcons, choices.TabIcons, choices.PanelButtons, choices.ToolbarPadding, sidebar, chrome, crosshair) { Themes = theme.Available },
        static options => ((options.Theme, options.Themes),
            new InterfaceChoices(options.DarkMode, options.Prompt, options.PromptStyle, options.Autocomplete, options.Fuzzy,
                options.ToolbarIcons, options.TabIcons, options.PanelButtons, options.ToolbarPadding), options.Sidebar, options.Chrome, options.Crosshair));
}
