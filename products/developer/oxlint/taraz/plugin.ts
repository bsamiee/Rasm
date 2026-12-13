import type { Plugin } from '@oxlint/plugins';
import { manifest } from '#/manifest';
import { noAliasedBinding } from '#/rules/bindings/no-aliased-binding';
import { noDuplicateBody } from '#/rules/bindings/no-duplicate-body';
import { noFunctionScopedConstant } from '#/rules/bindings/no-function-scoped-constant';
import { noPackedBinding } from '#/rules/bindings/no-packed-binding';
import { noSingleUseDeclaration } from '#/rules/bindings/no-single-use-declaration';
import { noDedupeByIndexOf } from '#/rules/collections/no-dedupe-by-index-of';
import { noGrowingArrayInReduce } from '#/rules/collections/no-growing-array-in-reduce';
import { noJoinedKey } from '#/rules/collections/no-joined-key';
import { noRangeByLastIndex } from '#/rules/collections/no-range-by-last-index';
import { noTwoPassArray } from '#/rules/collections/no-two-pass-array';
import { deMorgan } from '#/rules/control-flow/de-morgan';
import { noDiscardedBranch } from '#/rules/control-flow/no-discarded-branch';
import { noEmptyObjectSpread } from '#/rules/control-flow/no-empty-object-spread';
import { noGuardedUnwrap } from '#/rules/control-flow/no-guarded-unwrap';
import { noImmediatelyInvokedFunction } from '#/rules/control-flow/no-immediately-invoked-function';
import { noImperative } from '#/rules/control-flow/no-imperative';
import { noLiftedCondition } from '#/rules/control-flow/no-lifted-condition';
import { noLocalArrayMutation } from '#/rules/control-flow/no-local-array-mutation';
import { preferUndefinedOr } from '#/rules/control-flow/prefer-undefined-or';
import { noDroppedTracerLogger } from '#/rules/effects/no-dropped-tracer-logger';
import { noEagerAcquire } from '#/rules/effects/no-eager-acquire';
import { noErrorAliasInFailure } from '#/rules/effects/no-error-alias-in-failure';
import { noFieldInLogMessage } from '#/rules/effects/no-field-in-log-message';
import { noFoldOverRunCollect } from '#/rules/effects/no-fold-over-run-collect';
import { noIgnoredExitCode } from '#/rules/effects/no-ignored-exit-code';
import { noImmediatelyClosedFork } from '#/rules/effects/no-immediately-closed-fork';
import { noIneffectiveRetryLimit } from '#/rules/effects/no-ineffective-retry-limit';
import { noJoinedPath } from '#/rules/effects/no-joined-path';
import { noNestedRun } from '#/rules/effects/no-nested-run';
import { noPipedUninterruptibleFork } from '#/rules/effects/no-piped-uninterruptible-fork';
import { noProjectionGenerator } from '#/rules/effects/no-projection-generator';
import { noPromiseInCallback } from '#/rules/effects/no-promise-in-callback';
import { noRunOutsideProgram } from '#/rules/effects/no-run-outside-program';
import { noSingleReadCache } from '#/rules/effects/no-single-read-cache';
import { noTaggedEnumCopy } from '#/rules/effects/no-tagged-enum-copy';
import { noUntracedTrailingStep } from '#/rules/effects/no-untraced-trailing-step';
import { preferEffectFn } from '#/rules/effects/prefer-effect-fn';
import { preferEffectMatch } from '#/rules/effects/prefer-effect-match';
import { preferServiceLayer } from '#/rules/effects/prefer-service-layer';
import { preferTaggedHandler } from '#/rules/effects/prefer-tagged-handler';
import { preferTaggedUnion } from '#/rules/effects/prefer-tagged-union';
import { requireAbortSignal } from '#/rules/effects/require-abort-signal';
import { noForwardedMember } from '#/rules/modules/no-forwarded-member';
import { noReexport } from '#/rules/modules/no-reexport';
import { singleExport } from '#/rules/modules/single-export';
import { errorClassName } from '#/rules/schemas/error-class-name';
import { noCatchAllBeforeUnionMember } from '#/rules/schemas/no-catch-all-before-union-member';
import { noRedundantSchemaType } from '#/rules/schemas/no-redundant-schema-type';
import { preferSchemaTag } from '#/rules/schemas/prefer-schema-tag';
import { noAssertedRowType } from '#/rules/types/no-asserted-row-type';
import { noChainedAssertion } from '#/rules/types/no-chained-assertion';
import { noErasedLiteral } from '#/rules/types/no-erased-literal';
import { noReadonlyWrapper } from '#/rules/types/no-readonly-wrapper';
import { noUncheckedTypePredicate } from '#/rules/types/no-unchecked-type-predicate';
import { noEvalWorker } from '#/rules/web/no-eval-worker';
import { noRenderIntlAllocation } from '#/rules/web/no-render-intl-allocation';
import { noUndetachedListener } from '#/rules/web/no-undetached-listener';
import { pureUiCallback } from '#/rules/web/pure-ui-callback';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = {
    meta: { name: manifest.namespace },
    rules: Object.fromEntries([
        noAliasedBinding,
        noDuplicateBody,
        noFunctionScopedConstant,
        noPackedBinding,
        noSingleUseDeclaration,
        noDedupeByIndexOf,
        noGrowingArrayInReduce,
        noJoinedKey,
        noRangeByLastIndex,
        noTwoPassArray,
        noDiscardedBranch,
        noEmptyObjectSpread,
        noGuardedUnwrap,
        noImmediatelyInvokedFunction,
        noImperative,
        noLiftedCondition,
        noLocalArrayMutation,
        deMorgan('&&'),
        deMorgan('||'),
        preferUndefinedOr,
        noDroppedTracerLogger,
        noEagerAcquire,
        noErrorAliasInFailure,
        noFieldInLogMessage,
        noFoldOverRunCollect,
        noIgnoredExitCode,
        noImmediatelyClosedFork,
        noIneffectiveRetryLimit,
        noJoinedPath,
        noNestedRun,
        noPipedUninterruptibleFork,
        noPromiseInCallback,
        noProjectionGenerator,
        noRunOutsideProgram,
        noSingleReadCache,
        noTaggedEnumCopy,
        noUntracedTrailingStep,
        preferEffectFn,
        preferEffectMatch,
        preferServiceLayer,
        preferTaggedHandler,
        preferTaggedUnion,
        requireAbortSignal,
        noForwardedMember,
        noReexport,
        singleExport,
        errorClassName,
        noCatchAllBeforeUnionMember,
        noRedundantSchemaType,
        preferSchemaTag,
        noAssertedRowType,
        noChainedAssertion,
        noErasedLiteral,
        noReadonlyWrapper,
        noUncheckedTypePredicate,
        noEvalWorker,
        noRenderIntlAllocation,
        noUndetachedListener,
        pureUiCallback,
    ]),
} satisfies Plugin;

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
