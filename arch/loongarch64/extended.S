.text
.global axiom_extended_enable
axiom_extended_enable:
    li.w $t0, 2
    cpucfg $t0, $t0
    andi $t0, $t0, 7
    li.w $t1, 7
    bne $t0, $t1, 1f
    li.w $a0, 1
    li.w $t0, 1
    csrwr $t0, 0x2
    jr $ra
1:  move $a0, $zero
    jr $ra
.global axiom_extended_init
axiom_extended_init:
    jr $ra
.macro extended_regs operation
    .set displacement, 0
    .irp reg,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        \operation $f\reg, $a0, displacement
        .set displacement, displacement+8
    .endr
.endm
.macro condition_regs operation
    .set displacement, 264
    .irp reg,0,1,2,3,4,5,6,7
        .ifc \operation,save
            movcf2gr $t0, $fcc\reg
            st.b $t0, $a0, displacement
        .else
            ld.bu $t0, $a0, displacement
            movgr2cf $fcc\reg, $t0
        .endif
        .set displacement, displacement+1
    .endr
.endm
.global axiom_extended_save
axiom_extended_save:
    extended_regs fst.d
    movfcsr2gr $t0, $fcsr0
    st.w $t0, $a0, 256
    condition_regs save
    jr $ra
.global axiom_extended_restore
axiom_extended_restore:
    extended_regs fld.d
    ld.w $t0, $a0, 256
    movgr2fcsr $fcsr0, $t0
    condition_regs restore
    jr $ra
.section .note.GNU-stack,"",@progbits
