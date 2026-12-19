#include "priv.h"

typedef struct {
    const char *text;
    TokenKind   kind;
} Keyword;

static const Keyword keywords[] = {
    {"and",      TOKEN_AND},
    {"break",    TOKEN_BREAK},
    {"comptime", TOKEN_COMPTIME},
    {"const",    TOKEN_CONST},
    {"continue", TOKEN_CONTINUE},
    {"else",     TOKEN_ELSE},
    {"enum",     TOKEN_ENUM},
    {"err",      TOKEN_ERR},
    {"false",    TOKEN_FALSE},
    {"fn",       TOKEN_FN},
    {"for",      TOKEN_FOR},
    {"if",       TOKEN_IF},
    {"impl",     TOKEN_IMPL},
    {"in",       TOKEN_IN},
    {"let",      TOKEN_LET},
    {"match",    TOKEN_MATCH},
    {"mod",      TOKEN_MOD},
    {"mut",      TOKEN_MUT},
    {"none",     TOKEN_NONE},
    {"not",      TOKEN_NOT},
    {"ok",       TOKEN_OK},
    {"option",   TOKEN_OPTION},
    {"or",       TOKEN_OR},
    {"pub",      TOKEN_PUB},
    {"as",       TOKEN_AS},
    {"from",     TOKEN_FROM},
    {"import",   TOKEN_IMPORT},
    {"return",   TOKEN_RETURN},
    {"result",   TOKEN_RESULT},
    {"some",     TOKEN_SOME},
    {"struct",   TOKEN_STRUCT},
    {"trait",    TOKEN_TRAIT},
    {"type",     TOKEN_TYPE},
    {"true",     TOKEN_TRUE},
    {"use",      TOKEN_USE},
    {"var",      TOKEN_VAR},
    {"while",    TOKEN_WHILE},
};

static const size_t keyword_count = sizeof(keywords) / sizeof(keywords[0]);

static TokenKind check_keyword(const char *text, size_t len) {
    for (size_t i = 0; i < keyword_count; i++) {
        if (strlen(keywords[i].text) == len &&
            memcmp(keywords[i].text, text, len) == 0) {
            return keywords[i].kind;
        }
    }
    return TOKEN_IDENT;
}

/* Exposed so the construct registry can prove that every construct's
 * declared keyword is really lexed to the token it claims
 * (see src/constructs/construct.c). */
TokenKind lexer_keyword_token(const char *text, size_t len) {
    return check_keyword(text, len);
}

static Token make_token(Lexer *l, TokenKind kind, uint32_t line, uint32_t col,
                        uint32_t offset, const char *text, size_t len) {
    Token t = {0};
    t.kind = kind;
    t.text = string_intern(l->strings, text, len);
    t.loc  = srcloc_make(l->filename, line, col, offset);
    return t;
}

static Token make_error(Lexer *l, const char *msg, uint32_t line, uint32_t col,
                        uint32_t offset) {
    Token t = {0};
    t.kind = TOKEN_ERROR;
    t.text = string_intern_cstr(l->strings, msg);
    t.loc  = srcloc_make(l->filename, line, col, offset);
    return t;
}

static char peek_char(Lexer *l) {
    if (l->pos >= l->source_len) return '\0';
    return l->source[l->pos];
}

static char peek_char_next(Lexer *l) {
    if (l->pos + 1 >= l->source_len) return '\0';
    return l->source[l->pos + 1];
}

static char advance(Lexer *l) {
    if (l->pos >= l->source_len) return '\0';
    char c = l->source[l->pos];
    l->pos++;
    if (c == '\n') {
        l->line++;
        l->column = 1;
    } else {
        l->column++;
    }
    return c;
}

static void skip_whitespace(Lexer *l) {
    for (;;) {
        if (l->pos >= l->source_len) break;
        char c = peek_char(l);
        if (c == ' ' || c == '\t' || c == '\r') {
            advance(l);
        } else if (c == '/' && peek_char_next(l) == '/') {
            advance(l);
            advance(l);
            while (l->pos < l->source_len && peek_char(l) != '\n')
                advance(l);
        } else if (c == '/' && peek_char_next(l) == '*') {
            advance(l);
            advance(l);
            int depth = 1;
            while (l->pos < l->source_len && depth > 0) {
                if (peek_char(l) == '/' && peek_char_next(l) == '*') {
                    advance(l);
                    advance(l);
                    depth++;
                } else if (peek_char(l) == '*' && peek_char_next(l) == '/') {
                    advance(l);
                    advance(l);
                    depth--;
                } else {
                    advance(l);
                }
            }
        } else {
            break;
        }
    }
}

