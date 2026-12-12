// SPDX-License-Identifier: GPL-2.0
/*
 * pa1q EL1 probe.
 *
 * First module of our own. Proves, on the phone:
 *   - our module image loads (so the injector path works with our bytes),
 *   - it runs at EL1 (kallsyms_lookup_name recovered via kprobe),
 *   - it can read kernel text/rodata at runtime addresses,
 *   - it can write kernel memory.
 *
 * No hardware, no globals, no SELinux changes. Unloads cleanly.
 */
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/kprobes.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/uaccess.h>

typedef unsigned long (*kln_t)(const char *name);

static kln_t kln;

static int show_symbol(const char *name)
{
	unsigned long addr = kln(name);
	u32 word = 0;

	if (!addr) {
		pr_info("pa1q: %s: not found\n", name);
		return -1;
	}
	if (!strcmp(name, "linux_banner")) {
		char b[64];

		if (copy_from_kernel_nofault(b, (const void *)addr, sizeof(b) - 1)) {
			pr_info("pa1q: %s: unreadable\n", name);
			return -1;
		}
		b[sizeof(b) - 1] = 0;
		pr_info("pa1q: %s: %s\n", name, b);
		return 0;
	}
	if (copy_from_kernel_nofault(&word, (const void *)addr, sizeof(word))) {
		pr_info("pa1q: %s: unreadable\n", name);
		return -1;
	}
	pr_info("pa1q: %s=%px first=%08x\n", name, (void *)addr, word);
	return 0;
}

static int __init pa1q_el1_init(void)
{
	struct kprobe kp = { .symbol_name = "kallsyms_lookup_name" };
	void *scratch;
	int i, ok = 1, ret;

	ret = register_kprobe(&kp);
	if (ret) {
		pr_err("pa1q: kprobe registration failed: %d\n", ret);
		return ret;
	}
	kln = (kln_t)kp.addr;
	unregister_kprobe(&kp);

	if (!kln) {
		pr_err("pa1q: kprobe gave no address\n");
		return -EINVAL;
	}
	pr_info("pa1q: EL1 alive, kallsyms_lookup_name=%px\n", kln);
	pr_info("pa1q: sizeof(struct module)=%zu state=%zu name=%zu init=%zu exit=%zu\n",
		sizeof(struct module), offsetof(struct module, state),
		offsetof(struct module, name), offsetof(struct module, init),
		offsetof(struct module, exit));

	if (show_symbol("linux_banner") != 0 ||
	    show_symbol("init_uts_ns") != 0 ||
	    show_symbol("do_init_module") != 0) {
		/* finit success alone is not proof the probe's claims hold. */
		return -ENOENT;
	}

	scratch = kmalloc(256, GFP_KERNEL);
	if (!scratch) {
		pr_err("pa1q: kmalloc failed\n");
		return -ENOMEM;
	}
	for (i = 0; i < 256; i++)
		((u8 *)scratch)[i] = (u8)(i ^ 0x5a);
	for (i = 0; i < 256; i++)
		if (((u8 *)scratch)[i] != (u8)(i ^ 0x5a))
			ok = 0;
	pr_info("pa1q: kernel write/read %s at %px\n", ok ? "OK" : "FAILED",
		scratch);
	kfree(scratch);

	return ok ? 0 : -EIO;
}

static void __exit pa1q_el1_exit(void)
{
	pr_info("pa1q: unloaded\n");
}

module_init(pa1q_el1_init);
module_exit(pa1q_el1_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("pa1q EL1 probe");
