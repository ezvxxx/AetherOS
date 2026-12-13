//! AP startup blob copied to physical 0x8000; mailbox at 0x8f00.
.section .rodata.ap_trampoline,"a"
.global ap_trampoline_start
.global ap_trampoline_end
.code16
ap_trampoline_start:
cli
cld
xorw %ax,%ax
movw %ax,%ds
lgdtl 0x8000 + (ap_gdtr - ap_trampoline_start)
movl %cr0,%eax
orl $1,%eax
movl %eax,%cr0
ljmpl $8,$0x8000 + (ap_protected - ap_trampoline_start)
.code32
ap_protected:
movw $16,%ax
movw %ax,%ds
movw %ax,%es
movw %ax,%ss
movl 0x8f00,%eax
movl %eax,%cr3
movl %cr4,%eax
orl $0x620,%eax
movl %eax,%cr4
movl $0xc0000080,%ecx
rdmsr
orl $0x900,%eax
wrmsr
movl %cr0,%eax
andl $0x9ffffffb,%eax
orl $0x80000022,%eax
movl %eax,%cr0
ljmpl $24,$0x8000 + (ap_long - ap_trampoline_start)
.code64
ap_long:
movq 0x8f08,%rsp
xorq %rbp,%rbp
movq 0x8f18,%rdi
movq 0x8f10,%rax
call *%rax
1: cli
hlt
jmp 1b
.balign 8
ap_gdt:
.quad 0
.quad 0x00cf9a000000ffff
.quad 0x00cf92000000ffff
.quad 0x00af9a000000ffff
ap_gdtr:
.word 31
.long 0x8000 + (ap_gdt - ap_trampoline_start)
ap_trampoline_end:
.code64
.section .text
.global aether_ap_wake
.global aether_ap_spurious
aether_ap_wake:
pushq %rax
movabsq $aether_ap_lapic_eoi,%rax
movq (%rax),%rax
movl $0,(%rax)
popq %rax
iretq
aether_ap_spurious:
iretq