static Token read_string(Lexer *l, uint32_t start_line, uint32_t start_col,
                         uint32_t start_offset) {
    advance(l);

    size_t buf_cap = 64;
    size_t buf_len = 0;
    char *buf = arena_alloc(l->arena, buf_cap, _Alignof(char));
    if (!buf) return make_error(l, "out of memory", start_line, start_col, start_offset);

    for (;;) {
        if (l->pos >= l->source_len)
            return make_error(l, "unterminated string literal", start_line, start_col, start_offset);

        char c = peek_char(l);
        if (c == '"') {
            advance(l);
            return make_token(l, TOKEN_STRING_LIT, start_line, start_col,
                              start_offset, buf, buf_len);
        }
        if (c == '\n')
            return make_error(l, "unterminated string literal", start_line, start_col, start_offset);

        advance(l);

        if (c == '\\') {
            if (l->pos >= l->source_len)
                return make_error(l, "unterminated escape sequence", start_line, start_col, start_offset);
            char esc = advance(l);
            char resolved;
            switch (esc) {
            case 'n':  resolved = '\n'; break;
            case 't':  resolved = '\t'; break;
            case 'r':  resolved = '\r'; break;
            case '\\': resolved = '\\'; break;
            case '"':  resolved = '"';  break;
            case '0':  resolved = '\0'; break;
            default:
                return make_error(l, "invalid escape sequence", start_line, start_col, start_offset);
            }
            if (buf_len >= buf_cap) {
                size_t new_cap = buf_cap * 2;
                char *new_buf = arena_alloc(l->arena, new_cap, _Alignof(char));
                if (!new_buf) return make_error(l, "out of memory", start_line, start_col, start_offset);
                memcpy(new_buf, buf, buf_len);
                buf = new_buf;
                buf_cap = new_cap;
            }
            buf[buf_len++] = resolved;
        } else {
            if (buf_len >= buf_cap) {
                size_t new_cap = buf_cap * 2;
                char *new_buf = arena_alloc(l->arena, new_cap, _Alignof(char));
                if (!new_buf) return make_error(l, "out of memory", start_line, start_col, start_offset);
                memcpy(new_buf, buf, buf_len);
                buf = new_buf;
                buf_cap = new_cap;
            }
            buf[buf_len++] = c;
        }
    }
}

/* Fold one digit into an integer literal, refusing to overflow.
 *
 * All four literal forms (decimal, hex, binary, octal) accumulated into an
 * int64_t unchecked, so a literal the language cannot represent silently turned
 * into a different number: `9223372036854775808` printed as -9223372036854775808
 * and `99999999999999999999999999` as garbage. The shifting forms were also
 * signed-overflow undefined behaviour, not merely wrong.
 *
 * Returns false when the result would exceed INT64_MAX, so the caller can report
 * it while the literal's text and position are still at hand. INT64_MAX (rather
 * than UINT64_MAX) is the honest bound: the runtime models every integer as a
 * signed 64-bit value, so a larger u64 literal could not be represented either.
 * See PHASE1_PROGRESS.md §6 (S15). */
static bool accumulate_digit(int64_t *val, int64_t digit, int base) {
    int64_t v = *val;
    if (v > (INT64_MAX - digit) / base) return false;
    *val = v * base + digit;
    return true;
}

