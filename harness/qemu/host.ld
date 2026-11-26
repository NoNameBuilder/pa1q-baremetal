/* The firmware-mimic host at QEMU virt's -kernel address. The window and the
 * stub are loaded separately at the addresses the injector chose, so the host
 * stays out of both.
 */
ENTRY(_start)
SECTIONS
{
  . = 0x40080000;
  .text : { *(.text) }
  .rodata : { *(.rodata*) }
  .data : { *(.data) }
  .bss : { *(.bss) *(COMMON) }
  /DISCARD/ : { *(.comment) *(.note*) }
}
