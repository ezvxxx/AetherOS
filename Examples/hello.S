.section .text
.global _start
.type _start,@function
_start:
    mov $1, %eax
    lea message(%rip), %rdi
    mov $(message_end - message), %esi
    int $0x80

    mov $3, %eax
    xor %edi, %edi
    int $0x80
1:
    jmp 1b

.section .rodata
message:
    .ascii "Hello from a user-mode ELF process!\n"
message_end:
