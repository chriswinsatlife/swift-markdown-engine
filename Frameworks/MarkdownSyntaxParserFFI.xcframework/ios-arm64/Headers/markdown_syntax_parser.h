#ifndef MARKDOWN_SYNTAX_PARSER_H
#define MARKDOWN_SYNTAX_PARSER_H

#include <stddef.h>
#include <stdint.h>

#define MARKDOWN_SYNTAX_OPTION_TABLES 1u
#define MARKDOWN_SYNTAX_OPTION_FOOTNOTES 2u
#define MARKDOWN_SYNTAX_OPTION_STRIKETHROUGH 4u
#define MARKDOWN_SYNTAX_OPTION_TASKLISTS 8u
#define MARKDOWN_SYNTAX_OPTION_FRONT_MATTER 16u
#define MARKDOWN_SYNTAX_OPTION_MATH 32u
#define MARKDOWN_SYNTAX_OPTION_GFM_ALERTS 64u
#define MARKDOWN_SYNTAX_OPTION_WIKILINKS 128u
#define MARKDOWN_SYNTAX_OPTION_AUTOLINK_LITERALS 256u
#define MARKDOWN_SYNTAX_OPTION_SINGLE_TILDE_SUBSCRIPT 512u

typedef struct {
    uint32_t record_type;
    uint32_t tag;
    uint32_t start;
    uint32_t end;
    uint32_t first_value;
    uint32_t second_value;
    uint32_t string_start;
    uint32_t string_length;
} MarkdownSyntaxRecord;

typedef struct {
    MarkdownSyntaxRecord *records;
    size_t record_count;
    uint8_t *strings;
    size_t strings_length;
} MarkdownSyntaxParseResult;

MarkdownSyntaxParseResult markdown_syntax_parse(const uint8_t *utf8, size_t length, uint32_t options);
void markdown_syntax_parse_result_free(MarkdownSyntaxParseResult result);

#endif
