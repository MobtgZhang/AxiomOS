.option push
.option arch, +d
.text
.global axiom_probe_fp_seed
axiom_probe_fp_seed:
    fmv.d.x ft0, a0
    ret
.global axiom_probe_fp_read
axiom_probe_fp_read:
    fmv.x.d a0, ft0
    ret
.option pop
.section .note.GNU-stack,"",@progbits
