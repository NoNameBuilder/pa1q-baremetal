# The first-jump payload

`phone.S` is the smallest thing that proves the whole late load on the phone:
it runs after the stub, paints two bars through the framebuffer the `boot_args`
name, checks the state the stub promised, and halts. No XNU, no drivers, no
filesystem — only the load path.

It is what `--go` should carry before the real kernel does, because a wrong
jump then costs a reboot and tells you exactly which step failed.

## The bars

| Where | Colour | What it proves |
|---|---|---|
| top sixteenth | blue | the injector ran and painted before it parked the CPUs |
| middle, 16 rows | green | the payload is running, and `boot_args`' `Video` block is right |
| the 16 rows after the green | yellow | EL1, `SCTLR_EL1` M/C/I clear, DAIF masked: the stub contract held |

The payload paints green before it checks anything, so a failure keeps the green
bar and omits the yellow one. If the panel stays black, the module never painted
(no framebuffer, or it was not mapped); if it is blue only, the stub or the
payload did not run.

## Build and check

```sh
./payload/test.sh                      # builds and host-checks the Mach-O
./payload/build.sh                     # out/pa1q-test.macho
```

`test.sh` uses the same `pa1q_layout()` the injector calls: it checks the
one-segment Mach-O, that the entry is the window base, that the args follow the
code, and that the code lands at the entry. It also refuses an unresolved
branch and any copy of the link address (the payload is position independent;
the layout copies it to a window base the build cannot know).

## On the phone

The first `--go` is still the owner's decision. With that approval and a clean
rehearsal, the command is the rehearsal's plus `--go` and this image. The bars
need a framebuffer to paint into: name the scanout buffer (`--fb-pid`/`--fb-va`
from `scanout/pa1qscan`, or `--fb` with a known-safe address). Without one the
module runs headless, the payload halts at its first framebuffer check, and the
panel shows nothing — which reads exactly like a load that never happened.

```sh
adb push payload/out/pa1q-test.macho /data/local/tmp/payload.macho
adb shell su -c '/data/local/tmp/pa1qgo --image /data/local/tmp/payload.macho \
    --adt /data/local/tmp/pa1q.adt --fb-pid <pid> --fb-va <va> --go'
```

The payload never returns: hold Power to bring the phone back, as with any
jump. The blue bar appears before the branch; the green and yellow ones after
it, if the load path worked.
