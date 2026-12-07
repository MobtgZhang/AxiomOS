.option norelax
.text
.global axiom_enable_kernel_irqs
axiom_enable_kernel_irqs:
    csrsi sstatus, 2
    ret
.macro save_kernel_switch
    addi sp, sp, -112
    sd ra, 0(sp)
    sd s0, 8(sp)
    sd s1, 16(sp)
    sd s2, 24(sp)
    sd s3, 32(sp)
    sd s4, 40(sp)
    sd s5, 48(sp)
    sd s6, 56(sp)
    sd s7, 64(sp)
    sd s8, 72(sp)
    sd s9, 80(sp)
    sd s10, 88(sp)
    sd s11, 96(sp)
    sd sp, 0(a0)
.endm
.global axiom_switch_kernel
axiom_switch_kernel:
    save_kernel_switch
    mv sp, a1
    ld ra, 0(sp)
    ld s0, 8(sp)
    ld s1, 16(sp)
    ld s2, 24(sp)
    ld s3, 32(sp)
    ld s4, 40(sp)
    ld s5, 48(sp)
    ld s6, 56(sp)
    ld s7, 64(sp)
    ld s8, 72(sp)
    ld s9, 80(sp)
    ld s10, 88(sp)
    ld s11, 96(sp)
    addi sp, sp, 112
    ret
.global axiom_start_kernel
axiom_start_kernel:
    save_kernel_switch
    mv sp, a1
    jalr a2
    tail axiom_halt
.global axiom_mmu_flush_local
axiom_mmu_flush_local:
    sfence.vma
    ret
.global axiom_switch_root
axiom_switch_root:
    srli a0, a0, 12
    li t0, 9
    slli t0, t0, 60
    or a0, a0, t0
    csrw satp, a0
    sfence.vma
    fence.i
    ret
.global axiom_context_setup
axiom_context_setup:
    la t0, axiom_trap
    csrw stvec, t0
    csrw sscratch, zero
    csrw sie, zero
    mv tp, a0
    ret
.global axiom_context_bind
axiom_context_bind:
    mv tp, a0
    ret
.global axiom_context_cpu
axiom_context_cpu:
    ld a0, 16(tp)
    ret
.global axiom_set_timer
axiom_set_timer:
    li a7, 0x54494d45
    li a6, 0
    ecall
    ret
.global axiom_mask_timer
axiom_mask_timer:
    li t0, 32
    beqz a0, 1f
    csrs sie, t0
    ret
1:  csrc sie, t0
    ret
.global axiom_plic_enable_external
axiom_plic_enable_external:
    li t0, 512
    csrs sie, t0
    ret
.global axiom_enable_software_irq
axiom_enable_software_irq:
    csrci sip, 2
    csrsi sie, 2
    ret
.global axiom_sbi_send_ipi
axiom_sbi_send_ipi:
    mv a1, a0
    li a0, 1
    li a6, 0
    li a7, 0x735049
    ecall
    ret
.global axiom_block_wait_window
axiom_block_wait_window:
    li t1, 32
    csrrc t0, sie, t1
    csrsi sstatus, 2
    nop
    csrci sstatus, 2
    csrw sie, t0
    ret
.global axiom_idle_irq
axiom_idle_irq:
    wfi
    csrsi sstatus, 2
    nop
    csrci sstatus, 2
    ret
.global axiom_enter_user
axiom_enter_user:
    addi sp, sp, -112
    sd ra, 0(sp)
    sd s0, 8(sp)
    sd s1, 16(sp)
    sd s2, 24(sp)
    sd s3, 32(sp)
    sd s4, 40(sp)
    sd s5, 48(sp)
    sd s6, 56(sp)
    sd s7, 64(sp)
    sd s8, 72(sp)
    sd s9, 80(sp)
    sd s10, 88(sp)
    sd s11, 96(sp)
    sd sp, 0(tp)
    ld t0, 8(tp)
    bnez a2, axiom_resume_user
    csrw sscratch, t0
    csrw sepc, a0
    li t0, 0xc0722
    csrc sstatus, t0
    li t0, 0x20
    csrs sstatus, t0
    mv sp, a1
    mv a0, a3
    li a1, 0
    li ra, 0
    li gp, 0
    li tp, 0
    li a2, 0
    li a3, 0
    li a4, 0
    li a5, 0
    li a6, 0
    li a7, 0
    li s0, 0
    li s1, 0
    li s2, 0
    li s3, 0
    li s4, 0
    li s5, 0
    li s6, 0
    li s7, 0
    li s8, 0
    li s9, 0
    li s10, 0
    li s11, 0
    li t0, 0
    li t1, 0
    li t2, 0
    li t3, 0
    li t4, 0
    li t5, 0
    li t6, 0
    sret
