#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
clang --target=aarch64-linux-gnu -O2 -Wall -Wextra -fno-pic -fno-pie -fno-stack-protector \
    -ffreestanding -nostdlib -mgeneral-regs-only -mbranch-protection=pac-ret \
    -fsanitize=kcfi -fsanitize-cfi-icall-experimental-normalize-integers \
    -c mt6379_vbat_hook.c -o mt6379_vbat_hook.o
ld.lld -r -T module.lds -o mt6379_vbat_hook.ko mt6379_vbat_hook.o
cp mt6379_vbat_hook.ko ../mt6379_vbat_hook.ko
echo "Built mt6379_vbat_hook.ko with kCFI + PAC:"
aarch64-linux-gnu-objdump -d mt6379_vbat_hook.ko | grep -B 2 -A 1 '<init_module>:'
