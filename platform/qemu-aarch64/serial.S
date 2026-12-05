.text
.globl axiom_serial_put
axiom_serial_put:
    mov x1, #0x9000000
1:  ldr w2, [x1, #0x18]
    tbnz w2, #5, 1b
    str w0, [x1]
    ret
.globl axiom_serial_try_get
axiom_serial_try_get:
    mov x1, #0x9000000
    ldr w2, [x1, #0x18]
    tbnz w2, #4, 2f
    ldr w0, [x1]
    and w0, w0, #0xff
    ret
2:  mov w0, #256
    ret
.section .note.GNU-stack,"",@progbits