axiom_resume_user:
    addi sp, t0, -272
    mv t0, sp
    addi t1, sp, 272
1:  ld t2, 0(a2)
    sd t2, 0(t0)
    addi a2, a2, 8
    addi t0, t0, 8
    bne t0, t1, 1b
    j axiom_restore_user
.global axiom_set_user_return
axiom_set_user_return:
    sd a1, 64(a0)
    ret
.global axiom_leave_user
axiom_leave_user:
    csrw sscratch, zero
    ld sp, 0(tp)
    ld ra, 0(sp)
    ld s0, 8(sp)
    ld s1, 16(sp)
    ld s2, 24(sp)
    ld s3, 32(sp)
    ld s4, 40(sp)
    ld s5, 48(sp)
    ld s6, 56(sp)
    ld s7, 64(sp)
    ld s8, 72(sp)
    ld s9, 80(sp)
    ld s10, 88(sp)
    ld s11, 96(sp)
    addi sp, sp, 112
    ret
.balign 4
axiom_trap:
    csrrw sp, sscratch, sp
    beqz sp, axiom_kernel_exception
    addi sp, sp, -272
    sd ra, 0(sp)
    sd gp, 8(sp)
    sd tp, 16(sp)
    ld tp, 272(sp)
    sd t0, 24(sp)
    sd t1, 32(sp)
    sd t2, 40(sp)
    sd s0, 48(sp)
    sd s1, 56(sp)
    sd a0, 64(sp)
    sd a1, 72(sp)
    sd a2, 80(sp)
    sd a3, 88(sp)
    sd a4, 96(sp)
    sd a5, 104(sp)
    sd a6, 112(sp)
    sd a7, 120(sp)
    sd s2, 128(sp)
    sd s3, 136(sp)
    sd s4, 144(sp)
    sd s5, 152(sp)
    sd s6, 160(sp)
    sd s7, 168(sp)
    sd s8, 176(sp)
    sd s9, 184(sp)
    sd s10, 192(sp)
    sd s11, 200(sp)
    sd t3, 208(sp)
    sd t4, 216(sp)
    sd t5, 224(sp)
    sd t6, 232(sp)
    csrr t0, sepc
    sd t0, 240(sp)
    csrr t0, sscratch
    sd t0, 248(sp)
    csrw sscratch, zero
    csrr t0, sstatus
    sd t0, 256(sp)
    sd zero, 264(sp)
    csrr t0, scause
    li t1, 0x8000000000000005
    beq t0, t1, axiom_user_irq
    li t1, 0x8000000000000009
    beq t0, t1, axiom_user_block_irq
    li t1, 0x8000000000000001
    beq t0, t1, axiom_user_shootdown_irq
    li t1, 8
    bne t0, t1, axiom_user_abort
    mv a3, a2
    mv a2, a1
    mv a1, a0
    mv a0, a7
    call axiom_user_dispatch
    sd a0, 64(sp)
    ld t0, 240(sp)
    addi t0, t0, 4
    sd t0, 240(sp)
    li t0, 0x8000000000000000
    beq a0, t0, axiom_park_syscall