static Token read_number(Lexer *l, uint32_t start_line, uint32_t start_col,
                         uint32_t start_offset) {
    const char *start = l->source + l->pos;

    if (peek_char(l) == '0' && l->pos + 1 < l->source_len) {
        char next = peek_char_next(l);
        if (next == 'x' || next == 'X') {
            advance(l);
            advance(l);
            while (l->pos < l->source_len) {
                char c = peek_char(l);
                if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                    (c >= 'A' && c <= 'F') || c == '_')
                    advance(l);
                else break;
            }
            size_t len = l->pos - (size_t)(start - l->source);
            char *text = arena_strdup(l->arena, start, len);
            int64_t val = 0;
            size_t digits = 0;
            for (size_t i = 2; i < len; i++) {
                char c = text[i];
                if (c == '_') continue;
                digits++;
                int64_t digit = (c >= '0' && c <= '9') ? (c - '0')
                              : (c >= 'a' && c <= 'f') ? (c - 'a' + 10)
                                                       : (c - 'A' + 10);
                if (!accumulate_digit(&val, digit, 16))
                    return make_error(l, "integer literal is out of range for i64",
                                      start_line, start_col, start_offset);
            }
            /* `0x` with no digits used to fold to 0 silently; zig rejects
             * the literal with this message (audit §2.8). */
            if (digits == 0)
                return make_error(l, "integer literal is out of range for i64",
                                  start_line, start_col, start_offset);
            Token t = make_token(l, TOKEN_INT_LIT, start_line, start_col,
                                 start_offset, text, len);
            t.literal.int_val = val;
            return t;
        }
        if (next == 'b' || next == 'B') {
            advance(l);
            advance(l);
            while (l->pos < l->source_len) {
                char c = peek_char(l);
                if (c == '0' || c == '1' || c == '_') advance(l);
                else break;
            }
            size_t len = l->pos - (size_t)(start - l->source);
            char *text = arena_strdup(l->arena, start, len);
            int64_t val = 0;
            size_t digits = 0;
            for (size_t i = 2; i < len; i++) {
                char c = text[i];
                if (c == '_') continue;
                digits++;
                if (!accumulate_digit(&val, c - '0', 2))
                    return make_error(l, "integer literal is out of range for i64",
                                      start_line, start_col, start_offset);
            }
            /* `0b` with no digits used to fold to 0 silently (audit §2.8). */
            if (digits == 0)
                return make_error(l, "integer literal is out of range for i64",
                                  start_line, start_col, start_offset);
            Token t = make_token(l, TOKEN_INT_LIT, start_line, start_col,
                                 start_offset, text, len);
            t.literal.int_val = val;
            return t;
        }
        if (next == 'o' || next == 'O') {
            advance(l);
            advance(l);
            while (l->pos < l->source_len) {
                char c = peek_char(l);
                if ((c >= '0' && c <= '7') || c == '_') advance(l);
                else break;
            }
            size_t len = l->pos - (size_t)(start - l->source);
            char *text = arena_strdup(l->arena, start, len);
            int64_t val = 0;
            size_t digits = 0;
            for (size_t i = 2; i < len; i++) {
                char c = text[i];
                if (c == '_') continue;
                digits++;
                if (!accumulate_digit(&val, c - '0', 8))
                    return make_error(l, "integer literal is out of range for i64",
                                      start_line, start_col, start_offset);
            }
            /* `0o` with no digits used to fold to 0 silently (audit §2.8). */
            if (digits == 0)
                return make_error(l, "integer literal is out of range for i64",
                                  start_line, start_col, start_offset);
            Token t = make_token(l, TOKEN_INT_LIT, start_line, start_col,
                                 start_offset, text, len);
            t.literal.int_val = val;
            return t;
        }
    }

    bool is_float = false;

    while (l->pos < l->source_len) {
        char c = peek_char(l);
        if ((c >= '0' && c <= '9') || c == '_') advance(l);
        else break;
    }

    if (peek_char(l) == '.' && l->pos + 1 < l->source_len &&
        peek_char_next(l) >= '0' && peek_char_next(l) <= '9') {
        is_float = true;
        advance(l);
        while (l->pos < l->source_len) {
            char c = peek_char(l);
            if ((c >= '0' && c <= '9') || c == '_') advance(l);
            else break;
        }
    }

    if (peek_char(l) == 'e' || peek_char(l) == 'E') {
        is_float = true;
        advance(l);
        if (peek_char(l) == '+' || peek_char(l) == '-') advance(l);
        /* `1e` used to fold through strtod to 1.0 in the seed and 0.0 in
         * zig (audit §2.10): require at least one digit after the marker. */
        if (!(peek_char(l) >= '0' && peek_char(l) <= '9'))
            return make_error(l, "exponent has no digits", start_line,
                              start_col, start_offset);
        while (l->pos < l->source_len) {
            char c = peek_char(l);
            if (c >= '0' && c <= '9') advance(l);
            else break;
        }
    }

    size_t len = l->pos - (size_t)(start - l->source);
    char *text = arena_strdup(l->arena, start, len);

    if (is_float) {
        Token t = make_token(l, TOKEN_FLOAT_LIT, start_line, start_col,
                             start_offset, text, len);
        /* Strip underscores into a buffer sized to the literal. A fixed
         * char buf[64] silently truncated any float literal longer than 63
         * significant characters and strtod'd the wrong number — `0.5e-61`
         * with padding read as a different value than zig's (audit §2.4). */
        char *buf = arena_alloc(l->arena, len + 1, _Alignof(char));
        size_t j = 0;
        for (size_t i = 0; i < len; i++) {
            if (text[i] != '_') buf[j++] = text[i];
        }
        buf[j] = '\0';
        t.literal.float_val = strtod(buf, NULL);
        return t;
    } else {
        Token t = make_token(l, TOKEN_INT_LIT, start_line, start_col,
                             start_offset, text, len);
        int64_t val = 0;
        for (size_t i = 0; i < len; i++) {
            char c = text[i];
            if (c == '_') continue;
            if (!accumulate_digit(&val, c - '0', 10))
                return make_error(l, "integer literal is out of range for i64",
                                  start_line, start_col, start_offset);
        }
        t.literal.int_val = val;
        return t;
    }
}

