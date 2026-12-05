.text
.global axiom_probe_fp_seed
axiom_probe_fp_seed:
    movgr2fr.d $f0, $a0
    jr $ra
.global axiom_probe_fp_read
axiom_probe_fp_read:
    movfr2gr.d $a0, $f0
    jr $ra
.section .note.GNU-stack,"",@progbits