axiom_restore_user:
    ld t0, 240(sp)
    csrw sepc, t0
    ld t0, 248(sp)
    csrw sscratch, t0
    ld t0, 256(sp)
    csrw sstatus, t0
    ld ra, 0(sp)
    ld gp, 8(sp)
    ld tp, 16(sp)
    ld t0, 24(sp)
    ld t1, 32(sp)
    ld t2, 40(sp)
    ld s0, 48(sp)
    ld s1, 56(sp)
    ld a0, 64(sp)
    ld a1, 72(sp)
    ld a2, 80(sp)
    ld a3, 88(sp)
    ld a4, 96(sp)
    ld a5, 104(sp)
    ld a6, 112(sp)
    ld a7, 120(sp)
    ld s2, 128(sp)
    ld s3, 136(sp)
    ld s4, 144(sp)
    ld s5, 152(sp)
    ld s6, 160(sp)
    ld s7, 168(sp)
    ld s8, 176(sp)
    ld s9, 184(sp)
    ld s10, 192(sp)
    ld s11, 200(sp)
    ld t3, 208(sp)
    ld t4, 216(sp)
    ld t5, 224(sp)
    ld t6, 232(sp)
    addi sp, sp, 272
    csrrw sp, sscratch, sp
    sret
axiom_park_syscall:
    sd zero, 64(sp)
    mv a0, sp
    li a1, 272
    call axiom_user_park
    tail axiom_halt
axiom_user_block_irq:
    call axiom_riscv_block_irq
    bnez a0, axiom_block_reschedule
    j axiom_restore_user
axiom_block_reschedule:
    mv a0, sp
    li a1, 272
    call axiom_user_block_ready
    tail axiom_halt
axiom_user_shootdown_irq:
    csrci sip, 2
    mv a0, sp
    li a1, 272
    call axiom_user_shootdown
    tail axiom_halt
axiom_user_irq:
    mv a0, sp
    li a1, 272
    call axiom_user_tick
    tail axiom_halt
axiom_user_abort:
    csrr a0, stval
    csrr a1, scause
    call axiom_user_memory_fault
    beqz a0, axiom_restore_user
    mv a0, sp
    li a1, 272
    call axiom_user_park
    tail axiom_halt
axiom_kernel_exception:
    csrrw sp, sscratch, sp
    addi sp, sp, -160
    sd ra, 0(sp)
    sd t0, 8(sp)
    sd t1, 16(sp)
    csrr t0, scause
    li t1, 0x8000000000000005
    beq t0, t1, axiom_kernel_irq_save
    li t1, 0x8000000000000001
    beq t0, t1, axiom_kernel_shootdown_irq
    li t1, 0x8000000000000009
    bne t0, t1, axiom_kernel_abort
axiom_kernel_irq_save:
    sd t2, 24(sp)
    sd t3, 32(sp)
    sd t4, 40(sp)
    sd t5, 48(sp)
    sd t6, 56(sp)
    sd a0, 64(sp)
    sd a1, 72(sp)
    sd a2, 80(sp)
    sd a3, 88(sp)
    sd a4, 96(sp)
    sd a5, 104(sp)
    sd a6, 112(sp)
    sd a7, 120(sp)
    csrr t2, sepc
    sd t2, 128(sp)
    csrr t2, sstatus
    sd t2, 136(sp)
    li t1, 0x8000000000000005
    beq t0, t1, axiom_kernel_timer
    call axiom_riscv_block_irq
    j axiom_kernel_irq_restore
axiom_kernel_timer:
    call axiom_kernel_tick
axiom_kernel_irq_restore:
    ld t2, 128(sp)
    csrw sepc, t2
    ld t2, 136(sp)
    csrw sstatus, t2
    ld a7, 120(sp)
    ld a6, 112(sp)
    ld a5, 104(sp)
    ld a4, 96(sp)
    ld a3, 88(sp)
    ld a2, 80(sp)
    ld a1, 72(sp)
    ld a0, 64(sp)
    ld t6, 56(sp)
    ld t5, 48(sp)
    ld t4, 40(sp)
    ld t3, 32(sp)
    ld t2, 24(sp)
    j axiom_return_kernel_irq
axiom_kernel_shootdown_irq:
    csrci sip, 2
    j axiom_return_kernel_irq
axiom_return_kernel_irq:
    ld t1, 16(sp)
    ld t0, 8(sp)
    ld ra, 0(sp)
    addi sp, sp, 160
    sret
axiom_kernel_abort:
    li t1, 2
    bne t0, t1, 1f
    csrr t0, sepc
    lla t1, axiom_test_double
    bne t0, t1, 1f
    lla t0, axiom_no_double
    csrw sepc, t0
    j axiom_return_kernel_irq
1:
    call axiom_kernel_fault
    tail axiom_halt
.section .note.GNU-stack,"",@progbits
