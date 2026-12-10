// The flat device tree writer. See adt.h.
#include "adt.h"

#include <stddef.h>

static void zero_bytes(uint8_t *at, uint64_t length) {
    for (uint64_t index = 0; index < length; index++) { at[index] = 0; }
}

static void copy_bytes(uint8_t *to, const uint8_t *from, uint64_t length) {
    for (uint64_t index = 0; index < length; index++) { to[index] = from[index]; }
}

static void write_u32(uint8_t *at, uint32_t value) {
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

static uint32_t read_u32(const uint8_t *at) {
    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) |
           ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);
}

static uint64_t align4(uint64_t value) { return (value + 3u) & ~(uint64_t)3u; }

static size_t text_length(const char *text) {
    size_t length = 0;

    if (text == 0) { return 0; }
    while (text[length] != 0) { length++; }
    return length;
}

static int reserve(struct adt_builder *builder, uint64_t length) {
    if (builder->failed || length > builder->size - builder->offset) {
        builder->failed = 1;
        return -1;
    }
    return 0;
}

static int same_name(const uint8_t *header, const char *name, uint32_t length) {
    for (uint32_t index = 0; index < length; index++) {
        if (header[index] != (uint8_t)name[index]) { return 0; }
    }
    // The header's name field is 32 bytes and was zeroed, so a shorter name is
    // terminated; a longer one differs in the Nth byte above.
    return header[length] == 0;
}

// Is name already a property of the node whose properties start at `from`?
static int duplicate(const struct adt_builder *builder, uint64_t from,
                     uint64_t end, const char *name, uint32_t length) {
    uint64_t at = from;

    while (at < end) {
        uint32_t value_length;

        if (end - at < ADT_HEADER_BYTES) { return 0; }
        value_length = read_u32(builder->base + at + 32);
        if (same_name(builder->base + at, name, length)) { return 1; }
        at += ADT_HEADER_BYTES + align4(value_length);
    }
    return 0;
}

void adt_init(struct adt_builder *builder, uint8_t *buffer, uint64_t size) {
    zero_bytes((uint8_t *)builder, sizeof(*builder));
    builder->base = buffer;
    builder->size = buffer != 0 ? size : 0;
    builder->failed = buffer == 0 || size < 8;
}

static int put_property(struct adt_builder *builder, const char *name,
                        const void *value, uint32_t length) {
    uint64_t name_length = text_length(name);
    uint64_t padded;

    if (name_length == 0 || name_length > ADT_NAME_BYTES) {
        builder->failed = 1;
        return -1;
    }
    padded = align4(length);
    if (reserve(builder, ADT_HEADER_BYTES + padded) != 0) { return -1; }

    zero_bytes(builder->base + builder->offset, ADT_HEADER_BYTES);
    copy_bytes(builder->base + builder->offset, (const uint8_t *)name, name_length);
    write_u32(builder->base + builder->offset + 32, length);
    builder->offset += ADT_HEADER_BYTES;
    if (padded != 0) {
        zero_bytes(builder->base + builder->offset, padded);
        if (length != 0 && value != 0) {
            copy_bytes(builder->base + builder->offset, (const uint8_t *)value, length);
        }
    }
    builder->offset += padded;
    return 0;
}

int adt_begin(struct adt_builder *builder, const char *name) {
    struct adt_frame *frame;
    uint64_t name_length = text_length(name);

    if (builder->failed) { return -1; }
    if (builder->depth == ADT_MAX_DEPTH) {
        builder->failed = 1;
        return -1;
    }
    if (name_length == 0 || name_length > ADT_NAME_BYTES) {
        builder->failed = 1;
        return -1;
    }
    if (reserve(builder, 8) != 0) { return -1; }

    frame = &builder->stack[builder->depth];
    frame->counts = builder->offset;
    frame->props = 0;
    frame->children = 0;
    zero_bytes(builder->base + builder->offset, 8);
    builder->offset += 8;
    if (builder->depth != 0) { builder->stack[builder->depth - 1].children++; }
    builder->depth++;

    if (put_property(builder, "name", name, (uint32_t)name_length + 1) != 0) {
        return -1;
    }
    frame->props = 1;
    frame->props_end = builder->offset;
    return 0;
}

int adt_prop(struct adt_builder *builder, const char *name,
             const void *value, uint32_t length) {
    struct adt_frame *frame;
    uint64_t name_length = text_length(name);

    if (builder->failed || builder->depth == 0) {
        builder->failed = 1;
        return -1;
    }
    if (name_length == 0 || name_length > ADT_NAME_BYTES) {
        builder->failed = 1;
        return -1;
    }
    // A NULL value with a length is a caller bug, not a zero-filled
    // property: it silently made an empty compatible or a zero prop.
    if (value == 0 && length != 0) {
        builder->failed = 1;
        return -1;
    }
    // "name" is written by adt_begin and identifies the node.
    if (name_length == 4 && name[0] == 'n' && name[1] == 'a' && name[2] == 'm' && name[3] == 'e') {
        builder->failed = 1;
        return -1;
    }
    frame = &builder->stack[builder->depth - 1];
    // Properties precede children, in a node and in the encoded tree.
    if (frame->children != 0) {
        builder->failed = 1;
        return -1;
    }
    if (duplicate(builder, frame->counts + 8, frame->props_end, name,
                  (uint32_t)name_length)) {
        builder->failed = 1;
        return -1;
    }
    if (put_property(builder, name, value, length) != 0) { return -1; }
    frame->props++;
    frame->props_end = builder->offset;
    return 0;
}

int adt_u32(struct adt_builder *builder, const char *name, uint32_t value) {
    uint8_t bytes[4];

    write_u32(bytes, value);
    return adt_prop(builder, name, bytes, sizeof(bytes));
}

int adt_u64(struct adt_builder *builder, const char *name, uint64_t value) {
    uint8_t bytes[8];

    write_u32(bytes, (uint32_t)value);
    write_u32(bytes + 4, (uint32_t)(value >> 32));
    return adt_prop(builder, name, bytes, sizeof(bytes));
}

int adt_string(struct adt_builder *builder, const char *name, const char *value) {
    size_t length = text_length(value);

    // The property length is a u32 on the wire; a string at the wrap point
    // would emit a truncated (or empty) value and report success.
    if (length >= 0xffffffffu) {
        builder->failed = 1;
        return -1;
    }
    return adt_prop(builder, name, value, (uint32_t)(length + 1));
}

int adt_end(struct adt_builder *builder) {
    struct adt_frame *frame;

    if (builder->failed || builder->depth == 0) {
        builder->failed = 1;
        return -1;
    }
    builder->depth--;
    frame = &builder->stack[builder->depth];
    write_u32(builder->base + frame->counts, frame->props);
    write_u32(builder->base + frame->counts + 4, frame->children);
    return 0;
}

uint64_t adt_size(const struct adt_builder *builder) {
    if (builder->failed || builder->depth != 0) { return 0; }
    return builder->offset;
}
