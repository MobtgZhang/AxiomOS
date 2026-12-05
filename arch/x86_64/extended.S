.text
.global axiom_extended_enable
axiom_extended_enable:
    mov %cr0, %rax
    and $-13, %rax
    or $0x22, %rax
    mov %rax, %cr0
    mov %cr4, %rax
    and $~(1 << 18), %rax
    or $0x600, %rax
    mov %rax, %cr4
    mov $1, %eax
    ret
.global axiom_extended_init
axiom_extended_init:
    movw $0x037f, (%rcx)
    movl $0x1f80, 24(%rcx)
    ret
.global axiom_extended_save
axiom_extended_save:
    fxsave64 (%rcx)
    ret
.global axiom_extended_restore
axiom_extended_restore:
    fxrstor64 (%rcx)
    ret
.section .note.GNU-stack,"",@progbits
