.text
.global axiom_probe_fp_seed
axiom_probe_fp_seed:
    dup v0.2d, x0
    ret
.global axiom_probe_fp_read
axiom_probe_fp_read:
    umov x0, v0.d[0]
    umov x1, v0.d[1]
    cmp x0, x1
    csinv x0, x0, xzr, eq
    ret
.section .note.GNU-stack,"",@progbits
