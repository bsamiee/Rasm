import type { OtelTracer } from '@effect/opentelemetry';
import type { runMain } from '@effect/platform-node/NodeRuntime';
import type { OpenTui } from '@effect/ui-opentui';
import type { Array, Cache, Console, Context, Data, Duration, Effect, Exit, Function, HashMap, HashSet, Iterable, Layer, Logger, ManagedRuntime, Match, MutableHashMap, MutableHashSet, Option, Queue, Result, Schedule, Schema, Stream, Struct, UndefinedOr } from 'effect';
import type { HttpClient } from 'effect/http';
import type { OtlpTracer } from 'effect/observability';
import type { ChildProcessSpawner } from 'effect/process';
import type { SqlClient, SqlConnection, SqlSchema, Statement } from 'effect/sql';
import type { Component, Mount } from 'effect/ui';
import type { Html, HtmlKeyboard } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

type Modules = {
    readonly Array: typeof Array;
    readonly BrowserRuntime: { readonly runMain: typeof runMain };
    readonly BunRuntime: { readonly runMain: typeof runMain };
    readonly Cache: typeof Cache;
    readonly ChildProcessSpawner: typeof ChildProcessSpawner;
    readonly Component: typeof Component;
    readonly Console: typeof Console;
    readonly Context: typeof Context;
    readonly Data: typeof Data;
    readonly Duration: typeof Duration;
    readonly Effect: typeof Effect & { readonly Effect: Effect.Effect<never> };
    readonly Exit: typeof Exit;
    readonly Function: typeof Function;
    readonly HashMap: typeof HashMap;
    readonly HashSet: typeof HashSet;
    readonly Html: typeof Html;
    readonly HtmlKeyboard: typeof HtmlKeyboard;
    readonly HttpClient: typeof HttpClient;
    readonly Iterable: typeof Iterable;
    readonly Layer: typeof Layer & { readonly Layer: Layer.Layer<never> };
    readonly Logger: typeof Logger;
    readonly ManagedRuntime: typeof ManagedRuntime;
    readonly Match: typeof Match;
    readonly Mount: typeof Mount;
    readonly MutableHashMap: typeof MutableHashMap;
    readonly MutableHashSet: typeof MutableHashSet;
    readonly NodeRuntime: { readonly runMain: typeof runMain };
    readonly OpenTui: typeof OpenTui;
    readonly Option: typeof Option;
    readonly OtelTracer: typeof OtelTracer;
    readonly OtlpTracer: typeof OtlpTracer;
    readonly Queue: typeof Queue;
    readonly Result: typeof Result;
    readonly Schedule: typeof Schedule;
    readonly Schema: typeof Schema;
    readonly SqlClient: typeof SqlClient & { readonly Base: SqlClient.Base };
    readonly SqlConnection: typeof SqlConnection & { readonly Row: SqlConnection.Row };
    readonly SqlSchema: typeof SqlSchema;
    readonly Statement: typeof Statement & { readonly Constructor: Statement.Constructor };
    readonly Stream: typeof Stream;
    readonly Struct: typeof Struct;
    readonly UndefinedOr: typeof UndefinedOr;
};
type Selector = { readonly [M in keyof Modules]?: readonly (keyof Modules[M])[] | RegExp };

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Selector };
