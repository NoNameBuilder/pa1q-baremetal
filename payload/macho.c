// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// Wrap the raw pa1q test payload in the Mach-O the window layout reads.
//
// The loader parses a 64-bit arm64 Mach-O: one file-backed, executable
// LC_SEGMENT_64 and an LC_UNIXTHREAD whose pc is the entry. That is all this
// writes; there are no sections, no symbol table and no relocations. The
// segment is linked at 0x100000000, a fixed address the layout rebases to the
// window base, so the payload itself must be position independent.
//
//   mkpayload payload.bin payload.macho

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PA1Q_PAYLOAD_VMADDR 0x100000000ull
#define PA1Q_PAYLOAD_FILEOFF 0x4000ull
#define PA1Q_PAYLOAD_MAX 0x10000ull

static void put32(uint8_t *at, uint32_t value)
{
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

static void put64(uint8_t *at, uint64_t value)
{
    put32(at, (uint32_t)value);
    put32(at + 4, (uint32_t)(value >> 32));
}

static int read_all(const char *path, uint8_t **bytes, size_t *length)
{
    FILE *file = fopen(path, "rb");
    long size;

    if (file == NULL) {
        return -1;
    }
    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0 ||
        (unsigned long)size > PA1Q_PAYLOAD_MAX) {
        fclose(file);
        return -1;
    }
    rewind(file);
    *bytes = malloc((size_t)size);
    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {
        fclose(file);
        free(*bytes);
        *bytes = NULL;
        return -1;
    }
    fclose(file);
    *length = (size_t)size;
    return 0;
}

int main(int argc, char **argv)
{
    static const char segment_name[16] = "__TEXT";
    uint8_t header[PA1Q_PAYLOAD_FILEOFF];
    uint8_t *payload = NULL;
    size_t length = 0;
    uint64_t vmsize;
    FILE *out;
    uint8_t *command;

    if (argc != 3) {
        fprintf(stderr, "usage: %s PAYLOAD.BIN OUT.MACHO\n", argv[0]);
        return 2;
    }
    if (read_all(argv[1], &payload, &length) != 0) {
        fprintf(stderr, "%s: not a payload of 1..%llu bytes\n", argv[1],
                (unsigned long long)PA1Q_PAYLOAD_MAX);
        return 1;
    }
    vmsize = (length + 0xfffull) & ~0xfffull;

    memset(header, 0, sizeof(header));
    put32(header + 0x00, 0xfeedfacf);       // MH_MAGIC_64
    put32(header + 0x04, 0x0100000c);       // CPU_TYPE_ARM64
    put32(header + 0x08, 0);                // CPU_SUBTYPE_ARM64_ALL
    put32(header + 0x0c, 2);                // MH_EXECUTE
    put32(header + 0x10, 2);                // ncmds
    put32(header + 0x14, 72 + 288);         // sizeofcmds
    put32(header + 0x18, 0);                // flags

    command = header + 32;
    put32(command + 0, 0x19);               // LC_SEGMENT_64
    put32(command + 4, 72);
    memcpy(command + 8, segment_name, sizeof(segment_name));
    put64(command + 24, PA1Q_PAYLOAD_VMADDR);
    put64(command + 32, vmsize);
    put64(command + 40, PA1Q_PAYLOAD_FILEOFF);
    put64(command + 48, length);
    put32(command + 56, 5);                 // maxprot: read, execute
    put32(command + 60, 5);                 // initprot: read, execute
    put32(command + 64, 0);                 // nsects
    put32(command + 68, 0);                 // flags

    command += 72;
    put32(command + 0, 5);                  // LC_UNIXTHREAD
    put32(command + 4, 288);
    put32(command + 8, 6);                  // ARM_THREAD_STATE64
    put32(command + 12, 68);
    put64(command + 272, PA1Q_PAYLOAD_VMADDR);

    out = fopen(argv[2], "wb");
    int ok = out != NULL &&
             fwrite(header, 1, sizeof(header), out) == sizeof(header) &&
             fwrite(payload, 1, length, out) == length;
    if (out != NULL && fclose(out) != 0) {
        ok = 0;
    }
    if (!ok) {
        fprintf(stderr, "%s: cannot write\n", argv[2]);
        free(payload);
        return 1;
    }
    free(payload);
    return 0;
}
