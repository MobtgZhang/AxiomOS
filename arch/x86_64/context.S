.text
.global axiom_enable_kernel_irqs
axiom_enable_kernel_irqs:
    sti
    ret
.macro save_kernel_switch
    push %rbx
    push %rbp
    push %rdi
    push %rsi
    push %r12
    push %r13
    push %r14
    push %r15
    mov %rsp, (%rcx)
.endm
.global axiom_switch_kernel
axiom_switch_kernel:
    save_kernel_switch
    mov %rdx, %rsp
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rsi
    pop %rdi
    pop %rbp
    pop %rbx
    ret
.global axiom_start_kernel
axiom_start_kernel:
    save_kernel_switch
    mov %rdx, %rsp
    sub $32, %rsp
    call *%r8
    jmp axiom_halt
.global axiom_mmu_flush_local
axiom_mmu_flush_local:
    mov %cr3, %rax
    mov %rax, %cr3
    ret
.global axiom_enable_nx
axiom_enable_nx:
    mov $0xc0000080, %ecx
    rdmsr
    or $0x800, %eax
    wrmsr
    mov %cr0, %rax
    or $0x10000, %rax
    mov %rax, %cr0
    ret
.global axiom_load_tables
axiom_load_tables:
    lgdt (%rcx)
    lidt (%rdx)
    pushq $8
    lea 1f(%rip), %rax
    push %rax
    lretq
1:  mov $16, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %ss
    mov %ax, %gs
    mov $0xc0000101, %ecx
    mov %r8, %rdx
    shr $32, %rdx
    mov %r8d, %eax
    wrmsr
    inc %ecx
    xor %eax, %eax
    xor %edx, %edx
    wrmsr
    mov $40, %ax
    ltr %ax
    mov %cr0, %rax
    or $8, %rax
    mov %rax, %cr0
    ret
.global axiom_context_bind
axiom_context_bind:
    mov %rcx, %rax
    mov %rcx, %rdx
    shr $32, %rdx
    mov $0xc0000101, %ecx
    wrmsr
    ret
.global axiom_context_cpu
axiom_context_cpu:
    mov %gs:16, %rax
    ret
.global axiom_apic_base
axiom_apic_base:
    mov $0x1b, %ecx
    rdmsr
    shl $32, %rdx
    or %rdx, %rax
    ret
.global axiom_mask_pic
axiom_mask_pic:
    mov $0xff, %al
    outb %al, $0x21
    outb %al, $0xa1
    ret
.global axiom_enter_user
axiom_enter_user:
    push %rbx
    push %rbp
    push %rdi
    push %rsi
    push %r12
    push %r13
    push %r14
    push %r15
    mov %rsp, %gs:0
    swapgs
    mov $27, %ax
    mov %ax, %ds
    mov %ax, %es
    test %r8, %r8
    jnz axiom_resume_user
    sub $40, %rdx
    pushq $27
    push %rdx
    pushq $0x202
    pushq $35
    push %rcx
    xor %eax, %eax
    mov %r9, %rcx
    xor %edx, %edx
    xor %ebx, %ebx
    xor %ebp, %ebp
    xor %edi, %edi
    xor %esi, %esi
    xor %r8d, %r8d
    xor %r9d, %r9d
    xor %r10d, %r10d
    xor %r11d, %r11d
    xor %r12d, %r12d
    xor %r13d, %r13d
    xor %r14d, %r14d
    xor %r15d, %r15d
    iretq
axiom_resume_user:
    cld
    swapgs
    mov %gs:8, %rsp
    sub $160, %rsp
    mov %rsp, %rdi
    mov %r8, %rsi
    mov $20, %ecx
    rep movsq
    jmp axiom_restore_user_swap
.global axiom_set_user_return
axiom_set_user_return:
    mov %rdx, 112(%rcx)
    ret
.global axiom_leave_user
axiom_leave_user:
    mov %gs:0, %rsp
    mov %rcx, %rax
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rsi
    pop %rdi
    pop %rbp
    pop %rbx
    ret
.macro axiom_save_user
    cld
    push %rax
    push %rcx
    push %rdx
    push %rbx
    push %rbp
    push %rsi
    push %rdi
    push %r8
    push %r9
    push %r10
    push %r11
    push %r12
    push %r13
    push %r14
    push %r15
