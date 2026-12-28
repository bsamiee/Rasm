using System.Text.Json;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ScriptCall(ScriptLanguage Language, string Script) {
    public Map<string, object> Inputs { get; init; }

    public Seq<string> Outputs { get; init; }

    public Option<int> DataVersion { get; init; }
}

public sealed record ScriptResult(Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(ComputeJson.Deserialize<T>);
}

public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);
