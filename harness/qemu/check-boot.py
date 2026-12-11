#!/usr/bin/env python3
# Boot-result checker for boot.sh: reads the dumped guest RAM (early log),
# the embedded panic region and the framebuffer dump, and asserts how far
# the kernel got. Extracted from boot.sh so test.sh can drive it with
# synthetic dumps instead of a full QEMU boot per clause.
#   check-boot.py WORK VIDEO_PA NVRAM_SIZE
import array, os, re, sys
work, video_pa = sys.argv[1], int(sys.argv[2], 0)
nvram_size = sys.argv[3]
raw = open(work + '/dump.bin', 'rb').read()
starts = [m.start() for m in re.finditer(rb'\[ +[0-9]+\.[0-9]{6}\]: ', raw)]
if not starts:
    print('qemu-boot: FAIL: no kernel early log in the dump', file=sys.stderr)
    sys.exit(1)
# Every timestamped line in the dump, not just up to the first zero run:
# a 64-byte zero gap inside the ring used to truncate the scan here, and
# a panic below it passed unnoticed (the twin scanner in test.sh was
# fixed for exactly this; keep the two in step).
lines = []
for start in starts:
    end = raw.find(b'\n', start)
    if end < 0:
        end = len(raw)
    lines.append(raw[start:end].decode('latin1', 'replace'))
log = '\n'.join(lines) + '\n'
open(work + '/early.log', 'w').write(log)
print(log)

# A panic writes its text into the embedded log; when this run panicked, print
# what the phone-side readback would return.
region = open(work + '/panic.bin', 'rb').read()
region_panic = False
for needle in (b'Assertion failed', b'panic('):
    if needle in region:
        region_panic = True
        text = region[region.find(needle):]
        end = text.find(b'\0')
        if end >= 0:
            text = text[:end]
        text = text.decode('latin1', 'replace')
        open(work + '/panic.log', 'w').write(text)
        print('qemu-boot: panic log read back from the embedded region:')
        print(text[:4000])
        break

# The FUNK magic at the pram PA only matters if pe_init read it there: the
# warning it prints proves the kernel consumed the pram node at all.
if "didn't extract panic log" not in log:
    print('qemu-boot: FAIL: the kernel never read the FUNK panic region '
          '(no previous-panic warning in the early log)', file=sys.stderr)
    sys.exit(1)

# NVRAM_SIZE=0 is the deliberate panic: the two readback channels are exclusive
# because a framebuffer makes BootProgress paint and halt, while no framebuffer
# lets XNU's own panic path fill the log. Assert whichever channel this run has.
# Parsed as a number, not compared as a string: virt-dt accepts 0x0 too, and
# the string test sent that run down the normal-boot checks to a false fail.
deliberate_panic = nvram_size != '' and int(nvram_size, 0) == 0
if deliberate_panic:
    if video_pa:
        # With a framebuffer the panic paints and halts before the text
        # reaches either serial or the embedded log, so the bands are all
        # this channel can prove. The same deliberate panic headless (no
        # VIDEO_PA) pins its identity in the embedded log below; run that
        # twin to prove which panic painted.
        words = array.array('I')
        words.frombytes(open(work + '/video.bin', 'rb').read())
        bands = sum(1 for word in words if word in (0xffff4040, 0xff40ff40, 0xff4080ff))
        if bands < 12000:
            print('qemu-boot: FAIL: the deliberate panic did not paint the screen '
                  '(%d band words)' % bands, file=sys.stderr)
            sys.exit(1)
        print('qemu-boot: pass: deliberate panic painted the screen (%d band words)'
              % bands)
    else:
        if b'NVRAM size is 0 bytes' not in region:
            print('qemu-boot: FAIL: the deliberate panic did not reach the embedded log',
                  file=sys.stderr)
            sys.exit(1)
        print('qemu-boot: pass: deliberate panic text in the embedded log')
    sys.exit(0)

required = [
    ('Darwin Kernel Version', 'the kernel printed its banner'),
    ('corecrypto_kext_start completed successfully', 'the source corecrypto bootstrap finished'),
    ('all tests PASSED', 'the FIPS POST passed every KAT'),
    ('bsd_autoconf: calling kminit', 'BSD autoconf ran'),
]
for needle, why in required:
    if needle not in log:
        print('qemu-boot: FAIL: missing %r (%s)' % (needle, why), file=sys.stderr)
        sys.exit(1)

for needle in ('Assertion failed', 'panic(', 'FIPSPOST_KEXT'):
    for line in log.splitlines():
        if needle in line and (needle != 'FIPSPOST_KEXT' or 'FAILED' in line):
            print('qemu-boot: FAIL: %s' % line, file=sys.stderr)
            sys.exit(1)
# A panic that reached the embedded region but not the extracted early-log
# segment (printed above) fails the normal run too; printing it is not a
# verdict. The deliberate-panic branch already exited on its own channel.
if region_panic:
    print('qemu-boot: FAIL: a panic is present in the embedded region '
          '(see panic log read back above)', file=sys.stderr)
    sys.exit(1)
# The boot_args Video block is the simple-framebuffer path: XNU maps the
# physical address the module hands it and paints its console there. The guest
# RAM starts zero, so white glyph pixels (0xffffffff) on an opaque black
# background (0xff000000) can only come from the kernel's console.
#
# The row check is what proves text mode. On arm64 PE_create_console() runs
# before kernel_map exists, so initialize_screen() maps the framebuffer whether
# or not bit 0 marks it physical, and this harness cannot tell the two
# encodings apart. But v_display is decisive: graphics mode turns the text
# console off at kPEAcquireScreen (startup.c), so it stops painting after the
# early lines, while text mode keeps painting every later kprintf. The dump is
# the first 2 MiB, i.e. 485 rows of the 1080-wide frame; text mode runs off
# the end of it, graphics mode stops far short.
if video_pa:
    words = array.array('I')
    words.frombytes(open(work + '/video.bin', 'rb').read())
    white = sum(1 for word in words if word == 0xffffffff)
    black = sum(1 for word in words if word == 0xff000000)
    last_row = max((index // 1080 for index, word in enumerate(words)
                    if word == 0xffffffff), default=-1)
    if white < 1000 or black < 10000 or last_row < 400:
        print('qemu-boot: FAIL: the text console stopped painting '
              '(%d white glyph words on %d background words, last row %d)'
              % (white, black, last_row), file=sys.stderr)
        sys.exit(1)
    print('qemu-boot: pass: text console painted %d white glyph words '
          'on %d background words, through row %d' % (white, black, last_row))

print('qemu-boot: pass: kalloc, FIPS POST and BSD autoconf reached')
