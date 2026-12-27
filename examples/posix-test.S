.section .text
.global _start
.type _start,@function
_start:
    mov $39, %eax
    int $0x81
    test %rax, %rax
    jle fail
    mov $228, %eax
    mov $1, %edi
    lea timestamp(%rip), %rsi
    int $0x81
    test %rax, %rax
    jne fail
    mov $1, %eax
    mov $1, %edi
    lea message(%rip), %rsi
    mov $(message_end-message), %edx
    int $0x81
    cmp $(message_end-message), %rax
    jne fail
    mov $9999, %eax
    int $0x81
    cmp $-38, %rax
    jne fail
    mov $60, %eax
    xor %edi, %edi
    int $0x81
fail:
    mov $60, %eax
    mov $1, %edi
    int $0x81
1:  jmp 1b
.section .rodata
message: .ascii "POSIX test passed\n"
message_end:
.section .bss
.balign 8
timestamp: .skip 16