static Token read_identifier(Lexer *l, uint32_t start_line, uint32_t start_col,
                             uint32_t start_offset) {
    const char *start = l->source + l->pos;
    while (l->pos < l->source_len) {
        char c = peek_char(l);
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '_')
            advance(l);
        else break;
    }
    size_t len = l->pos - (size_t)(start - l->source);

    if (len == 1 && start[0] == '_')
        return make_token(l, TOKEN_UNDERSCORE, start_line, start_col,
                          start_offset, start, len);

    TokenKind kind = check_keyword(start, len);
    return make_token(l, kind, start_line, start_col, start_offset, start, len);
}

static Token next_token(Lexer *l) {
    /* A queued second `>` from a split `>>` outranks everything: it belongs
     * to a `<...>` list the parser is still inside. */
    if (l->owed_gt) {
        l->owed_gt = false;
        return make_token(l, TOKEN_GT, l->owed_line, l->owed_col,
                          (uint32_t)l->owed_off, l->source + l->owed_off, 1);
    }

    skip_whitespace(l);

    uint32_t start_line = l->line;
    uint32_t start_col  = l->column;
    uint32_t start_off  = (uint32_t)l->pos;

    if (l->pos >= l->source_len)
        return make_token(l, TOKEN_EOF, start_line, start_col, start_off, "", 0);

    char c = peek_char(l);

    if (c == '\n') {
        advance(l);
        return make_token(l, TOKEN_NEWLINE, start_line, start_col, start_off, "\n", 1);
    }

    if (c == '"')
        return read_string(l, start_line, start_col, start_off);

    if (c >= '0' && c <= '9')
        return read_number(l, start_line, start_col, start_off);

    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_')
        return read_identifier(l, start_line, start_col, start_off);

    advance(l);
    char next = peek_char(l);

    switch (c) {
    case '+':
        return make_token(l, TOKEN_PLUS, start_line, start_col, start_off, "+", 1);
    case '-':
        if (next == '>') {
            advance(l);
            return make_token(l, TOKEN_ARROW, start_line, start_col, start_off, "->", 2);
        }
        return make_token(l, TOKEN_MINUS, start_line, start_col, start_off, "-", 1);
    case '*':
        return make_token(l, TOKEN_STAR, start_line, start_col, start_off, "*", 1);
    case '/':
        return make_token(l, TOKEN_SLASH, start_line, start_col, start_off, "/", 1);
    case '%':
        return make_token(l, TOKEN_PERCENT, start_line, start_col, start_off, "%", 1);
    case '=':
        if (next == '=') {
            advance(l);
            return make_token(l, TOKEN_EQ_EQ, start_line, start_col, start_off, "==", 2);
        }
        if (next == '>') {
            advance(l);
            return make_token(l, TOKEN_FAT_ARROW, start_line, start_col, start_off, "=>", 2);
        }
        return make_token(l, TOKEN_EQ, start_line, start_col, start_off, "=", 1);
    case '!':
        if (next == '=') {
            advance(l);
            return make_token(l, TOKEN_NEQ, start_line, start_col, start_off, "!=", 2);
        }
        return make_token(l, TOKEN_BANG, start_line, start_col, start_off, "!", 1);
    case '<':
        if (next == '=') {
            advance(l);
            return make_token(l, TOKEN_LE, start_line, start_col, start_off, "<=", 2);
        }
        if (next == '<') {
            advance(l);
            return make_token(l, TOKEN_SHL, start_line, start_col, start_off, "<<", 2);
        }
        return make_token(l, TOKEN_LT, start_line, start_col, start_off, "<", 1);
    case '>':
        if (next == '=') {
            advance(l);
            return make_token(l, TOKEN_GE, start_line, start_col, start_off, ">=", 2);
        }
        if (next == '>') {
            /* Inside `<...>` the two characters are two closers, not a
             * shift: hand out the first `>` now and queue the second one
             * so the pending `>>` becomes `> >` (Phase 2.4 step 3a). */
            if (l->gt_depth > 0) {
                advance(l);
                l->owed_gt   = true;
                l->owed_line = start_line;
                l->owed_col  = start_col + 1;
                l->owed_off  = start_off + 1;
                return make_token(l, TOKEN_GT, start_line, start_col, start_off,
                                  l->source + start_off, 1);
            }
            advance(l);
            return make_token(l, TOKEN_SHR, start_line, start_col, start_off, ">>", 2);
        }
        return make_token(l, TOKEN_GT, start_line, start_col, start_off, ">", 1);
    case '&':
        if (next == '&') {
            advance(l);
            return make_token(l, TOKEN_AND_AND, start_line, start_col, start_off, "&&", 2);
        }
        return make_token(l, TOKEN_AMP, start_line, start_col, start_off, "&", 1);
    case '|':
        if (next == '|') {
            advance(l);
            return make_token(l, TOKEN_OR_OR, start_line, start_col, start_off, "||", 2);
        }
        return make_token(l, TOKEN_PIPE, start_line, start_col, start_off, "|", 1);
    case '^':
        return make_token(l, TOKEN_CARET, start_line, start_col, start_off, "^", 1);
    case '~':
        return make_token(l, TOKEN_TILDE, start_line, start_col, start_off, "~", 1);
    case '.':
        if (next == '.') {
            advance(l);
            if (peek_char(l) == '=') {
                advance(l);
                return make_token(l, TOKEN_DOTDOT_EQ, start_line, start_col, start_off, "..=", 3);
            }
            return make_token(l, TOKEN_DOTDOT, start_line, start_col, start_off, "..", 2);
        }
        return make_token(l, TOKEN_DOT, start_line, start_col, start_off, ".", 1);
    case ',':
        return make_token(l, TOKEN_COMMA, start_line, start_col, start_off, ",", 1);
    case ';':
        return make_token(l, TOKEN_SEMICOLON, start_line, start_col, start_off, ";", 1);
    case ':':
        if (next == ':') {
            advance(l);
            return make_token(l, TOKEN_COLON_COLON, start_line, start_col, start_off, "::", 2);
        }
        return make_token(l, TOKEN_COLON, start_line, start_col, start_off, ":", 1);
    case '(':
        return make_token(l, TOKEN_LPAREN, start_line, start_col, start_off, "(", 1);
    case ')':
        return make_token(l, TOKEN_RPAREN, start_line, start_col, start_off, ")", 1);
    case '[':
        return make_token(l, TOKEN_LBRACKET, start_line, start_col, start_off, "[", 1);
    case ']':
        return make_token(l, TOKEN_RBRACKET, start_line, start_col, start_off, "]", 1);
    case '{':
        return make_token(l, TOKEN_LBRACE, start_line, start_col, start_off, "{", 1);
    case '}':
        return make_token(l, TOKEN_RBRACE, start_line, start_col, start_off, "}", 1);
    case '?':
        if (peek_char(l) == '?') {
            advance(l); /* consume the second '?' */
            return make_token(l, TOKEN_COALESCE, start_line, start_col, start_off, "??", 2);
        }
        return make_token(l, TOKEN_QUESTION, start_line, start_col, start_off, "?", 1);
    case '@':
        return make_token(l, TOKEN_AT, start_line, start_col, start_off, "@", 1);
    default:
        return make_error(l, "unexpected character", start_line, start_col, start_off);
    }
}

Lexer *lexer_create(const char *filename, const char *source, size_t source_len,
                    StringTable *strings, Arena *arena) {
    Lexer *l = arena_new(arena, Lexer);
    if (!l) return NULL;
    l->filename  = filename;
    l->source    = source;
    l->source_len = source_len;
    l->pos       = 0;
    l->line      = 1;
    l->column    = 1;
    l->strings   = strings;
    l->arena     = arena;
    l->has_cached = false;
    l->gt_depth   = 0;
    l->owed_gt    = false;
    l->owed_line  = 0;
    l->owed_col   = 0;
    l->owed_off   = 0;
    return l;
}

Token lexer_next(Lexer *l) {
    if (l->has_cached) {
        l->has_cached = false;
        return l->cached;
    }
    return next_token(l);
}

Token lexer_peek(Lexer *l) {
    if (!l->has_cached) {
        l->cached = next_token(l);
        l->has_cached = true;
    }
    return l->cached;
}

void lexer_destroy(Lexer *l) {
    (void)l;
}
