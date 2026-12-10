// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// The EL1 entry fixture for the QEMU load test.
//
// Taken from NoNameBuilder/OneiOS, UniXNU scripts/qemu-entry/entry.S (same
// licence), so the pa1q harness starts the kernel the same way that project's
// entry probe does: EL1, MMU off, DAIF masked, a PL011 at 0x09000000 for the
// one thing that can be printed before XNU has a console, and a vector table
// that prints ESR/ELR/FAR if the kernel faults before it installs its own.
//
// BOOT_ARGS_PA and KERNEL_ENTRY_PA are supplied by test.sh from pa1q_layout(),
// so the addresses are the ones the injector would use, not a fixed fixture.
.section .text.boot, "ax"
.global _start
_start:
  msr daifset, #15
  // QEMU starts this image at EL1, EL2 or EL3 depending on -M's secure and
  // virtualization switches. The kernel runs at EL1 on the phone (Gunyah is
  // above it), so drop to EL1 and leave the higher levels to the firmware.
  // This is the same hand-off host.S does; without it the kernel is entered at
  // EL2 and dies before its first print.
  mrs x0, currentel
  lsr x0, x0, #2
  cmp x0, #3
  b.eq from_el3
  cmp x0, #2
  b.eq from_el2
  b el1_entry

from_el3:
  adr x0, at_el3
  bl puts
  mov x0, #1                  // SCR_EL3: NS=1, RW=1
  orr x0, x0, #(1 << 10)
  msr scr_el3, x0
  mov x0, #0x3c5              // SPSR_EL3: EL1h, DAIF masked
  msr spsr_el3, x0
  adr x0, el1_entry
  msr elr_el3, x0
  isb
  eret

from_el2:
  adr x0, at_el2
  bl puts
  mov x0, #(1 << 31)          // HCR_EL2: RW=1, no traps
  msr hcr_el2, x0
  mov x0, #3                  // EL1 may use the physical counter and timer
  msr cnthctl_el2, x0
  mov x0, #0x3c5              // SPSR_EL2: EL1h, DAIF masked
  msr spsr_el2, x0
  adr x0, el1_entry
  msr elr_el2, x0
  isb
  eret

el1_entry:
  adr x0, vectors
  msr vbar_el1, x0
  isb
  adr x0, banner
  bl puts
  mrs x0, CurrentEL
  bl hex
  adr x0, granules
  bl puts
  mrs x0, id_aa64mmfr0_el1
  bl hex
  adr x0, frequency
  bl puts
  mrs x0, cntfrq_el0
  bl hex
  adr x0, entering
  bl puts
  ldr x0, =BOOT_ARGS_PA
  ldr x1, =KERNEL_ENTRY_PA
  br x1

exception:
  adr x0, trapped
  bl puts
  mrs x0, esr_el1
  bl hex
  adr x0, faultpc
  bl puts
  mrs x0, elr_el1
  bl hex
  adr x0, faultaddress
  bl puts
  mrs x0, far_el1
  bl hex
  adr x0, complete
  bl puts
1:
  wfe
  b 1b

puts:
  mov x1, #0x09000000
1:
  ldrb w2, [x0], #1
  cbz w2, 3f
2:
  ldr w3, [x1, #0x18]
  tbnz w3, #5, 2b
  str w2, [x1]
  b 1b
3:
  ret

hex:
  mov x1, #0x09000000
  mov x2, #60
  adr x5, digits
1:
  lsr x3, x0, x2
  and x3, x3, #15
  ldrb w4, [x5, x3]
2:
  ldr w6, [x1, #0x18]
  tbnz w6, #5, 2b
  str w4, [x1]
  subs x2, x2, #4
  b.ge 1b
  mov w4, #13
1:
  ldr w6, [x1, #0x18]
  tbnz w6, #5, 1b
  str w4, [x1]
  mov w4, #10
1:
  ldr w6, [x1, #0x18]
  tbnz w6, #5, 1b
  str w4, [x1]
  ret

.balign 2048
vectors:
.rept 16
  b exception
  .balign 128
.endr

banner: .asciz "ENTRY-PROBE: CurrentEL=0x"
at_el3: .asciz "ENTRY-PROBE: started at EL3, dropping to EL1\r\n"
at_el2: .asciz "ENTRY-PROBE: started at EL2, dropping to EL1\r\n"
granules: .asciz "ENTRY-PROBE: MMFR0=0x"
frequency: .asciz "ENTRY-PROBE: CNTFRQ=0x"
entering: .asciz "ENTRY-PROBE: entering unchanged kernel\r\n"
trapped: .asciz "ENTRY-PROBE: ESR_EL1=0x"
faultpc: .asciz "ENTRY-PROBE: ELR_EL1=0x"
faultaddress: .asciz "ENTRY-PROBE: FAR_EL1=0x"
complete: .asciz "ENTRY-PROBE: exception captured\r\n"
digits: .ascii "0123456789abcdef"
