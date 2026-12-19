/* type_alias — TypeAlias  [IN ASTRA-0]
 * ============================================================
 * `TypeAlias ::= "type" Identifier "=" Type`
 * ============================================================ */

#include "constructs/construct.h"

static const char *const deps[] = { "type_annotation", NULL };

const ConstructSpec construct_type_alias = {
    .name      = "type_alias",
    .role      = CONSTRUCT_LEAD,
    .keyword   = "type",
    .token     = TOKEN_TYPE,
    .node_kind = NODE_TYPE_ALIAS,
    .position  = CONSTRUCT_ITEM,
    .phases    = 0,
    .in_astra0 = true,
    .deps      = deps,
    .grammar   = "TypeAlias ::= \"type\" Identifier \"=\" Type",
    .research  = "research/001 §12.1 (type aliases)",
    .note      = "In Astra-0: non-generic named type alias; erased at type check time "
                  "(the emitter skips NODE_TYPE_ALIAS). Generic aliases and `pub type` "
                  "stay out until the module-export layer needs them.",
    .parse = NULL, .check = NULL, .emit = NULL,
};
