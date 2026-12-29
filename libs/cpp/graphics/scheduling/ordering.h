#pragma once

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "plan.h"
#endif

#include "data/parameters/parameter.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    scheduling_group_threads = 256,
    scheduling_sum_block = scheduling_group_threads * 4,
    scheduling_sort_block = scheduling_group_threads * 16,
    scheduling_sort_digit_bits = 8U,
    scheduling_sort_digits = 1U << scheduling_sort_digit_bits,
    scheduling_rank_bits = 3
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_list {
    uint32_t capacity MEANING("Most links, one for each element");
} scheduling_list;

typedef struct scheduling_list_rank {
    uint32_t link MEANING("Next row to visit, all bits set at the end of a list");
    uint32_t last MEANING("Last element visited");
    uint32_t lowest MEANING("Lowest element visited, the start of a cycle");
    uint32_t away MEANING("Distance to the end of a list or to its lowest element before the end is reached");

#ifdef __METAL_VERSION__
    static auto from(const uint element, const uint next) -> scheduling_list_rank { return {next, element, element, 0U}; }

    auto start() const -> uint { return link == ~0U ? last : lowest; }
#endif
} scheduling_list_rank;

typedef struct scheduling_index {
    uint32_t capacity MEANING("Most pairs of a bucket and an item");
    uint32_t buckets MEANING("Buckets, numbered from 0. An item given this number belongs to none and follows all others");
} scheduling_index;

typedef struct scheduling_sort {
    uint32_t capacity MEANING("Most pairs of a key and a value");
    uint32_t first PARAMETER(parameter_unit_one, 0U, 31U, "Lowest bit of a key that is compared. Pairs alike from here up keep the order they came in");
    uint32_t last PARAMETER(parameter_unit_one, 1U, 32U, "One past the highest bit compared");
    uint32_t descending;
} scheduling_sort;

typedef struct scheduling_sum {
    uint32_t capacity MEANING("Most counts. The sums hold one more place for the total, rounded up to 16 bytes");
} scheduling_sum;

typedef struct scheduling_sort_round {
    uint32_t shift MEANING("Lowest bit of the digit this round sorts by");
    uint32_t mask MEANING("Bits of the digit, counted from its lowest");
    uint32_t descending;
} scheduling_sort_round;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_index_role : uint32_t {
    scheduling_index_role_count MEANING("How many pairs there are, where the GPU counted them. Without it the capacity holds"),
    scheduling_index_role_pairs,
    scheduling_index_role_starts MEANING("Place of the first pair of each bucket, and one more that ends the last bucket"),
    scheduling_index_role_sorted MEANING("Pairs by bucket, those of one bucket in the order they came")
} scheduling_index_role;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_list_role : uint32_t {
    scheduling_list_role_count MEANING("How many links there are, where the GPU counted them. Without it the capacity holds"),
    scheduling_list_role_links MEANING("Index of the next element for each, all bits set at the end of a list"),
    scheduling_list_role_ranks MEANING("One rank for each element, in the order of the links")
} scheduling_list_role;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_sort_role : uint32_t {
    scheduling_sort_role_count MEANING("How many pairs there are, where the GPU counted them. Without it the capacity holds"),
    scheduling_sort_role_pairs,
    scheduling_sort_role_sorted
} scheduling_sort_role;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_sum_role : uint32_t {
    scheduling_sum_role_count MEANING("How many counts there are, where the GPU counted them. Without it the capacity holds"),
    scheduling_sum_role_values,
    scheduling_sum_role_sums MEANING("Sum of all counts before each, and the total after the last"),
    scheduling_sum_role_places MEANING("Places of the entries that count, in order, where every count is 0 or 1")
} scheduling_sum_role;

static_assert(sizeof(scheduling_list) == 4U && sizeof(scheduling_list_rank) == 16U);
static_assert(sizeof(scheduling_index) == 8U && sizeof(scheduling_sort) == 16U && sizeof(scheduling_sum) == 4U && sizeof(scheduling_sort_round) == 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]] size_t scheduling_index_plan(const scheduling_index* index, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t scheduling_list_plan(const scheduling_list* list, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t scheduling_sort_plan(const scheduling_sort* sort, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t scheduling_sum_plan(const scheduling_sum* sum, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
