.option push
.option arch, +d
.text
.global axiom_extended_enable
axiom_extended_enable:
    li t0, 0x6000
    csrs sstatus, t0
    csrr a0, sstatus
    and a0, a0, t0
    beqz a0, 1f
.global axiom_test_double
axiom_test_double:
    fmv.d.x f0, zero
1:  ret
.global axiom_no_double
axiom_no_double:
    li a0, 0
    ret
.global axiom_extended_init
axiom_extended_init:
    ret
.macro extended_regs operation
    .set displacement, 0
    .irp reg,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        \operation f\reg, displacement(a0)
        .set displacement, displacement+8
    .endr
.endm
.global axiom_extended_save
axiom_extended_save:
    extended_regs fsd
    frcsr t0
    sd t0, 256(a0)
    ret
.global axiom_extended_restore
axiom_extended_restore:
    extended_regs fld
    ld t0, 256(a0)
    fscsr t0
    ret
.option pop
.section .note.GNU-stack,"",@progbits
