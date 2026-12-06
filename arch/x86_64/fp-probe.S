.text
.macro check_avx baseline
    push %rbx
    mov $1, %eax
    cpuid
    pop %rbx
    and $0x18000000, %ecx
    cmp $0x18000000, %ecx
    jne \baseline
    xor %ecx, %ecx
    xgetbv
    and $6, %eax
    cmp $6, %eax
    jne \baseline
.endm
.global axiom_probe_fp_seed
axiom_probe_fp_seed:
    mov %rcx, %r8
    check_avx 1f
    vmovq %r8, %xmm0
    vpunpcklqdq %xmm0, %xmm0, %xmm0
    vinsertf128 $1, %xmm0, %ymm0, %ymm0
    ret
1:  movq %r8, %xmm0
    punpcklqdq %xmm0, %xmm0
    ret
.global axiom_probe_fp_read
axiom_probe_fp_read:
    check_avx 2f
    vextractf128 $1, %ymm0, %xmm1
    movq %xmm0, %rax
    movq %xmm1, %rdx
    cmp %rdx, %rax
    jne 3f
    movhlps %xmm1, %xmm1
    movq %xmm1, %rdx
    cmp %rdx, %rax
    jne 3f
2:
    movq %xmm0, %rax
    movhlps %xmm0, %xmm1
    movq %xmm1, %rdx
    cmp %rdx, %rax
    je 1f
3:  mov $-1, %rax
1:  ret
.section .note.GNU-stack,"",@progbits
