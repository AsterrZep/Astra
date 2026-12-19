#include "priv.h"

Node *node_new(Arena *a, NodeKind kind, SrcLoc loc) {
    Node *n = arena_new(a, Node);
    n->kind = kind;
    n->loc  = loc;
    return n;
}

void srcloc_print(SrcLoc loc) {
    const char *fn = loc.filename ? loc.filename : "<unknown>";
    size_t n = 0;
    while (n < 256 && fn[n] != '\0') n++;
    fprintf(stderr, "%.*s:%u:%u", (int)n, fn, loc.line, loc.column);
}