.endm
.global axiom_timer_interrupt
axiom_timer_interrupt:
    cld
    testb $3, 8(%rsp)
    jz axiom_nested_timer_interrupt
    swapgs
    axiom_save_user
    mov %rsp, %rcx
    mov $160, %edx
    sub $32, %rsp
    call axiom_user_tick
    jmp axiom_halt
.macro axiom_kernel_irq handler
    axiom_save_user
    mov %rsp, %r12
    and $-16, %rsp
    sub $32, %rsp
    call \handler
    mov %r12, %rsp
    jmp axiom_restore_user
.endm
axiom_nested_timer_interrupt:
    axiom_kernel_irq axiom_kernel_tick
.global axiom_shootdown_interrupt
axiom_shootdown_interrupt:
    push %rax
    movabs $0xfee000b0, %rax
    movl $0, (%rax)
    pop %rax
    testb $3, 8(%rsp)
    jz axiom_spurious_interrupt
    swapgs
    axiom_save_user
    mov %rsp, %rcx
    mov $160, %edx
    and $-16, %rsp
    sub $32, %rsp
    call axiom_user_shootdown
    jmp axiom_halt
.global axiom_block_interrupt
axiom_block_interrupt:
    cld
    testb $3, 8(%rsp)
    jnz axiom_block_user_interrupt
    axiom_kernel_irq axiom_pci_queue_irq
axiom_block_user_interrupt:
    swapgs
    axiom_save_user
    mov %rsp, %r12
    and $-16, %rsp
    sub $32, %rsp
    call axiom_pci_queue_irq
    test %rax, %rax
    jnz axiom_block_reschedule
    mov %r12, %rsp
    jmp axiom_restore_user_swap
axiom_block_reschedule:
    mov %r12, %rcx
    mov $160, %edx
    call axiom_user_block_ready
    jmp axiom_halt
.global axiom_block_wait_window
axiom_block_wait_window:
    sti
    pause
    cli
    ret
.global axiom_idle_irq
axiom_idle_irq:
    sti
    hlt
    cli
    ret
.global axiom_spurious_interrupt
axiom_spurious_interrupt:
    iretq
.global axiom_syscall_stub
axiom_syscall_stub:
    cld
    swapgs
    axiom_save_user
    mov %rdx, %r9
    mov %rsi, %r8
    mov %rdi, %rdx
    mov %rax, %rcx
    sub $32, %rsp
    call axiom_user_dispatch
    movabs $0x8000000000000000, %r11
    cmp %r11, %rax
    je axiom_park_syscall
    mov %rax, 144(%rsp)
    add $32, %rsp
axiom_restore_user_swap:
    swapgs
axiom_restore_user:
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r11
    pop %r10
    pop %r9
    pop %r8
    pop %rdi
    pop %rsi
    pop %rbp
    pop %rbx
    pop %rdx
    pop %rcx
    pop %rax
    iretq
axiom_park_syscall:
    movq $0, 144(%rsp)
    lea 32(%rsp), %rcx
    mov $160, %edx
    call axiom_user_park
    jmp axiom_halt
.global axiom_device_fault_stub
axiom_device_fault_stub:
    cld
    testb $3, 8(%rsp)
    jz axiom_fault_stub
    swapgs
    xor %ecx, %ecx
    mov $7, %edx
    and $-16, %rsp
    sub $32, %rsp
    call axiom_user_fault
    jmp axiom_halt
.global axiom_page_fault_stub
axiom_page_fault_stub:
    cld
    testb $3, 16(%rsp)
    jz axiom_fault_stub
    swapgs
    axiom_save_user
    mov %rsp, %r12
    mov %cr2, %rcx
    mov 120(%rsp), %rdx
    and $-16, %rsp
    sub $32, %rsp
    call axiom_user_memory_fault
    mov %r12, %rsp
    lea 112(%rsp), %rsi
    lea 120(%rsp), %rdi
    mov $15, %ecx
    std
    rep movsq
    cld
    add $8, %rsp
    test %rax, %rax
    jnz axiom_park_fault
    jmp axiom_restore_user_swap
axiom_park_fault:
    mov %rsp, %rcx
    mov $160, %edx
    and $-16, %rsp
    sub $32, %rsp
    call axiom_user_park
    jmp axiom_halt
.global axiom_fault_stub
axiom_fault_stub:
    and $-16, %rsp
    sub $32, %rsp
    call axiom_kernel_fault
    jmp axiom_halt
.section .note.GNU-stack,"",@progbits
