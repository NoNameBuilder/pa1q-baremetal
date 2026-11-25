/* SPDX-License-Identifier: BSD-2-Clause-Patent
 *
 * QEMU virt's default -kernel load address. The window is loaded separately by
 * -device loader at the base the injector chose, so the fixture stays out of it.
 */
ENTRY(_start)
SECTIONS
{
  . = 0x40080000;
  .text : { *(.text.boot) *(.text*) *(.rodata*) }
  /DISCARD/ : { *(.comment) *(.note*) }
}
