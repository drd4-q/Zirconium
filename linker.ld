ENTRY(_start)

SECTIONS
{
    /* OVMF reserves ACPI NVS in the 8-9 MiB range. Limine needs one
       contiguous usable range for the entire ELF, including BSS. */
    . = 10M;

    .multiboot : ALIGN(4)
    {
        KEEP(*(.multiboot))
    }

    .text : ALIGN(4K)
    {
        *(.text .text.*)
    }

    __exec_end = .;
    .rodata : ALIGN(4K)
    {
        *(.rodata)
    }

    .data : ALIGN(4K)
    {
        *(.data)
    }

    .bss : ALIGN(4K)
    {
        __bss_start = .;
        *(COMMON)
        *(.bss)
        __bss_end = .;
    }

    __kernel_start = ADDR(.multiboot);
    .stack (NOLOAD) : ALIGN(16)
    {
        __stack_bottom = .;
        . += 16384;
        __stack_top = .;
    }

    __kernel_end = __stack_top;
    ASSERT(__kernel_end <= 48M, "Kernel overlaps embedded user images")

    /DISCARD/ :
    {
        *(.eh_frame)
        *(.comment)
        *(.note*)
        *(.note.GNU-stack)
    }
}
