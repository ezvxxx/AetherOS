ENTRY(_start)

PHDRS
{
    text PT_LOAD FLAGS(5);   /* user read + execute */
    rodata PT_LOAD FLAGS(4); /* user read-only */
    data PT_LOAD FLAGS(6);   /* user read + write */
}

SECTIONS
{
    . = 0x0000008000000000;
    .text : ALIGN(4096) { *(.text .text.*) } :text
    .rodata : ALIGN(4096) { *(.rodata .rodata.*) } :rodata
    .data : ALIGN(4096) { *(.data .data.*) } :data
    .bss (NOLOAD) : ALIGN(4096) { *(COMMON) *(.bss .bss.*) } :data
    /DISCARD/ : { *(.eh_frame) *(.note .note.*) *(.comment) }
}
