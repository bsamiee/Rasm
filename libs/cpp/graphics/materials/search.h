#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/imaging/analysis/appearance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "library.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE material_search material_search;

typedef struct REFERENCE SENDABLE material_matches material_matches;

// --- [INPUTS]

typedef struct material_search_entry {
    const char* name MEANING("What a person calls it");
    const char* _Nonnull const* _Nullable terms MEANING("Other words it is found by, as tags, a note or the name of its folder");
    size_t term_count;
    const char* _Nullable text MEANING("Its design as design_read takes it, null for a material that has a name alone");
} material_search_entry;

typedef struct material_likeness {
    imaging_appearance_measurement picture MEANING("Picture or colors to look like");
    imaging_appearance_comparison comparison MEANING("What tells two pictures apart");
    float color PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Weight of the colors") USUAL(0.0F, 4.0F);
    float texture PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Weight of the patterns, which colors stated without a picture leave out") USUAL(0.0F, 4.0F);
} material_likeness;

// --- [ANSWERS]

typedef enum __attribute__((enum_extensibility(closed))) material_answer_kind : uint32_t {
    material_answer_kind_none MEANING("Nothing in the match holds the word"),
    material_answer_kind_name MEANING("Title, synonym or term of the match"),
    material_answer_kind_look MEANING("Preset a part of it stands on, as a bond, or the name of an entry"),
    material_answer_kind_layer MEANING("Wear or finish laid over it to answer the word, as rain on slate"),
    material_answer_kind_control MEANING("Title of a control or part it has"),
    material_answer_kind_source MEANING("Where its values come from"),
    material_answer_kind_meaning MEANING("Sentence that explains a control")
} material_answer_kind;

typedef struct material_answer {
    const char* text MEANING("What answered, as a person reads it, empty for none");
    const char* place MEANING("Where it stands in the design of the match, as formed[0].pointing.mortar or weathered[0], empty for the match as a whole");
    float closeness MEANING("1 for the word itself, less for a longer word, another ending or a slip of the keyboard");
    float worth MEANING("Closeness, less for a text that says more than the words, and by kind of text from a name down to a sentence");
    material_answer_kind kind;
    uint32_t reserved;
} material_answer;

typedef struct material_search_match {
    const char* title MEANING("What a person reads");
    const char* _Nullable text MEANING("Design as design_read takes it, with every layer that answers a word. Null for an entry without one");
    const char* _Nullable record MEANING("Stage or chain it stands on, null for an entry");
    const char* _Nullable preset MEANING("Look of that stage, null for a chain or an entry");
    const char* _Nullable source;
    const material_answer* _Nullable answers MEANING("One for each word, in their order");
    size_t entry MEANING("Entry of the caller, counted from 1, 0 for a look of the library");
    float width MEANING("Meters a picture spans to show it, 0 where nothing states it");
    float score MEANING("Mean worth of its answers, each by the weight of its word. 1 where every word names it and it looks as asked for");
    float distance MEANING("How far its look lies from the one asked for, 0 for the same and 1 for two unrelated materials, below 0 where nobody compared them");
    uint32_t reserved;
} material_search_match;

typedef struct material_word {
    const char* text MEANING("The word as it is compared, without case, marks, hyphens and apostrophes");
    double weight MEANING("How far it narrows the looks: the logarithm of 1 and all of them over those that answer it. 0 for a word that only joins others, as of or with");
} material_word;

typedef struct material_search_match_list {
    const material_search_match* _Nullable matches MEANING("Best first. Of one score, bodies stand before what is laid over them, one for the finish or wear it usually carries too, then finished "
                                                           "things before a bare stage, then entries of the caller before the listing");
    size_t count;
    const material_word* _Nullable words MEANING("One for each run of the text between white space. A word nothing answers stays out of every score");
    size_t word_count;
} material_search_match_list;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_SEARCH_OPERATIONS(OPERATION) \
    OPERATION(search_create, \
        material_status, \
        (const material_library* library, \
            const material_search_entry* _Nullable entries MEANING("Materials found beside those of the library, as a person's own. Copied"), \
            size_t count, \
            material_search* _Nullable* _Nonnull search, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Gathers the words of every look, chain and entry once, for any number of queries from any thread. It retains the library")) \
    OPERATION(search_find, \
        material_status, \
        (const material_search* search, \
            const char* text, \
            size_t size, \
            float least MEANING("Share of the best score a match keeps its place at, 0 for every look that answers a word"), \
            material_matches* _Nullable* _Nonnull matches, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Ranks what answers the words of a text. A text without words gives every look and entry in order. The matches outlive the search")) \
    OPERATION(matches_rank, \
        material_status, \
        (const material_matches* matches, \
            const imaging_appearance_measurement* _Nullable const* _Nonnull looks MEANING("Look of each match in their order, null for one nobody measured"), \
            const material_likeness* likeness, \
            float least MEANING("As search_find takes it"), \
            material_matches* _Nullable* _Nonnull ranked, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Ranks matches by how alike they look to a picture, which weighs as much as a word that names a single material, beside the words they answer")) \
    OPERATION(matches_read, material_search_match_list, (const material_matches* matches), MEANING("Reads the list without copying it. It lives as long as the matches")) \
    OPERATION(matches_destroy, void, (material_matches* _Nullable matches)) \
    OPERATION(search_destroy, void, (material_search* _Nullable search)) \
    OPERATION(appearance_measure, \
        material_status, \
        (const packed_float4* pixels MEANING("Rows from the top, a color in linear Rec.709 and then how far the pixel counts, 0 for one to leave out"), \
            uint32_t columns, \
            uint32_t rows, \
            float width MEANING("Real width of the picture in meters, 0 when unknown"), \
            imaging_appearance_measurement* measured, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Measures how a picture looks, as the looks of a library are measured. It reads patterns from 4 to 128 pixels across, so a photograph is averaged down to a few hundred pixels " \
                "first")) \
    OPERATION(appearance_compare, \
        imaging_appearance_difference, \
        (const imaging_appearance_measurement* first, const imaging_appearance_measurement* second, imaging_appearance_comparison comparison), \
        MEANING("Tells how far the colors and the patterns of two pictures are apart, and the light, size and turn between them"))

MATERIAL_SEARCH_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
