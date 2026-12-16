using System.Collections.Generic;
using System.Collections.Specialized;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class KeyName {
    internal const char Separator = '\\';

    [MethodShape]
    public static Fin<KeyName> Validated(string value) => TryCreate(value, out KeyName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = value.Length > 0 && !value.Contains(Separator, StringComparison.Ordinal) ? null : Fault.Of(RhinoReason.Unqualified, value);
}

public readonly union TextOwner(
    RhinoDoc, File3dm, RhinoObject, ObjectAttributes, GeometryBase, RhinoViewport, Layer, Group, PageViewGroup, DimensionStyle, HatchPattern, Linetype, Material);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UserText {

    // --- [MAPS]

    public static HashMap<EqStringOrdinalIgnoreCase, string, string> Of(NameValueCollection bag)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(toSeq(bag.AllKeys).Map(key => (key, bag[key])));

    public static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Replacing(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, string> desired)
        => held.Map(static _ => Option<string>.None).Union(desired.Map(static value => Some(value)), static (_, _, value) => value);

    // --- [READS]

    public static IO<Seq<KeyName>> Sections(TextOwner owner)
        => Hosted(owner, IO.lift(() => owner switch {
            RhinoDoc doc => Conversions.Rows(doc.Strings.GetSectionNames()).Traverse(KeyName.Validated).As(),
            File3dm file => Conversions.Rows(file.Strings.GetSectionNames()).Traverse(KeyName.Validated).As(),
            RhinoObject or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                => Fault.Of(RhinoReason.Unsupported, (Owner: owner, Sections: true)),
        }));

    public static IO<HashMap<EqStringOrdinalIgnoreCase, string, string>> Read(TextOwner owner, Option<KeyName> section = default)
        => Hosted(owner, IO.lift(() => Stored(owner, section)));

    // --- [WRITES]

    public static IO<Unit> Write(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section = default)
        => Hosted(owner, Written(owner, edits, section));

    public static Step<T> Staged<T>(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Func<T, TextOwner> owner) where T : class
        => new(target => Written(owner(target), edits, None).Map(_ => target), edits) {
            Holds = Some<Func<T, bool>>(target => Stored(owner(target), None).Exists(held => Changed(held, edits).IsEmpty)),
        };

    private static IO<Unit> Written(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section)
        => IO.lift(() => Stored(owner, section).Map(held => Changed(held, edits))).Bind(changed => owner switch {
            RhinoDoc doc => IO.lift(() => Keyed(changed, section, doc.Strings.SetString, doc.Strings.Delete)),
            File3dm file => IO.lift(() => Keyed(changed, section, file.Strings.SetString, file.Strings.Delete)),
            RhinoObject held => ObjectEdits.Attributes(
                    held.Document, new ObjectTarget.Ids([held.Id]), _ => [Staged<ObjectAttributes>(edits, static attributes => attributes)], Some(ObjectModes.Ignored))
                .Map(static _ => unit),
            RhinoViewport held => when(
                    !changed.IsEmpty,
                    Products.Accepted(() => held.SetUserStrings(changed.Map(static edit => KeyValuePair.Create(edit.Key, edit.Value.ValueUnsafe())), replace: false)))
                .As(),
            ObjectAttributes held => IO.lift(() => Instanced(changed, held.SetUserString)),
            GeometryBase held => IO.lift(() => Instanced(changed, held.SetUserString)),
            Layer held => IO.lift(() => Instanced(changed, held.SetUserString)),
            Group held => IO.lift(() => Instanced(changed, held.SetUserString)),
            PageViewGroup held => IO.lift(() => Instanced(changed, held.SetUserString)),
            DimensionStyle held => IO.lift(() => Instanced(changed, held.SetUserString)),
            HatchPattern held => IO.lift(() => Instanced(changed, held.SetUserString)),
            Linetype held => IO.lift(() => Instanced(changed, held.SetUserString)),
            Material held => IO.lift(() => Instanced(changed, held.SetUserString)),
        });

    // --- [HOSTS]

    private static Fin<HashMap<EqStringOrdinalIgnoreCase, string, string>> Stored(TextOwner owner, Option<KeyName> section)
        => owner switch {
            RhinoDoc doc => section.Match(
                Some: name => Sectioned(doc.Strings.GetEntryNames(name), entry => doc.Strings.GetValue(name, entry)),
                None: () => Unsectioned(doc.Strings.Count, doc.Strings.GetKey, doc.Strings.GetValue)),
            File3dm file => section.Match(
                Some: name => Sectioned(file.Strings.GetEntryNames(name), entry => file.Strings.GetValue(name, entry)),
                None: () => Unsectioned(file.Strings.Count, file.Strings.GetKey, file.Strings.GetValue)),
            RhinoObject held => Bagged(owner, section, held.Attributes.GetUserStrings),
            ObjectAttributes held => Bagged(owner, section, held.GetUserStrings),
            GeometryBase held => Bagged(owner, section, held.GetUserStrings),
            RhinoViewport held => Bagged(owner, section, held.GetUserStrings),
            Layer held => Bagged(owner, section, held.GetUserStrings),
            Group held => Bagged(owner, section, held.GetUserStrings),
            PageViewGroup held => Bagged(owner, section, held.GetUserStrings),
            DimensionStyle held => Bagged(owner, section, held.GetUserStrings),
            HatchPattern held => Bagged(owner, section, held.GetUserStrings),
            Linetype held => Bagged(owner, section, held.GetUserStrings),
            Material held => Bagged(owner, section, held.GetUserStrings),
        };

    private static HashMap<EqStringOrdinalIgnoreCase, string, string> Sectioned(string[]? entries, Func<string, string> value)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(Conversions.Rows(entries).Map(entry => (entry, value(entry))));

    private static HashMap<EqStringOrdinalIgnoreCase, string, string> Unsectioned(int count, Func<int, string> key, Func<int, string> value)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(toSeq(Enumerable.Range(0, count))
            .Map(index => (Key: key(index), Value: value(index)))
            .Filter(static row => !row.Key.Contains(KeyName.Separator, StringComparison.Ordinal)));

    private static Fin<HashMap<EqStringOrdinalIgnoreCase, string, string>> Bagged(TextOwner owner, Option<KeyName> section, Func<NameValueCollection> read)
        => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section)).Map(_ => Of(read()));

    private static Seq<(string Key, Option<string> Value)> Changed(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => toSeq<(string Key, Option<string> Value)>(edits).Filter(edit => held.Find(edit.Key) != edit.Value.Bind(Conversions.Present)).Strict();

    private static Unit Keyed(Seq<(string Key, Option<string> Value)> changed, Option<KeyName> section, Func<string, string, string> set, Action<string> delete)
        => changed
            .Map(edit => (Key: section.Map(name => $"{name}{KeyName.Separator}{edit.Key}").IfNone(edit.Key), edit.Value))
            .Iter(edit => ignore(edit.Value.Match(Some: value => ignore(set(edit.Key, value)), None: () => fun(delete)(edit.Key))));

    private static Fin<Unit> Instanced(Seq<(string Key, Option<string> Value)> changed, Func<string, string?, bool> set)
        => Products.Each(changed, (edit, index) => Fault.Unless(set(edit.Key, edit.Value.ValueUnsafe()), RhinoReason.Declined, edit.Key, index)).Map(static _ => unit);

    private static IO<T> Hosted<T>(TextOwner owner, IO<T> work) => owner is File3dm ? work : work.OnMainThread;
}
