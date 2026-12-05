.text
.global axiom_probe_fp_seed
axiom_probe_fp_seed:
    movq %rcx, %xmm0
    punpcklqdq %xmm0, %xmm0
    ret
.global axiom_probe_fp_read
axiom_probe_fp_read:
    movq %xmm0, %rax
    movhlps %xmm0, %xmm1
    movq %xmm1, %rdx
    cmp %rdx, %rax
    je 1f
    mov $-1, %rax
1:  ret
.section .note.GNU-stack,"",@progbits
