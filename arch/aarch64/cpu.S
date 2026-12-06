.text
#ifdef AXIOM_LOADER
.globl efi_entry
efi_entry:
    b axiom_efi_main
#endif
.globl axiom_disable_interrupts
axiom_disable_interrupts:
    msr daifset, #15
    ret
.globl axiom_mask_interrupts
axiom_mask_interrupts:
    mrs x1, daif
    msr daifset, #2
    tst x1, #0x80
    cset x1, eq
    str x1, [x0]
    ret
.globl axiom_restore_interrupts
axiom_restore_interrupts:
    cbz x0, 1f
    msr daifclr, #2
    isb
    ret
1:  msr daifset, #2
    ret
.globl axiom_halt
axiom_halt:
    msr daifset, #15
1:  wfi
    b 1b
.globl axiom_pause
axiom_pause:
    yield
    ret
.globl axiom_handoff
axiom_handoff:
    mov x3, x0
    mov x0, x1
    mov sp, x2
    blr x3
    b axiom_halt
.globl axiom_sync_code
axiom_sync_code:
    mrs x2, ctr_el0
    ubfx x3, x2, #16, #4
    mov x4, #4
    lsl x3, x4, x3
    add x1, x0, x1
    sub x4, x3, #1
    bic x4, x0, x4
1:  dc cvau, x4
    add x4, x4, x3
    cmp x4, x1
    b.lo 1b
    dsb ish
    and x2, x2, #15
    mov x3, #4
    lsl x3, x3, x2
    sub x4, x3, #1
    bic x4, x0, x4
2:  ic ivau, x4
    add x4, x4, x3
    cmp x4, x1
    b.lo 2b
    dsb ish
    isb
    ret
.globl axiom_exchange
axiom_exchange:
1:  ldaxr w2, [x0]
    stxr w3, w1, [x0]
    cbnz w3, 1b
    mov w0, w2
    ret
.globl axiom_release
axiom_release:
    stlr wzr, [x0]
    ret
.globl axiom_cas
axiom_cas:
1:  ldaxr w3, [x0]
    cmp w3, w1
    b.ne 2f
    stlxr w4, w2, [x0]
    cbnz w4, 1b
2:  mov w0, w3
    ret
.globl axiom_fetch_add
axiom_fetch_add:
1:  ldaxr w3, [x0]
    add w4, w3, w1
    stlxr w5, w4, [x0]
    cbnz w5, 1b
    mov w0, w3
    ret
.section .note.GNU-stack,"",@progbits

.text
.global axiom_fence
.global axiom_io_fence
axiom_io_fence:
axiom_fence:
    dsb sy
    ret

.text
.global axiom_ticks
axiom_ticks:
    mrs x0, cntvct_el0
    ret

.global axiom_counter_frequency
axiom_counter_frequency:
    mrs x0, cntfrq_el0
    ret
