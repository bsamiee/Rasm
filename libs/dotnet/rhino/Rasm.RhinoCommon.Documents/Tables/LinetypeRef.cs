using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class BuiltInLinetype {
    public static readonly BuiltInLinetype Continuous = new(static () => Linetype.Continuous);
    public static readonly BuiltInLinetype ByLayer = new(static () => Linetype.ByLayer);
    public static readonly BuiltInLinetype ByParent = new(static () => Linetype.ByParent);
    public static readonly BuiltInLinetype Hidden = new(static () => Linetype.Hidden);
    public static readonly BuiltInLinetype Dashed = new(static () => Linetype.Dashed);
    public static readonly BuiltInLinetype DashDot = new(static () => Linetype.DashDot);
    public static readonly BuiltInLinetype Center = new(static () => Linetype.Center);
    public static readonly BuiltInLinetype Border = new(static () => Linetype.Border);
    public static readonly BuiltInLinetype Dots = new(static () => Linetype.Dots);

    private static readonly Lazy<FrozenDictionary<BuiltInLinetype, (int Index, string Name)>> s_rows = new(static () =>
        Items.ToFrozenDictionary(static item => item, static item => {
            using Linetype held = item.Pattern();
            return (held.Index, held.Name);
        }));

    public int Index => s_rows.Value[this].Index;

    public string Name => s_rows.Value[this].Name;

    [UseDelegateFromConstructor]
    public partial Linetype Pattern();
}

public readonly union LinetypeRef(BuiltInLinetype, ComponentRef<Linetype>, Linetype) {
    public static Option<LinetypeRef> FromHost(int index)
        => index >= 0
            ? Some<LinetypeRef>(new ComponentRef<Linetype>.ByIndex(index))
            : toSeq(BuiltInLinetype.Items).Find(row => row.Index == index).Map<LinetypeRef>(static row => row);

    public static Option<LinetypeRef> FromName(string name)
        => Conversions.Present(name).Map(value => toSeq(BuiltInLinetype.Items).Find(row => StringComparer.OrdinalIgnoreCase.Equals(row.Name, value))
            .Map<LinetypeRef>(static row => row)
            .IfNone(() => new ComponentRef<Linetype>.ByName(value)));

    public static IO<LinetypeRef> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => Optional(attributes.GetCustomLinetype()))).Map(custom =>
            (custom.Map<LinetypeRef>(static pattern => pattern) || (attributes.LinetypeSource switch {
                ObjectLinetypeSource.LinetypeFromLayer => Some<LinetypeRef>(BuiltInLinetype.ByLayer),
                ObjectLinetypeSource.LinetypeFromParent => Some<LinetypeRef>(BuiltInLinetype.ByParent),
                ObjectLinetypeSource.LinetypeFromObject => FromHost(attributes.LinetypeIndex),
            })).IfNone(static () => BuiltInLinetype.Continuous));

    public IO<int> Resolve(RhinoDoc doc)
        => (this switch {
            BuiltInLinetype pattern => IO.pure(pattern.Index),
            ComponentRef<Linetype>.ByIndex { Index: < 0 } address => IO.fail<int>(Fault.Of(RhinoReason.Missing, address)),
            ComponentRef<Linetype> address => address.Find(doc.Linetypes).Map(static held => held.Index),
            Linetype custom => IO.fail<int>(Fault.Of(RhinoReason.Unsupported, custom.Name)),
        }).OnMainThread;

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return this switch {
            Linetype custom => IO.lift(() => {
                staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                staged.SetCustomLinetype(custom);
            }),
            BuiltInLinetype pattern when pattern == BuiltInLinetype.ByLayer => Listed(ObjectLinetypeSource.LinetypeFromLayer, -1),
            BuiltInLinetype pattern when pattern == BuiltInLinetype.ByParent => Listed(ObjectLinetypeSource.LinetypeFromParent, -1),
            BuiltInLinetype or ComponentRef<Linetype> => Resolve(doc).Bind(index => Listed(ObjectLinetypeSource.LinetypeFromObject, index)),
        };

        IO<Unit> Listed(ObjectLinetypeSource source, int index)
            => IO.lift(() => {
                staged.RemoveCustomLinetype();
                (staged.LinetypeSource, staged.LinetypeIndex) = (source, index);
            });
    }
}
