#!/usr/bin/env node
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeStdio';
import { Layer, Schema, Stream } from 'effect';
import { Rpc, RpcGroup, RpcSerialization, RpcServer } from 'effect/rpc';
import messages from '#/server-messages.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const LONG_NAME = 'C'.repeat(17 * 2 ** 20);
const pushes = [...messages.pushes, { _tag: 'instances', read: 'not a list of instances' }, { _tag: 'installations', installations: [{ name: LONG_NAME, identifier: 'example.canvas', url: 'file:///Applications/Canvas.app/', activationPolicy: 'regular' }], unreadable: [] }];

const Subscription = RpcGroup.make(Rpc.make('subscribe', { success: Schema.Json, stream: true }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(RpcServer.layer(Subscription).pipe(Layer.provide(Subscription.toLayer({ subscribe: () => Stream.concat(Stream.fromIterable(pushes), Stream.never) })), Layer.provide(RpcServer.layerProtocolStdio()), Layer.provide([RpcSerialization.layerNdJsonRpc(), layer]), Layer.launch));
