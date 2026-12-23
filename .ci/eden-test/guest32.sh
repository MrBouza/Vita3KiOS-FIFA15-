#!/bin/sh
# Builds guest32.cpp for the Switch's processor in 32-bit mode (clang 18, lld) and asks qemu-arm for the results
set -e
cd "$(dirname "$0")"
F="--target=armv8a-none-eabihf -mcpu=cortex-a57 -mfloat-abi=hard -mfpu=neon-fp-armv8 -marm -O2 -std=c++20 -ffreestanding -fno-exceptions -fno-rtti -fno-unwind-tables -nostdlib -fno-math-errno -fno-builtin-memset -fno-builtin-memcpy -fno-threadsafe-statics -isystem $(clang-18 -print-resource-dir)/include"
clang++-18 $F -c guest32.cpp -o /tmp/g32.o
printf 'SECTIONS { . = 0x200000; .all : { *(.first) *(.text*) *(.rodata*) *(.data*) } /DISCARD/ : { *(.ARM*) *(.comment) } }' > /tmp/g32.ld
ld.lld-18 -T /tmp/g32.ld -o /tmp/g32.elf /tmp/g32.o -e 0
llvm-objcopy-18 -O binary /tmp/g32.elf /tmp/g32.bin
clang++-18 $F -DPRINT guest32.cpp -o /tmp/g32.print -fuse-ld=lld-18
{ echo "static const unsigned guest32_results[] = {"; qemu-arm -cpu max /tmp/g32.print; echo "};"; echo "static const unsigned guest32_code[] = {"; od -An -v -tx4 -w32 /tmp/g32.bin | sed 's/ \([0-9a-f]*\)/0x\1,/g'; echo "};"; } > guest32.inc
wc -c guest32.inc
