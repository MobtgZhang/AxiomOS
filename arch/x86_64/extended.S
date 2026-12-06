.text
.global axiom_extended_enable
axiom_extended_enable:
    push %rbx
    mov %rcx, %r10
    mov %cr0, %rax
    and $-13, %rax
    or $0x22, %rax
    mov %rax, %cr0
    mov %cr4, %rax
    and $~(1 << 18), %rax
    or $0x600, %rax
    mov %rax, %cr4
    mov $1, %r8d
    test %r10, %r10
    jnz 1f
    cmpb $2, axiom_xsave_mode(%rip)
    jne 3f
1:  mov $1, %eax
    cpuid
    and $0x14000000, %ecx
    cmp $0x14000000, %ecx
    jne 3f
    mov $0x0d, %eax
    xor %ecx, %ecx
    cpuid
    and $7, %eax
    cmp $7, %eax
    jne 3f
    mov $0x0d, %eax
    mov $2, %ecx
    cpuid
    cmp $256, %eax
    jne 3f
    cmp $576, %ebx
    jne 3f
    mov %cr4, %rax
    bts $18, %rax
    mov %rax, %cr4
    xor %ecx, %ecx
    xor %edx, %edx
    mov $7, %eax
    xsetbv
    mov $2, %r8d
3:  test %r10, %r10
    jz 4f
    mov %r8b, axiom_xsave_mode(%rip)
    jmp 5f
4:  cmp axiom_xsave_mode(%rip), %r8b
    je 5f
    xor %r8d, %r8d
5:  mov %r8d, %eax
    pop %rbx
    ret
.global axiom_extended_init
axiom_extended_init:
    movw $0x037f, (%rcx)
    movl $0x1f80, 24(%rcx)
    ret
.global axiom_extended_save
axiom_extended_save:
    cmpb $2, axiom_xsave_mode(%rip)
    jne 1f
    mov $7, %eax
    xor %edx, %edx
    xsave64 (%rcx)
    ret
1:
    fxsave64 (%rcx)
    ret
.global axiom_extended_restore
axiom_extended_restore:
    cmpb $2, axiom_xsave_mode(%rip)
    jne 1f
    mov $7, %eax
    xor %edx, %edx
    xrstor64 (%rcx)
    ret
1:
    fxrstor64 (%rcx)
    ret
.bss
axiom_xsave_mode:
    .zero 1
.section .note.GNU-stack,"",@progbits
