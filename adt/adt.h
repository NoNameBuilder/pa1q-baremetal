// The Apple flat device tree ("ADT") writer.
//
// XNU's ArmDTPlatform does not consume a Linux FDT. It reads a compact tree of
// nodes, where every node is
//
//     u32 property-count
//     u32 child-count
//     property-count x { char name[32]; u32 length; u8 value[length] padded to 4 }
//     child-count x node
//
// and every node's first property is "name" with its own name, NUL-terminated.
// Paths are formed by joining those names. This is the format DarwinBoot reads
// on the OnePlus 13T, and the one the harnesses in window/ already speak.
//
// Freestanding on purpose: no libc, no allocation, no globals. The injector can
// call this on the window it owns, and the host test calls the same code.
#ifndef PA1Q_ADT_H
#define PA1Q_ADT_H

#include <stdint.h>

#define ADT_MAX_DEPTH 64
#define ADT_NAME_BYTES 31   // without the NUL
#define ADT_HEADER_BYTES 36 // name[32] + u32 length

struct adt_frame {
    uint64_t counts;    // where this node's two u32 counts live
    uint64_t props_end; // one past the last property, before any child
    uint32_t props;
    uint32_t children;
};

struct adt_builder {
    uint8_t *base;
    uint64_t size;
    uint64_t offset;
    uint32_t depth;
    int failed;
    struct adt_frame stack[ADT_MAX_DEPTH];
};

// Start a tree in buffer[0..size). The buffer belongs to the caller.
void adt_init(struct adt_builder *builder, uint8_t *buffer, uint64_t size);

// Open a node. Writes the node's "name" property, so callers cannot forget it.
int adt_begin(struct adt_builder *builder, const char *name);

// Add a property. The name must be 1..31 bytes, must not be "name", and must
// not already exist in this node. Returns 0 on success, -1 on any failure.
int adt_prop(struct adt_builder *builder, const char *name,
             const void *value, uint32_t length);
int adt_u32(struct adt_builder *builder, const char *name, uint32_t value);
int adt_u64(struct adt_builder *builder, const char *name, uint64_t value);
int adt_string(struct adt_builder *builder, const char *name, const char *value);

// Close the current node, patching its property and child counts.
int adt_end(struct adt_builder *builder);

// The encoded size, or 0 if the build failed or a node is still open.
uint64_t adt_size(const struct adt_builder *builder);

#endif
