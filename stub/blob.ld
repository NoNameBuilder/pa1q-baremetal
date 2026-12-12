/* The stub as the module embeds it: one section, at address 0, nothing else.
 *
 * The link is what resolves the two calls to pa1q_clean; extracting the section
 * from the relocatable object instead leaves them as branch-to-self, an endless loop
 * once the blob is running in the window. Keeping the section name (an
 * explicit output section, rather than letting the default script fold the
 * orphan into `.text`) is what lets `objcopy --only-section=.stub` find it.
 *
 * Address 0 is deliberate: the blob is copied to an arbitrary page, and every
 * branch in it is PC-relative, so only the offsets inside the section matter.
 */
SECTIONS
{
    .stub 0 : { *(.stub) }
    /DISCARD/ : { *(.text) *(.data) *(.bss) *(.note*) *(.comment) *(.ARM.attributes) }
}

/* The module copies the section bytes and jumps to their first byte, so the
 * entry must sit at blob offset 0: any padding or section placed before
 * pa1q_handoff would start execution in the wrong place on the phone. */
ASSERT(pa1q_handoff == 0, "pa1q_handoff is not at stub blob offset 0")
ASSERT(SIZEOF(.stub) > 0, "the stub section is empty")
ASSERT(SIZEOF(.stub) <= 4096, "stub exceeds the one page it is copied into")
