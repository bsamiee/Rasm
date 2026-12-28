using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;

namespace Darkroom.Lighting;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class SceneLightRows {
    private static readonly Seq<(string Command, LightStyle Style)> s_commands = [
        ("PointLight", LightStyle.WorldPoint), ("Spotlight", LightStyle.WorldSpot), ("RectangularLight", LightStyle.WorldRectangular),
        ("LinearLight", LightStyle.WorldLinear), ("DirectionalLight", LightStyle.WorldDirectional),
    ];

    private static readonly Field<Workspace, Option<Key>> s_focused = new(
        Property.Of(static (Workspace workspace) => workspace.View.SceneLight,
                static (workspace, light) => workspace with { View = SceneLighting.Focusing(workspace.View, light) })
            .Mapped(static id => id.Map(PanelInterface.KeyOf), static key => key.Traverse(PanelInterface.IdOf).As()));

    private static readonly Seq<Row<LightState>> s_fields = [
        Row.Of(LightProperties.Name), Row.Of(LightProperties.Solo), Row.Of(LightProperties.Color), Row.Of(LightProperties.Temperature),
        Row.Of(LightProperties.ShadowIntensity), Stated(LightProperties.Power),
        Row.Of(LightProperties.Falloff) with { Shown = static light => light.Spec.Shape.Fades },
        Stated(LightProperties.BeamAngle), Stated(LightProperties.HotSpot), Stated(LightProperties.SpotExponent),
        Stated(LightProperties.Radius), Stated(LightProperties.Length), Stated(LightProperties.Width),
    ];

    internal static Group<Workspace> Lights { get; } = new(
        Row.Each(Property.Of(static (Workspace workspace) => workspace.SceneLights, SceneLighting.Edited))
            .Styled(arrangement: new Arrangement.List { ExpandSelection = true }) with {
            Ordered = false,
            Identity = Some<Func<LightState, Key>>(static light => PanelInterface.KeyOf(light.Id)),
            Selected = s_focused,
            Added = Row.Run<Workspace>(Word("Add"), static workspace => SceneLighting.Editable(workspace).Map(_ => FinishingPanel.Interface.Ask(workspace.Document,
                PanelLayout.Choices("SceneLight.Add", s_commands[0], s_commands, static kind => new Item<(string Command, LightStyle Style)>(Word(kind.Style.ToString()))),
                kind => SceneLighting.Add(workspace, kind.Command)))),
            Face = Face,
        },
        Note("Empty", static workspace => workspace.SceneLights.IsEmpty),
        Note("ModelOnly", static workspace => !SceneLighting.InModel(workspace.Document)),
        Row.Run<Workspace>(Word("RenderedPreview"), static workspace => SceneLighting.Preview(workspace)) with {
            Shown = static workspace => SceneLighting.CanEdit(workspace) && SceneLighting.Focused(workspace).IsSome && !SceneLighting.ShowsLighting(workspace.Document),
        }) {
        Name = Word("Title"),
        Actions = [Row.Run<Workspace>(Word("Pick"), static workspace => SceneLighting.Find(workspace)) with {
            Shown = static workspace => SceneLighting.CanEdit(workspace) && workspace.SceneLights.Exists(static light => light.Editable),
        }],
    };

    private static Item<LightState> Face(Workspace workspace, LightState light) {
        string kind = Word(light.Spec.Shape.Style.ToString());
        return new(light.Spec.Name.IfNone(kind)) {
            Note = Some(light.Editable ? kind : Word("ReadOnly")),
            On = Some(Row.Of(LightProperties.Enabled)),
            Value = Some<Field<LightState>>(Row.Of(LightProperties.Intensity)),
            Body = light.Editable ? [new Group<LightState>(s_fields) {
                Actions = [
                    Row.Run<LightState>(Word("Move"), held => SceneLighting.Move(workspace, held)) with { Shown = static held => held.Spec.Shape.Center.IsSome },
                    Row.Run<LightState>(Word("Aim"), held => SceneLighting.Aim(workspace, held)) with { Shown = static held => held.Spec.Shape.Aim.IsSome },
                    Row.Run<LightState>(Word("Duplicate"), held => SceneLighting.Duplicate(workspace, held)) with { Shown = static held => held.Spec.Shape.Center.IsSome },
                ],
            }] : [],
        };
    }

    private static Field<LightState, T> Stated<T>(Property<LightState, T> property) where T : notnull
        => Row.Of(property) with { Shown = light => property.Read(light).IsSome };

    private static Display<Workspace> Note(string key, Func<Workspace, bool> shown)
        => Row.Show<Workspace>(key, _ => new View.Text(Word(key)) { Role = TypeRole.Note }) with { Shown = shown };

    private static string Word(string key) => SceneLighting.Word(LocalText.Culture, key);
}
