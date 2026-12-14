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
                Row.Of("Theme", Values.Choice(RhinoTheme.Current, themes.Map(static theme => new ChoiceItem<string>(theme.Name, theme.Name)))),
                Row.Of("Dark mode", Values.Check(Appearance.DarkMode)),
                Row.Of("Command prompt", Values.Choice(Appearance.PromptLocation, toSeq(CommandPromptLocation.Items).Map(static location => new ChoiceItem<CommandPromptLocation>(location, location.Name)))),
                Row.Of("Prompt style", Values.Enumerated<CommandPromptStyle>(Appearance.PromptStyle)),
                Row.Of("Autocomplete commands", Values.Check(Appearance.AutocompleteCommands)),
                Row.Of("Fuzzy autocomplete", Values.Check(Appearance.FuzzyAutocomplete)),
                Row.Of("Toolbar icon size", Values.Number(Whole(Appearance.ToolBarImageSize), s_iconRange)),
                Row.Of("Tab icon size", Values.Number(Whole(Appearance.TabIconSize), s_iconRange)),
                Row.Of("Panel button size", Values.Number(Whole(Appearance.PanelButtonSize), s_iconRange)),
                Row.Of("Sidebar", Values.Check(Showing.Sidebar)))
            + extra);

    private static readonly NumberRange s_iconRange = new(16d, 64d) { Step = Some(1d), Decimals = Some(0) };

    private static Preference<double> Whole(Preference<int> size)
        => size.Map(static held => (double)held, static value => (int)Math.Round(value, MidpointRounding.ToEven));
}
