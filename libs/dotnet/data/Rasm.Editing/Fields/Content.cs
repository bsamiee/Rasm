using Rasm.Editing.Values;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Progress {
    public sealed record Waiting : Progress;

    public sealed record Running(Option<(long Done, long Total)> Work) : Progress {
        public Option<Fraction> Share
            => Work.Bind(static work => work.Total switch {
                > 0L => Fraction.Validated((float)((double)work.Done / work.Total)).ToOption(),
                _ => None,
            });
    }

    public sealed record Done : Progress;

    public sealed record Failed(Error Reason) : Progress;
}

public closed record Content<T> where T : notnull {
    public sealed record Pending : Content<T> {
        public Option<T> Prior { get; init; }
        public Option<Progress> Work { get; init; }
    }

    public sealed record Ready(T Value) : Content<T>;

    public sealed record Empty(string Reason) : Content<T>;

    public sealed record Failed(Error Error) : Content<T>;

    public Option<T> Current
        => this switch {
            Pending pending => pending.Prior,
            Ready ready => ready.Value,
            Empty or Failed => None,
        };

    public Option<string> Message
        => this switch {
            Pending or Ready => None,
            Empty empty => empty.Reason,
            Failed { Error: { IsExpected: true } error } => error.Message,
            Failed => None,
        };

    public Content<T> Requested(Option<Progress> work) => new Pending { Prior = Current, Work = work };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Content {
    public static Content<T> Arrived<T>(Fin<T> arrival) where T : notnull
        => arrival.Match<Content<T>>(Succ: static value => new Content<T>.Ready(value), Fail: static error => new Content<T>.Failed(error));
}
