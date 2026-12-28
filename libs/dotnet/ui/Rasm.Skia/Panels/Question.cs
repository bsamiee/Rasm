using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Question<TAnswer>(string Title, TAnswer Initial, params Seq<Group<TAnswer>> Groups) where TAnswer : notnull {
    public Option<string> Accept { get; init; }
    public Option<string> Cancel { get; init; }
    public Option<Key> Focus { get; init; }
    public Emphasis Emphasis { get; init; } = Emphasis.Primary;

    public Question<TAnswer> In(Messages messages, CultureInfo culture) {
        StateScope<TAnswer, TAnswer> scope = StateScope.Localized<TAnswer>(messages, culture);
        return this with { Title = scope.Worded(Title), Accept = Accept.Map(scope.Worded), Cancel = Cancel.Map(scope.Worded), Groups = Groups.Map(group => group.Under(scope)) };
    }
}
