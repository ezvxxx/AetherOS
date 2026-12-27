.section .text
.global _start
_start:
    mov $2, %eax
    lea filename(%rip), %rdi
    mov $0x2c2, %esi
    mov $0644, %edx
    int $0x81
    test %rax, %rax
    js fail
    mov %rax, %r12
    mov $1, %eax
    mov %r12, %rdi
    lea message(%rip), %rsi
    mov $4, %edx
    int $0x81
    cmp $4, %rax
    jne fail
    mov $8, %eax
    mov %r12, %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x81
    test %rax, %rax
    jne fail
    mov $0, %eax
    mov %r12, %rdi
    lea buffer(%rip), %rsi
    mov $4, %edx
    int $0x81
    cmp $4, %rax
    jne fail
    cmpl $0x74736574, buffer(%rip)
    jne fail
    mov $3, %eax
    mov %r12, %rdi
    int $0x81
    test %rax, %rax
    jne fail
    mov $87, %eax
    lea filename(%rip), %rdi
    int $0x81
    test %rax, %rax
    jne fail
    mov $1, %eax
    mov $1, %edi
    lea success(%rip), %rsi
    mov $(success_end-success), %edx
    int $0x81
    xor %edi, %edi
    jmp finish
fail:
    mov $1, %edi
finish:
    mov $60, %eax
    int $0x81
1:  jmp 1b
.section .rodata
filename: .asciz "/AETHERPT.TMP"
message: .ascii "test"
success: .ascii "POSIX file test passed\n"
success_end:
.section .bss
buffer: .skip 4
