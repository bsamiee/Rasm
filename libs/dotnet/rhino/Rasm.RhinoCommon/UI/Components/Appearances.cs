using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;

namespace Rasm.RhinoCommon.UI.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Appearances {
    public static ControlRows Rows(Seq<RhinoTheme> themes, params Seq<Row> extra)
        => ControlRows.Fixed(
            Seq(
                Row.Of("Theme", RhinoTheme.Current, themes.Map(static theme => new ChoiceItem<string>(theme.Name, theme.Name))),
                Row.Of("Dark mode", Appearance.DarkMode),
                Row.Of("Command prompt", Appearance.PromptLocation, s_promptLocations),
                Row.Of("Prompt style", Appearance.PromptStyle, s_promptStyles),
                Row.Of("Autocomplete commands", Appearance.AutocompleteCommands),
                Row.Of("Fuzzy autocomplete", Appearance.FuzzyAutocomplete),
                Row.Of("Toolbar icon size", Whole(Appearance.ToolBarImageSize), s_iconRange),
                Row.Of("Tab icon size", Whole(Appearance.TabIconSize), s_iconRange),
                Row.Of("Panel button size", Whole(Appearance.PanelButtonSize), s_iconRange),
                Row.Of("Sidebar", Toolbars.Sidebar))
            + extra);

    private static readonly Seq<ChoiceItem<CommandPromptLocation>> s_promptLocations =
        toSeq(CommandPromptLocation.Items).Map(static location => new ChoiceItem<CommandPromptLocation>(location, location.Name)).Strict();

    private static readonly Seq<ChoiceItem<CommandPromptStyle>> s_promptStyles =
        toSeq(Enum.GetValues<CommandPromptStyle>()).Map(static style => new ChoiceItem<CommandPromptStyle>(style, style.ToString())).Strict();

    private static readonly NumberRange s_iconRange = new(16d, 64d) { Step = Some(1d), Decimals = Some(0) };

    private static Preference<double> Whole(Preference<int> size)
        => size.Map(static held => (double)held, static value => (int)Math.Round(value, MidpointRounding.ToEven));
}
