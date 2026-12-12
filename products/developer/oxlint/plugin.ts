import { definePlugin } from '@oxlint/plugins';
import { noAliasedBinding } from '#/rules/bindings/no-aliased-binding';
import { noPackedBinding } from '#/rules/bindings/no-packed-binding';
import { noSingleUseDeclaration } from '#/rules/bindings/no-single-use-declaration';
import { noDedupeByIndexOf } from '#/rules/collections/no-dedupe-by-index-of';
import { noExtremumBySort } from '#/rules/collections/no-extremum-by-sort';
import { noJoinedKey } from '#/rules/collections/no-joined-key';
import { noMapThenGetSomes } from '#/rules/collections/no-map-then-get-somes';
import { noRangeByLastIndex } from '#/rules/collections/no-range-by-last-index';
import { noIfReturnLadder } from '#/rules/control-flow/no-if-return-ladder';
import { noImmediatelyInvokedFunction } from '#/rules/control-flow/no-immediately-invoked-function';
import { noImperative } from '#/rules/control-flow/no-imperative';
import { noLiftedCondition } from '#/rules/control-flow/no-lifted-condition';
import { noLocalArrayMutation } from '#/rules/control-flow/no-local-array-mutation';
import { preferIfStatement } from '#/rules/control-flow/prefer-if-statement';
import { preferUndefinedOr } from '#/rules/control-flow/prefer-undefined-or';
import { noDroppedTracerLogger } from '#/rules/effects/no-dropped-tracer-logger';
import { noFieldInLogMessage } from '#/rules/effects/no-field-in-log-message';
import { noFoldOverRunCollect } from '#/rules/effects/no-fold-over-run-collect';
import { noIgnoredExitCode } from '#/rules/effects/no-ignored-exit-code';
import { noJoinedPath } from '#/rules/effects/no-joined-path';
import { noNestedRun } from '#/rules/effects/no-nested-run';
import { noPipedUninterruptibleFork } from '#/rules/effects/no-piped-uninterruptible-fork';
import { noPromiseInCallback } from '#/rules/effects/no-promise-in-callback';
import { noRunOutsideProgram } from '#/rules/effects/no-run-outside-program';
import { noUntracedTrailingStep } from '#/rules/effects/no-untraced-trailing-step';
import { maxNestedCallbacks } from '#/rules/functions/max-nested-callbacks';
import { maxParams } from '#/rules/functions/max-params';
import { noForwardedMember } from '#/rules/modules/no-forwarded-member';
import { noReexport } from '#/rules/modules/no-reexport';
import { singleExport } from '#/rules/modules/single-export';
import { errorClassName } from '#/rules/schemas/error-class-name';
import { noCatchAllBeforeUnionMember } from '#/rules/schemas/no-catch-all-before-union-member';
import { noFunctionScopedSchema } from '#/rules/schemas/no-function-scoped-schema';
import { preferSchemaOpaque } from '#/rules/schemas/prefer-schema-opaque';
import { noAssertedRowType } from '#/rules/types/no-asserted-row-type';
import { noReadonlyWrapper } from '#/rules/types/no-readonly-wrapper';
import { noUncheckedTypePredicate } from '#/rules/types/no-unchecked-type-predicate';
import { noEvalWorker } from '#/rules/web/no-eval-worker';
import { noRenderIntlAllocation } from '#/rules/web/no-render-intl-allocation';
import { noUndetachedListener } from '#/rules/web/no-undetached-listener';
import { pureUiCallback } from '#/rules/web/pure-ui-callback';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'error-class-name': errorClassName,
        'max-nested-callbacks': maxNestedCallbacks,
        'max-params': maxParams,
        'no-aliased-binding': noAliasedBinding,
        'no-asserted-row-type': noAssertedRowType,
        'no-catch-all-before-union-member': noCatchAllBeforeUnionMember,
        'no-dedupe-by-index-of': noDedupeByIndexOf,
        'no-dropped-tracer-logger': noDroppedTracerLogger,
        'no-eval-worker': noEvalWorker,
        'no-extremum-by-sort': noExtremumBySort,
        'no-field-in-log-message': noFieldInLogMessage,
        'no-fold-over-run-collect': noFoldOverRunCollect,
        'no-forwarded-member': noForwardedMember,
        'no-function-scoped-schema': noFunctionScopedSchema,
        'no-if-return-ladder': noIfReturnLadder,
        'no-ignored-exit-code': noIgnoredExitCode,
        'no-immediately-invoked-function': noImmediatelyInvokedFunction,
        'no-imperative': noImperative,
        'no-joined-key': noJoinedKey,
        'no-joined-path': noJoinedPath,
        'no-lifted-condition': noLiftedCondition,
        'no-local-array-mutation': noLocalArrayMutation,
        'no-map-then-get-somes': noMapThenGetSomes,
        'no-nested-run': noNestedRun,
        'no-packed-binding': noPackedBinding,
        'no-piped-uninterruptible-fork': noPipedUninterruptibleFork,
        'no-promise-in-callback': noPromiseInCallback,
        'no-range-by-last-index': noRangeByLastIndex,
        'no-readonly-wrapper': noReadonlyWrapper,
        'no-reexport': noReexport,
        'no-render-intl-allocation': noRenderIntlAllocation,
        'no-run-outside-program': noRunOutsideProgram,
        'no-single-use-declaration': noSingleUseDeclaration,
        'no-unchecked-type-predicate': noUncheckedTypePredicate,
        'no-undetached-listener': noUndetachedListener,
        'no-untraced-trailing-step': noUntracedTrailingStep,
        'prefer-schema-opaque': preferSchemaOpaque,
        'prefer-if-statement': preferIfStatement,
        'prefer-undefined-or': preferUndefinedOr,
        'pure-ui-callback': pureUiCallback,
        'single-export': singleExport,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
