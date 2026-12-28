using System.ComponentModel;
using System.Globalization;
using System.Reflection;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Types;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;

namespace Rasm.Grasshopper;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record ObjectDefinition(Guid Id) {
    public Option<Nomen> Nomen { get; init; }
    public Option<Func<IIcon>> Icon { get; init; }
    public Option<Body> Body { get; init; }
    public Seq<Former> Formerly { get; init; }
    public Func<IDocumentObject, Seq<BarItem>> Rows { get; init; } = static _ => [];
    public Func<IDocumentObject, InputPanel, IO<Unit>> Panel { get; init; } = static (_, _) => unitIO;
    public Func<IDocumentObject, IO<Unit>> Attached { get; init; } = static _ => unitIO;

    internal virtual (int Inputs, int Outputs) Sides => (1, 1);

    internal abstract Fin<ObjectFactory> Host<TMarker>() where TMarker : IDefined<ObjectDefinition>;

    private protected ObjectFactory Factory<THost>() where THost : class, IDocumentObject, new()
        => new(this, typeof(THost), static () => new THost());

    internal Nomen Named(Type marker)
        => Nomen.IfNone(() => new Nomen(
            StateShape.Worded(marker.Name),
            marker.GetCustomAttribute<DescriptionAttribute>()?.Description,
            section: marker.Namespace?.Split('.')[^1])) switch {
                { Chapter.Length: > 0 } named => named,
                var named => marker.Assembly.GetCustomAttribute<AssemblyTitleAttribute>() is { Title: var title } ? named.WithChapter(title) : named,
            };

    internal IAttributes Bodied(Func<IAttributes> inner) => Body.Map(body => (IAttributes)new BodyAttributes(inner(), body)).IfNone(inner);

    internal Unit Panelled(IDocumentObject owner, InputPanel panel, Seq<BarItem> rows)
        => ignore(Session.Run(IO.lift(() => (rows + Rows(owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row)))
            .Bind(_ => Panel(owner, panel)) >> EditorExtension.Panelled(owner, panel)));

    internal IIcon Iconed(Type marker, Func<IIcon> fallback)
        => Icon.Match(Some: static create => create(), None: () => ComponentIcons.Conventional(marker.Assembly, marker.Name).IfNone(fallback));

    internal Unit Attach(DocumentObject owner, Func<IO<Unit>>? setup = null)
        => InDocument(owner, () => Attached(owner) >> (setup?.Invoke() ?? unitIO));

    internal static Unit InDocument(IDocumentObject owner, Func<IO<Unit>> open) {
        Attachment<Document> subscription = new(_ => open());
        Unit Changed() => ignore(Session.Run(subscription.Set(owner.Document).Scoped()));
        owner.DocumentChanged += (_, _) => Changed();
        return owner.Document is null ? unit : Changed();
    }
}

public sealed record ObjectFactory(ObjectDefinition Definition, Type Host, Func<IDocumentObject> Create);

public closed record Former {
    public sealed record Identity(Guid Id) : Former;

    public sealed record Grasshopper1(Guid ComponentId) : Former {
        public Func<Gh1MigrationRule, Gh1MigrationRule> Rule { get; init; } = static rule => rule;
    }

    public sealed record Migrator(IMigrateBase Migration) : Former;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ObjectDeclaration<TMarker> where TMarker : IDefined<ObjectDefinition> {
    internal static ObjectDefinition Definition { get; } = TMarker.Definition;

    private static readonly Lazy<Fin<ObjectFactory>> s_factory = new(static () => Try.lift(static () => Definition.Host<TMarker>()).Run());
    internal static Fin<ObjectFactory> Factory() => s_factory.Value;
}

public static class ObjectValue {
    private const string Element = "Value";

    internal static T Read<T>(IDocumentObject owner, GrasshopperIO.Name key, T fallback) where T : notnull
        => owner.CustomValues.Get(key.ToString(), NTuple.Empty) switch {
            var tuple when tuple.Get(Element, StringComparison.Ordinal, out T stored) => stored,
            var tuple when typeof(T).IsEnum && tuple.Get(Element, StringComparison.Ordinal, out int number) => (T)Enum.ToObject(typeof(T), number),
            var tuple when typeof(T).IsEnum && tuple.Get(Element, StringComparison.Ordinal, out string digits)
                && Enum.TryParse(typeof(T), digits, out object? parsed) => (T)parsed,
            _ => fallback,
        };

    public static Preference<T> Of<T>(IDocumentObject owner, GrasshopperIO.Name key, T fallback, Nomen nomen) where T : notnull
        => Preference.Of(IO.lift(() => Read(owner, key, fallback)),
            value => Modify(owner, key, fallback, ("Set", nomen.Name), _ => Fin.Succ(value)),
            Some(DocumentValues.Changed(owner.CustomValues, key.ToString())));

    public static DocumentEdit Storing<T>(IDocumentObject owner, GrasshopperIO.Name key, T value, Guid gesture = default) where T : notnull
        => DocumentEdit.SetCustomValue(owner, key.ToString(), values => values.Set(key.ToString(), Encoded(value)), gesture: gesture);

    internal static IO<Unit> Modify<T>(IDocumentObject owner, GrasshopperIO.Name key, T fallback, VerbNoun name, Func<T, Fin<T>> change, Guid gesture = default) where T : notnull {
        Fin<Seq<T>> Changed() {
            T prior = Read(owner, key, fallback);
            return change(prior).Map(next => Conversions.Same(prior, next) ? [] : Seq(next));
        }

        return IO.lift(() => owner.Document is { } document
            ? document.Edit(name, IO.lift(() => Changed().Map(next => next.Map(value => Storing(owner, key, value, gesture)).Strict()))).Map(unit)
            : IO.lift(() => Changed().Map(next => next.Iter(value => Write(owner, key, value))))).Flatten().OnMainThread;
    }

    internal static Unit Write<T>(IDocumentObject owner, GrasshopperIO.Name key, T value) where T : notnull {
        owner.CustomValues.Set(key.ToString(), Encoded(value));
        return unit;
    }

    private static NTuple Encoded<T>(T value) where T : notnull {
        IPear pear = value switch {
            Enum choice when Convert.ToDecimal(choice, CultureInfo.InvariantCulture) is >= int.MinValue and <= int.MaxValue and var number => Garden.Pear((int)number),
            Enum choice => Garden.Pear(choice.ToString("D")),
            _ => Garden.Pear(value),
        };
        return new((Element, pear));
    }
}
