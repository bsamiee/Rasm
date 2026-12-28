using System.Collections.Generic;
using System.ComponentModel;
using System.Text.Json;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record ScriptReply(Dictionary<string, JsonElement>? Outputs = null, string? Stdout = null, string? Stderr = null, double? ElapsedMs = null);

[SmartEnum<string>]
public sealed partial class ScriptLanguage {
    public static readonly ScriptLanguage Python3 = new("python3");
    public static readonly ScriptLanguage Python2 = new("python2");
    public static readonly ScriptLanguage CSharp = new("csharp");

    [Description("Plain statements that find each input as a variable and assign each output.")]
    public ComputeCall<ScriptResult> Call(string script, Map<string, object> inputs = default, Seq<string> outputs = default)
        => new(
            new Request("script/evaluate", (version, _) => ComputeJson.Written(new {
                Language = Key,
                Script = script,
                Inputs = inputs.Pairs.ToDictionary(static input => input.Key, static input => input.Value, StringComparer.Ordinal),
                Outputs = outputs.ToArray(),
                DataVersion = version,
            }, version).Map(json => (json, toSeq(inputs.Values).Fold(0, static (release, value) => int.Max(release, ComputeJson.Release(value)))))) {
                Explained = reply => reply.Json.Bind(static json => ComputeJson.Read<Dictionary<string, string?>>(json)).ToOption().Bind(said => said.GetValueOrDefault("error") switch {
                    "ScriptError" => Some<Error>(Fault.Of(RhinoReason.Raised, new ScriptFailure(
                        Conversions.Present(said.GetValueOrDefault("type")), Conversions.Present(said.GetValueOrDefault("message")), Conversions.Present(said.GetValueOrDefault("traceback")),
                        Conversions.Present(said.GetValueOrDefault("stdout")), Conversions.Present(said.GetValueOrDefault("stderr"))))),
                    "ScriptingDisabled" => Some<Error>(Fault.Of(RhinoReason.Unsupported, Key, inner: Conversions.Present(said.GetValueOrDefault("message")).Map(static text => Error.New(text)))),
                    _ => None,
                }),
            },
            static (answer, _) => ComputeJson.Read<ScriptReply>(answer).Map(static held => new ScriptResult(
                toMap((held.Outputs ?? []).Select(static output => (output.Key, output.Value))),
                Conversions.Present(held.Stdout),
                Conversions.Present(held.Stderr),
                Optional(held.ElapsedMs).Map(static span => NodaTime.Duration.FromMilliseconds(span)))));
}

public sealed record ScriptResult(Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(static value => ComputeJson.Read<T>(value));
}

[Description("What a script raised, as the subject of its failure")]
public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);
