using BitFaster.Caching.Lru;

namespace Rasm.Skia.Styling;

public sealed record StyleSheet(HashMap<StyleRole, ViewStyle> Styles) : Monoid<StyleSheet> {
    private static readonly FastConcurrentLru<IconFamily, StyleSheet> s_sheets = new(capacity: 16);

    public static StyleSheet Empty { get; } = new([]);
    public static StyleSheet Base => For(IconFamily.Lucide);
    public static StyleSheet Hueless => DefaultStyles.Hueless;

    public Seq<StyleRole> Roles => toSeq(Styles.Keys).Strict();

    public static StyleSheet For(IconFamily icons) => s_sheets.GetOrAdd(icons, DefaultStyles.WithIcons);

    public StyleSheet Combine(StyleSheet rhs) => new(Styles.Union(rhs.Styles, Merge: static (_, under, over) => under.Combine(over)));
}
