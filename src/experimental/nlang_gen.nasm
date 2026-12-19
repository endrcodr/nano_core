; nlang_gen.nasm - Phase 3 of the Nano pipeline (flags -> x64 NASM text) and the pipeline driver.
; Included by nlang_compiler.nasm after nlang_writer.nasm and nlang_flags.nasm.
;
; Phase 3 is a straight translation, one flag at a time, with no shortcuts and no optimizing. It writes the
; same text the old single-pass compiler wrote with --no-opt (byte for byte), so Phase 4 (the peephole passes in
; the writer, which match on that text) works on it unchanged.
;
; Temporaries are never stored: every temporary of Phase 1 is used exactly once, so it is written where it is used
; (the expression tree is rebuilt from the records, left operand first, push/pop around the right one).
; Anything unexpected (a temporary used twice, too many parameters ...) makes Phase 3 give up before the output
; is used, and the driver falls back to the old compiler (which also words every error message).
;
; Written by an AI. An experienced human must review it before it is trusted (see the README).

P3_BLK_MAX  equ 128
P3_MOD_NOINIT equ 0x10          ; DECL: no initial value was written (mods bit 4)
P3_MOD_EXPRFIRST equ 0x20       ; DECL: untyped  var x = value : the value's code comes before the declaration (mods bit 5)

section .bss
    p3_tdef     resd FL_MAX     ; temporary -> index of its record + 1
    p3_tuse     resb FL_MAX     ; temporary -> times it is used
    p3_site     resd 1          ; call sites so far (numbered in the order the old compiler met them)
    p3_chain    resd 1          ; if / loop chains so far
    p3_bch      resq 1          ; the BCHAIN record being written
    p3_bi       resd 1
    p3_acc      resb 1          ; the bin accumulator already holds the chain so far
    p3_sp       resq 1          ; stack pointer to go back to when giving up
    p3_depth    resd 1
    p3_blk      resb P3_BLK_MAX * 16    ; +0 chain, +4 k, +8 kind (1 if, 2 else, 3 loop, 4 def)
    p3_cur      resb 64         ; stand-in for the old compiler's function record (name pointer, length) while a def is written
    p3_cp       resd FNT_MAX * 8    ; def -> the symbols of its parameters
    p3_forvar   resd 1              ; the symbol of the for loop being written
    p3_frec     resb 256        ; stand-in for the callee's record: +16 id, +20 parameters, +32 + 16 * i parameter names
    p3_active   resb 1              ; 1 while Phase 3 writes (the old label writer then asks the new symbol table)
    p3_names    resb 8          ; names declared at top level (the summary line)
section .text

; ---- giving up ---------------------------------------------------------------------------------------------------------------------
p3_bail:
    mov  rsp, [p3_sp]
    mov  qword [cur_fn], 0
    mov  dword [cur_fn_id], 0
    mov  byte [cur_class], 0
    mov  eax, 1
    jmp  p3_leave

p3_leave:
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rbp
    pop  rdi
    pop  rsi
    pop  rbx
    ret

; ---- pass A: uses and definitions of temporaries -------------------------------------------------------------------------------
; in: RAX = operand.  A temporary must be defined before it is used, and used once.
p3_use:
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_TEMP
    jne  .no
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  p3_bail
    lea  rdx, [p3_tdef]
    cmp  dword [rdx + rax*4], 0
    je   p3_bail
    lea  rdx, [p3_tuse]
    cmp  byte [rdx + rax], 0
    jne  p3_bail
    mov  byte [rdx + rax], 1
.no:
    ret

; in: RAX = operand, EDX = record index.  A temporary is defined once.
p3_define:
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_TEMP
    jne  .no
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  p3_bail
    lea  rcx, [p3_tdef]
    cmp  dword [rcx + rax*4], 0
    jne  p3_bail
    inc  edx
    mov  [rcx + rax*4], edx
.no:
    ret

; every operand that is used must be a variable, a number or a temporary (not a function / nothing)
p3_scan:
    xor  r12d, r12d             ; the record
    mov  r13d, [fl_n]
    ; clear the tables
    lea  rdi, [p3_tdef]
    mov  ecx, FL_MAX
    xor  eax, eax
    rep  stosd
    lea  rdi, [p3_tuse]
    mov  ecx, FL_MAX
    rep  stosb
.rec:
    cmp  r12d, r13d
    jae  .check
    mov  eax, r12d
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .move
    cmp  eax, OP_ADD
    jb   .other
    cmp  eax, OP_MOD
    jbe  .bin
    cmp  eax, OP_IF
    je   .cond
    cmp  eax, OP_ELIF
    je   .cond
    cmp  eax, OP_WHILE
    je   .cond
    cmp  eax, OP_UNTIL
    je   .cond
    cmp  eax, OP_RET
    je   .ret
    cmp  eax, OP_CALL
    je   .call
    cmp  eax, OP_BOOL
    je   .bool
    cmp  eax, OP_BCHAIN
    je   .bchain
    cmp  eax, OP_BTERM
    je   .bterm
    cmp  eax, OP_BSHIFT
    je   .bshift
    cmp  eax, OP_BFROM
    je   .bfrom
    cmp  eax, OP_BTONUM
    je   .bshift
    cmp  eax, OP_BSLICE
    je   .bslice
    cmp  eax, OP_BHI
    je   .bhi
    cmp  eax, OP_DEF
    je   .def
    cmp  eax, OP_ARG
    je   p3_bail                ; an ARG is only legal right behind its CALL
    cmp  eax, OP_TLEN
    je   .tlen
    cmp  eax, OP_TIDX
    je   .tlen
    cmp  eax, OP_TSET
    je   .tsetuse
    cmp  eax, OP_COUNT
    jae  p3_bail
.other:
    inc  r12d
    jmp  .rec
.tlen:                         ; a temporary holding text.length or text[i]
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 24]
    call p3_use
    jmp  .other
.bool:                          ; bool a < b: defines a temporary, reads two operands
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 16]
    call p3_use
    mov  rax, [rbx + 24]
    call p3_use
    jmp  .other
.bchain:                        ; a bin chain: defines a temporary, reads its first term
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 16]
    call p3_use
    jmp  .other
.bterm:                         ; a further term of a chain
    mov  rax, [rbx + 8]
    call p3_use
    jmp  .other
.bshift:                        ; a shifted bin: defines a temporary, reads the bin
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 16]
    call p3_use
    jmp  .other
.bfrom:                         ; bin(n)
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 16]
    call p3_use                 ; (the number may be an expression)
    jmp  .other
.bslice:                        ; b[lo:hi]: defines a temporary, reads lo (the BHI record behind it reads hi)
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 24]
    call p3_use
    jmp  .other
.bhi:
    mov  rax, [rbx + 8]
    call p3_use
    jmp  .other
.tsetuse:
    mov  rax, [rbx + 16]
    call p3_use
    jmp  .other
.move:
    mov  rax, [rbx + 8]
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 16]
    test rax, rax
    jz   p3_bail
    call p3_use
    jmp  .other
.bin:
    mov  rax, [rbx + 8]
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_VAR
    je   .compound
    mov  edx, r12d
    call p3_define
    mov  rax, [rbx + 16]
    call p3_use
    mov  rax, [rbx + 24]
    call p3_use
    jmp  .other
.compound:                      ; x += y  /  x -= y : the old form  add [v_x], rax
    movzx eax, word [rbx]
    cmp  eax, OP_ADD
    je   .cok
    cmp  eax, OP_SUB
    jne  p3_bail
.cok:
    mov  rax, [rbx + 8]
    cmp  rax, [rbx + 16]
    jne  p3_bail
    mov  rax, [rbx + 24]
    call p3_use
    jmp  .other
.cond:                          ; the operands of a condition: variables, numbers, text literals, and temporaries holding text.length / text[i]
    mov  rax, [rbx + 16]
    call p3_use
    mov  rax, [rbx + 24]
    call p3_use
    jmp  .other
.ret:
    test byte [rbx + 3], 1
    jz   .other
    mov  rax, [rbx + 8]
    call p3_use
    jmp  .other
.def:
    cmp  qword [rbx + 16], 8
    ja   p3_bail                ; the stand-in record holds 8 parameter names
    jmp  .other
.call:
    mov  rax, [rbx + 16]
    mov  edx, r12d
    call p3_define
    mov  rcx, [rbx + 24]        ; arguments
    lea  eax, [r12d + ecx]
    cmp  eax, r13d
    jae  p3_bail
    xor  edi, edi
.arg:
    cmp  rdi, rcx
    jae  .argdone
    lea  rax, [rdi + 1]
    shl  rax, 5
    cmp  word [rbx + rax], OP_ARG
    jne  p3_bail
    push rcx
    mov  rax, [rbx + rax + 8]
    call p3_use
    pop  rcx
    inc  rdi
    jmp  .arg
.argdone:
    mov  rax, [rbx + 8]         ; the function: the number of parameters has to match
    mov  rdx, 0x00FFFFFFFFFFFFFF
    and  rax, rdx
    cmp  rax, FS_ID_BASE
    jb   .ownfn
    sub  eax, FS_ID_BASE        ; an fs. function: from the table of Phase 1
    cmp  eax, 16
    jae  p3_bail
    lea  rdx, [p1_fsinfo]
    movzx eax, byte [rdx + rax*2]
    cmp  eax, ecx
    jne  p3_bail
    lea  r12d, [r12d + ecx + 1]
    jmp  .rec
.ownfn:
    imul rax, rax, FNT_SIZE
    lea  rdx, [fl_fnt]
    cmp  [rdx + rax + 12], ecx
    jne  p3_bail
    lea  r12d, [r12d + ecx + 1]
    jmp  .rec
.check:                         ; every temporary is defined and used exactly once
    xor  ecx, ecx
    mov  rdx, [fl_tmp]
.chk:
    cmp  rcx, rdx
    jae  .ok
    lea  rax, [p3_tdef]
    cmp  dword [rax + rcx*4], 0
    jne  .defd
    lea  rax, [p3_tuse]         ; a temporary Phase 2 removed: neither defined nor used
    cmp  byte [rax + rcx], 0
    jne  p3_bail
    jmp  .chn
.defd:
    lea  rax, [p3_tuse]
    cmp  byte [rax + rcx], 1
    jne  p3_bail
.chn:
    inc  rcx
    jmp  .chk
.ok:
    ret

; ---- operands ---------------------------------------------------------------------------------------------------------------------
; the label of the variable RAX (an operand): v_name, or v_name@id for a variable of a def
p3_label:
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  eax, [fl_nsym]
    jae  p3_bail
    imul rax, rax, SYM_SIZE
    lea  rdx, [fl_syms]
    add  rax, rdx
    push rax
    EMIT s_vpre
    mov  rax, [rsp]
    mov  rdx, [rax]
    mov  r8d, [rax + 8]
    call emit_bytes
    mov  rax, [rsp]
    mov  eax, [rax + 12]
    test eax, eax
    jz   .done
    push rax
    EMIT s_at
    pop  rax
    call emit_dec
.done:
    add  rsp, 8
    ret

; Code that leaves the value of operand RAX in rax.
p3_atom:
    push rbx
    mov  rbx, rax
    shr  rax, 56
    cmp  eax, KIND_IMM
    je   .imm
    cmp  eax, KIND_VAR
    je   .var
    cmp  eax, KIND_STR
    je   .str
    cmp  eax, KIND_TEMP
    jne  p3_bail
    mov  rax, rbx               ; a temporary: write its record here
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    lea  rdx, [p3_tdef]
    mov  eax, [rdx + rax*4]
    dec  eax
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .t_move
    cmp  eax, OP_CALL
    je   .t_call
    cmp  eax, OP_TLEN
    je   .t_tlen
    cmp  eax, OP_TIDX
    je   .t_tidx
    cmp  eax, OP_BOOL
    je   .t_bool
    cmp  eax, OP_BTONUM
    je   .t_bnum
    cmp  eax, OP_ADD
    jb   p3_bail
    cmp  eax, OP_MOD
    ja   p3_bail
    ; left, push, right, pop into rax / rbx, then the operation
    push rax
    mov  rax, [rbx + 16]
    call p3_atom
    EMIT s_push_rax
    mov  rax, [rbx + 24]
    call p3_atom
    EMIT s_pop_swap
    pop  rax
    cmp  eax, OP_ADD
    je   .add
    cmp  eax, OP_SUB
    je   .sub
    cmp  eax, OP_MUL
    je   .mul
    cmp  eax, OP_DIV
    je   .div
    RTCALL RT_DIV, s_call_mod
    jmp  .out
.add:
    EMIT s_add_rax_rbx
    jmp  .out
.sub:
    EMIT s_sub_rax_rbx
    jmp  .out
.mul:
    EMIT s_imul_rax_rbx
    jmp  .out
.div:
    RTCALL RT_DIV, s_call_div
    jmp  .out
.t_move:
    mov  rax, [rbx + 16]
    call p3_atom
    jmp  .out
.t_bnum:                        ; num(b)
    mov  rax, [rbx + 16]
    call p3_binval
    call write_bin_to_num
    jmp  .out
.t_bool:                        ; bool a < b : the comparison as a value (1 / 0)
    mov  rax, [rbx + 16]
    call p3_atom
    call write_mov_rbx_rax
    mov  rax, [rbx + 24]
    test rax, rax
    jnz  .b_rhs
    EMIT s_mov_rax
    xor  eax, eax
    call emit_dec
    EMIT s_nl
    jmp  .b_op
.b_rhs:
    call p3_atom
    mov  rax, [rbx + 16]
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_VAR
    jne  .b_op
    call p3_symtype
    cmp  eax, 3
    jne  .b_op
    call write_bin_eq
.b_op:
    movzx eax, byte [rbx + 2]
    test eax, eax
    jnz  .b_have
    mov  eax, CMP_NE
.b_have:
    mov  [cond_op], al
    call write_setcc
    jmp  .out
.t_tidx:                        ; text[i]
    mov  rdx, rbx
    call p3_tidx
    jmp  .out
.str:                           ; a text literal in a comparison: its characters packed into a number
    mov  rax, rbx
    call p3_litget
    cmp  qword [vd_lit_len], 8
    ja   p3_bail
    call pack_str_lit
    mov  [cmp_imm], rax
    call write_mov_rax_imm
    jmp  .out
.t_tlen:                        ; text.length
    mov  rax, [rbx + 16]
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    mov  rax, [rbx + 16]
    call p3_symtype
    mov  ecx, EX_STR_LEN
    cmp  eax, 1
    je   .tl1
    mov  ecx, EX_LSTR_LEN
    cmp  eax, 3
    jne  .tl1
    mov  ecx, EX_BIN_LEN
.tl1:
    mov  [expr_kind], cl
    mov  byte [expr_type], 0
    call write_expr
    jmp  .out
.t_call:
    mov  rax, rbx
    call p3_call
    jmp  .out
.imm:                           ; mov rax, <number>   (a negative number is written as the 64-bit unsigned value, like the old compiler)
    EMIT s_mov_rax
    mov  rax, rbx
    shl  rax, 8
    sar  rax, 8
    call emit_dec
    EMIT s_nl
    jmp  .out
.var:
    mov  rax, rbx
    call p3_symtype
    cmp  eax, 3
    je   .var_bin
    EMIT s_mov_rax_b
    mov  rax, rbx
    call p3_label
    EMIT s_rbr_nl
    jmp  .out
.var_bin:                       ; a bin: its address
    mov  rax, rbx
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    mov  byte [expr_type], 3
    mov  byte [expr_kind], EX_COPY
    call write_expr
.out:
    pop  rbx
    ret

; RAX = an argument of an fs. call (a text literal or a text variable): the code that leaves it in rax as a text builder (type lstr)
p3_textarg:
    push rbx
    mov  rbx, rax
    shr  rax, 56
    cmp  eax, KIND_STR
    je   .lit
    cmp  eax, KIND_VAR
    jne  p3_bail
    mov  rax, rbx
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    mov  rax, rbx
    call p3_symtype
    mov  byte [expr_kind], EX_COPY
    cmp  eax, 1
    je   .strv
    cmp  eax, 2
    jne  p3_bail
    mov  byte [expr_type], 2
    mov  byte [ex_type], 2
    call write_expr
    jmp  .out
.strv:
    mov  byte [expr_type], 1
    mov  byte [ex_type], 1
    call write_expr
    call write_str_to_sb
    jmp  .out
.lit:
    mov  rax, rbx
    call p3_litget
    cmp  qword [vd_lit_len], 8
    ja   .long
    call pack_str_lit
    mov  [cmp_imm], rax
    mov  byte [ex_type], 1
    call write_mov_rax_imm
    call write_str_to_sb
    jmp  .out
.long:
    mov  byte [ex_type], 2
    call write_lit_lstr
.out:
    pop  rbx
    ret

; The call whose record is at RAX (arguments are the ARG records behind it), the value comes back in rax.
; Numbered like the old compiler: the site number is taken before the arguments are written.
p3_call:
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    mov  rsi, rax
    mov  r12, [rsi + 24]        ; arguments
    mov  rax, [rsi + 8]
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    lea  ebx, [eax + 1]         ; function number
    inc  dword [p3_site]
    mov  r13d, [p3_site]
    EMIT s_push_rbx
    xor  edi, edi
.arg:
    cmp  rdi, r12
    jae  .go
    lea  rax, [rdi + 1]
    shl  rax, 5
    mov  rax, [rsi + rax + 8]
    cmp  ebx, FS_ID_BASE
    jae  .fsarg
    call p3_atom
    EMIT s_push_rax
    inc  rdi
    jmp  .arg
.fsarg:                         ; a text argument: the value, a str turned into a text builder, then copied to this call site's buffer
    push rsi
    push rdi
    push r12
    push r13
    push rbx
    call p3_textarg
    pop  rbx
    pop  r13
    pop  r12
    pop  rdi
    pop  rsi
    push rsi
    push rdi
    push r12
    push r13
    push rbx
    mov  [w_site], r13d
    mov  eax, 2
    mov  ecx, edi
    call write_arg_push
    pop  rbx
    pop  r13
    pop  r12
    pop  rdi
    pop  rsi
    inc  rdi
    jmp  .arg
.go:
    cmp  ebx, FS_ID_BASE
    jae  .fs
    cmp  ebx, FNT_BUILTIN
    ja   .builtin
    lea  r8, [p3_frec]
    mov  [r8 + 16], ebx
    mov  [r8 + 20], r12b
    lea  eax, [ebx - 1]
    imul eax, eax, FNT_SIZE
    lea  rdx, [fl_fnt]
    movzx eax, byte [rdx + rax + 17]
    mov  [r8 + 30], al          ; a class: its parameters are global, the call does not name them @id
    test eax, eax
    jnz  .cls
    xor  ecx, ecx               ; symbol
    xor  edx, edx               ; parameters found
    lea  r9, [fl_syms]
.sym:
    cmp  edx, r12d
    jae  .named
    cmp  ecx, [fl_nsym]
    jae p3_bail
    cmp  [r9 + 12], ebx
    jne  .next
    mov  rax, [r9]
    mov  r10d, [r9 + 8]
    mov  r11d, edx
    shl  r11d, 4
    add  r11, r8
    mov  [r11 + 32], rax
    mov  [r11 + 40], r10
    inc  edx
.next:
    add  r9, SYM_SIZE
    inc  ecx
    jmp  .sym
.cls:                           ; the parameters of a class: from the table the DEF filled
    xor  edx, edx
.cl:
    cmp  edx, r12d
    jae  .named
    lea  eax, [ebx - 1]
    shl  eax, 3
    add  eax, edx
    lea  r9, [p3_cp]
    mov  ecx, [r9 + rax*4]
    cmp  ecx, [fl_nsym]
    jae  p3_bail
    imul ecx, ecx, SYM_SIZE
    lea  r9, [fl_syms]
    add  r9, rcx
    mov  rax, [r9]
    mov  r10d, [r9 + 8]
    mov  r11d, edx
    shl  r11d, 4
    add  r11, r8
    mov  [r11 + 32], rax
    mov  [r11 + 40], r10
    inc  edx
    jmp  .cl
.named:
    mov  [w_site], r13d
    mov  [w_fn], r8
    mov  [w_nargs], r12d
    call write_call_emit
    EMIT s_pop_rbx
    pop  r13
    pop  r12
    pop  rdi
    pop  rsi
    pop  rbx
    ret

.fs:                            ; the old compiler's own record of the fs. function
    lea  eax, [ebx - 1 - FS_ID_BASE]
    cmp  eax, 16
    jae  p3_bail
    imul eax, eax, FN_SIZE
    lea  r8, [fs_table]
    add  r8, rax
    jmp  .named

; (the stand-ins: 63 = mem.get, 62 = mem.set; the record is the old compiler's own)
.builtin:
    lea  rdi, [p1_s_memget]
    mov  ecx, p1_s_memget_len
    cmp  ebx, FN_MEMGET + 1
    je   .bfind
    lea  rdi, [p1_s_memset]
    mov  ecx, p1_s_memset_len
    cmp  ebx, FN_MEMSET + 1
    je   .bfind
    lea  rdi, [p1_s_memclear]
    mov  ecx, p1_s_memclear_len
    cmp  ebx, FN_MEMCLEAR + 1
    je   .bfind
    lea  rdi, [p1_s_memcopy]
    mov  ecx, p1_s_memcopy_len
.bfind:
    call fs_find
    test rax, rax
    jz   p3_bail
    mov  r8, rax
    jmp  .named

; ---- for loops: like write_for_head / write_for_step of the old compiler, but the loop variable's label comes from the symbol ----------------------
p3_for_var:
    mov  eax, [p3_forvar]
    jmp  p3_label

; the target is in rax: store it, then the test at the top of the loop
p3_for_head:
    EMIT s_store_c
    LPL  s_lp_tgt
    EMIT s_store_b
    call write_loop_top
    EMIT s_mov_rax_b
    call p3_for_var
    EMIT s_rbr_nl
    EMIT s_cmp_rax_m
    LPL  s_lp_tgt
    EMIT s_rbr_nl
    EMIT s_je
    call emit_if_label_next
    EMIT s_nl
    ret

; the end of a for body: one step toward the target, then back to the test
p3_for_step:
    EMIT s_mov_rax_b
    call p3_for_var
    EMIT s_rbr_nl
    EMIT s_cmp_rax_m
    LPL  s_lp_tgt
    EMIT s_rbr_nl
    EMIT s_jl
    LPL  s_lp_up
    EMIT s_nl
    EMIT s_dec_m
    call p3_for_var
    EMIT s_rbr_nl
    call write_jmp_top
    LPL  s_lp_up
    EMIT s_lbl_end
    EMIT s_inc_m
    call p3_for_var
    EMIT s_rbr_nl
    jmp  write_jmp_top

; ---- blocks ---------------------------------------------------------------------------------------------------------------------------
; in: EAX = kind, ECX = chain, EDX = k
p3_push:
    mov  r8d, [p3_depth]
    cmp  r8d, P3_BLK_MAX
    jae  p3_bail
    shl  r8d, 4
    lea  r9, [p3_blk]
    add  r9, r8
    mov  [r9], ecx
    mov  [r9 + 4], edx
    mov  [r9 + 8], eax
    inc  dword [p3_depth]
    ret

; out: R8 = the innermost block, [cb_chain] / [cb_k] set from it
p3_top:
    mov  r8d, [p3_depth]
    test r8d, r8d
    jz   p3_bail
    dec  r8d
    shl  r8d, 4
    lea  r9, [p3_blk]
    add  r8, r9
    mov  eax, [r8]
    mov  [cb_chain], eax
    mov  eax, [r8 + 4]
    mov  [cb_k], eax
    ret

; the condition of the record in RBX: both sides, cmp, and the jump to if_<chain>_<k> when it is false (until: when it is true)
p3_cond:
    mov  rax, [rbx + 16]
    call p3_atom
    call write_mov_rbx_rax
    mov  rax, [rbx + 24]
    test rax, rax
    jnz  .rhs
    EMIT s_mov_rax              ; "if x:" compares with 0
    xor  eax, eax
    call emit_dec
    EMIT s_nl
    jmp  .op
.rhs:
    call p3_atom
    mov  rax, [rbx + 16]
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_VAR
    jne  .op
    call p3_symtype
    cmp  eax, 3
    jne  .op
    call write_bin_eq           ; two bins: the comparison is made on 1 / 0
.op:
    movzx eax, byte [rbx + 8]
    test eax, eax
    jnz  .have
    mov  eax, CMP_NE            ; "if x:" is "x != 0"
.have:
    test byte [rbx + 3], 1      ; not
    jz   .set
    lea  rdx, [neg_tab]
    movzx eax, byte [rdx + rax]
.set:
    mov  [cond_op], al
    xor  eax, eax
    cmp  word [rbx], OP_UNTIL
    sete al
    mov  [cond_neg], al
    jmp  write_cmp_jump

; ---- pass B: the code ---------------------------------------------------------------------------------------------------------------
; EAX = 0: the program is in the output buffer.  EAX = 1: not handled (the caller falls back to the old compiler).
p3_run:
    push rbx
    push rsi
    push rdi
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov  [p3_sp], rsp
    call p3_scan
    mov  dword [p3_site], 0
    mov  dword [p3_chain], 0
    mov  dword [p3_depth], 0
    xor  r12d, r12d
.rec:
    cmp  r12d, [fl_n]
    jae  .end
    mov  eax, r12d
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax
    movzx eax, word [rbx]
    test eax, eax
    jz   .next                  ; OP_NOP: a record Phase 2 removed
    cmp  eax, OP_DECL
    je   .decl
    cmp  eax, OP_MOVE
    je   .move
    cmp  eax, OP_ADD
    jb   .more
    cmp  eax, OP_MOD
    jbe  .bin
.more:
    cmp  eax, OP_IF
    je   .if
    cmp  eax, OP_ELIF
    je   .elif
    cmp  eax, OP_ELSE
    je   .else
    cmp  eax, OP_ENDIF
    je   .endif
    cmp  eax, OP_WHILE
    je   .while
    cmp  eax, OP_UNTIL
    je   .while
    cmp  eax, OP_ENDLOOP
    je   .endloop
    cmp  eax, OP_DEF
    je   .def
    cmp  eax, OP_ENDDEF
    je   .enddef
    cmp  eax, OP_RET
    je   .ret
    cmp  eax, OP_CALL
    je   .call
    cmp  eax, OP_MEMSIZE
    je   .memsize
    cmp  eax, OP_FOR
    je   .for
    cmp  eax, OP_ENDFOR
    je   .endfor
    cmp  eax, OP_TSET
    je   .tset
    cmp  eax, OP_TLEN
    je   .next                  ; written where its temporary is used
    cmp  eax, OP_TIDX
    je   .next
    cmp  eax, OP_BOOL
    je   .next                  ; written where its temporary is used
    cmp  eax, OP_BCHAIN
    je   .bchain                ; likewise: skip it and its terms
    cmp  eax, OP_BSHIFT
    je   .next
    cmp  eax, OP_BFROM
    je   .next
    cmp  eax, OP_BTONUM
    je   .next
    cmp  eax, OP_BSLICE
    je   .next
    cmp  eax, OP_BHI
    je   .next
    jmp  p3_bail                ; (OP_PARAM is consumed by its DEF, OP_ARG by its CALL)

.next:
    inc  r12d
    jmp  .rec
.bchain:
    add  r12d, [rbx + 24]
    jmp  .next
.memsize:                       ; mem.size N: a directive, nothing is written
    mov  rax, [rbx + 8]
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    mov  [mem_size], eax
    mov  byte [mem_sized], 1
    jmp  .next

; var x [= value]
.decl:
    cmp  byte [rbx + 2], 0
    jne  .tdecl                 ; a text variable
    test byte [rbx + 3], P3_MOD_NOINIT
    jnz  .decl_plain
    cmp  word [rbx + 32], OP_MOVE       ; the initial value: the MOVE behind it
    jne  p3_bail
    mov  rax, [rbx + 32 + 8]
    cmp  rax, [rbx + 8]
    jne  p3_bail
    test byte [rbx + 3], P3_MOD_EXPRFIRST
    jnz  .decl_expr
    mov  rax, [rbx + 32 + 16]
    shr  rax, 56
    cmp  eax, KIND_TEMP
    jne  .decl_first
    mov  rax, [rbx + 32 + 16]
    call p3_tempop
    cmp  eax, OP_TLEN
    je   .decl_first            ; var num n = text.length: the old compiler declares first, then loads the length
.decl_expr:
    mov  rax, [rbx + 32 + 16]           ; an expression: its code comes before the declaration
    call p3_atom
    call p3_declare
    jmp  .decl_store
.decl_first:
    call p3_declare
    mov  rax, [rbx + 32 + 16]
    call p3_atom
.decl_store:
    EMIT s_store_c
    mov  rax, [rbx + 8]
    call p3_label
    EMIT s_store_b
    add  r12d, 2
    jmp  .rec
.decl_plain:
    call p3_declare
    cmp  dword [cur_fn_id], 0   ; in a def or a class: a variable starts from 0 on every call; at top level it is 0 already
    je   .next
    EMIT s_mov_rax
    xor  eax, eax
    call emit_dec
    EMIT s_nl
    EMIT s_store_c
    mov  rax, [rbx + 8]
    call p3_label
    EMIT s_store_b
    jmp  .next

; var str|lstr x [= 'literal']: the old compiler's own writer
.tdecl:
    cmp  byte [rbx + 2], 3
    je   .bdecl
    mov  rax, [rbx + 8]
    call p3_symname
    mov  [vd_name], rdx
    mov  [vd_len], r8
    movzx eax, byte [rbx + 2]
    mov  [vd_type], al
    mov  byte [vd_init_kind], 0
    mov  byte [vd_has_init], 0
    mov  qword [vd_value], 0
    cmp  eax, 1
    jne  .td1
    mov  qword [vd_value], 0x30
.td1:
    lea  rax, [zero_char]
    mov  [vd_lit_ptr], rax
    mov  qword [vd_lit_len], 1
    test byte [rbx + 3], P3_MOD_NOINIT
    jnz  .td2
    cmp  word [rbx + 32], OP_MOVE
    jne  p3_bail
    mov  rax, [rbx + 32 + 8]
    cmp  rax, [rbx + 8]
    jne  p3_bail
    mov  rax, [rbx + 32 + 16]
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_TEMP
    je   .tdcall
    call p3_litget              ; -> vd_lit_ptr / vd_lit_len
    mov  byte [vd_has_init], 1
    cmp  byte [vd_type], 1
    jne  .td2
    call pack_str_lit
    mov  [vd_value], rax
.td2:
    push rbx
    push r12
    call write_var
    pop  r12
    pop  rbx
    test byte [rbx + 3], P3_MOD_NOINIT
    jnz  .next
    add  r12d, 2
    jmp  .rec

.tdcall:                        ; var lstr x = fs.read(...): the call's code first, then the declaration and the store
    cmp  byte [vd_type], 2
    jne  p3_bail
    call p3_atom
    mov  byte [ex_type], 2
    mov  byte [vd_init_kind], 2
    mov  byte [vd_has_init], 1
    mov  qword [vd_lit_len], 0
    jmp  .td2

; var bin x [= 0b1010 | other_bin]: the value's code first, then the declaration and the store (like the old compiler)
.bdecl:
    test byte [rbx + 3], P3_MOD_NOINIT
    jnz  .bd_noinit
    cmp  word [rbx + 32], OP_MOVE
    jne  p3_bail
    mov  rax, [rbx + 32 + 8]
    cmp  rax, [rbx + 8]
    jne  p3_bail
    mov  rax, [rbx + 32 + 16]
    call p3_binval
    mov  byte [vd_init_kind], 2
    mov  byte [vd_has_init], 1
    jmp  .bd_go
.bd_noinit:
    mov  byte [vd_init_kind], 0
    mov  byte [vd_has_init], 0
.bd_go:
    mov  rax, [rbx + 8]
    call p3_symname
    mov  [vd_name], rdx
    mov  [vd_len], r8
    mov  byte [vd_type], 5
    push rbx
    push r12
    call write_var
    pop  r12
    pop  rbx
    test byte [rbx + 3], P3_MOD_NOINIT
    jnz  .next
    add  r12d, 2
    jmp  .rec

; bin = 0b1010 | other_bin
.bset:
    mov  rax, [rbx + 16]
    call p3_binval
    mov  rax, [rbx + 8]
    call p3_symname
    mov  [st_name], rdx
    mov  [st_len], r8
    mov  byte [st_type], 5
    mov  byte [as_kind], 0
    push rbx
    push r12
    call write_assign
    pop  r12
    pop  rbx
    jmp  .next

; text = 'literal' | other_text   /   text += ...
.tset:
    mov  rax, [rbx + 8]
    call p3_symtype
    cmp  eax, 3
    je   .bset
    mov  rax, [rbx + 8]
    call p3_symname
    mov  [st_name], rdx
    mov  [st_len], r8
    mov  eax, [rbx + 8]
    imul eax, eax, SYM_SIZE
    lea  rcx, [fl_syms]
    movzx eax, byte [rcx + rax + 17]
    mov  [st_type], al
    movzx eax, byte [rbx + 3]
    and  eax, 1
    mov  [as_kind], al
    mov  rax, [rbx + 16]
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_STR
    je   .ts_lit
    cmp  ecx, KIND_TEMP
    je   .ts_idx
    cmp  ecx, KIND_VAR
    jne  p3_bail
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    mov  rax, [rbx + 16]
    mov  ecx, 0x00FFFFFF
    and  eax, ecx
    imul eax, eax, SYM_SIZE
    lea rcx, [fl_syms]
    movzx eax, byte [rcx + rax + 17]
    mov  [expr_type], al
    mov  [ex_type], al
    mov  byte [expr_kind], EX_COPY
    push rbx
    push r12
    call write_expr
    jmp  .ts_go
.ts_idx:                        ; text[i]: the temporary's record
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  p3_bail
    lea  rdx, [p3_tdef]
    mov  eax, [rdx + rax*4]
    test eax, eax
    jz   p3_bail
    dec  eax
    shl  rax, 5
    lea  rdx, [fl_buf]
    add  rdx, rax
    cmp  word [rdx], OP_CALL
    je   .ts_call
    cmp  word [rdx], OP_TIDX
    jne  p3_bail
    push rbx
    push r12
    call p3_tidx
    jmp  .ts_go
.ts_call:                       ; text = fs.read(...)
    mov  rax, rdx
    push rbx
    push r12
    call p3_call
    mov  byte [ex_type], 2
    jmp  .ts_go
.ts_lit:
    call p3_litget
    cmp  qword [vd_lit_len], 8
    ja   .ts_long
    call pack_str_lit
    mov  [cmp_imm], rax
    mov  byte [ex_type], 1
    push rbx
    push r12
    call write_mov_rax_imm
    jmp  .ts_go
.ts_long:
    cmp  byte [st_type], 1
    je   p3_bail                ; a long literal does not fit a str: the old compiler reports it
    mov  byte [ex_type], 2
    push rbx
    push r12
    call write_lit_lstr
.ts_go:
    call write_assign
    pop  r12
    pop  rbx
    jmp  .next

; x = value   (a MOVE into a temporary is written where the temporary is used)
.move:
    mov  rax, [rbx + 8]
    shr  rax, 56
    cmp  eax, KIND_TEMP
    je   .next
    mov  rax, [rbx + 16]
    call p3_atom
    EMIT s_store_c
    mov  rax, [rbx + 8]
    call p3_label
    EMIT s_store_b
    jmp  .next

; x += value / x -= value
.bin:
    mov  rax, [rbx + 8]
    shr  rax, 56
    cmp  eax, KIND_TEMP
    je   .next
    mov  rax, [rbx + 24]
    call p3_atom
    cmp  word [rbx], OP_ADD
    jne  .bsub
    EMIT s_add_m
    jmp  .bstore
.bsub:
    EMIT s_sub_m
.bstore:
    mov  rax, [rbx + 8]
    call p3_label
    EMIT s_store_b
    jmp  .next

; if / elif / else
.if:
    inc  dword [p3_chain]
    mov  eax, [p3_chain]
    mov  [cb_chain], eax
    mov  dword [cb_k], 1
    call write_comment_if
    call p3_cond
    mov  eax, 1
    mov  ecx, [p3_chain]
    mov  edx, 1
    call p3_push
    jmp  .next
.elif:
    call p3_top
    cmp  dword [r8 + 8], 1
    jne  p3_bail
    call write_jmp_end
    call write_label_next
    inc  dword [cb_k]
    mov  r14d, [cb_k]
    call write_comment_elif
    call p3_cond
    call p3_top
    mov  [r8 + 4], r14d
    jmp  .next
.else:
    call p3_top
    cmp  dword [r8 + 8], 1
    jne  p3_bail
    call write_jmp_end
    call write_label_next
    call write_comment_else
    call p3_top
    mov  dword [r8 + 8], 2
    jmp  .next
.endif:
    call p3_top
    mov  eax, [r8 + 8]
    cmp  eax, 1
    je   .endif_if
    cmp  eax, 2
    jne  p3_bail
    jmp  .endif_end
.endif_if:
    call write_label_next       ; no else: a failed last condition lands here
.endif_end:
    call write_label_end
    dec  dword [p3_depth]
    jmp  .next

; while / until
.while:
    inc  dword [p3_chain]
    mov  eax, [p3_chain]
    mov  [cb_chain], eax
    mov  dword [cb_k], 1
    movzx eax, word [rbx]
    cmp  eax, OP_UNTIL
    mov  eax, FN_WHILE
    mov  ecx, FN_UNTIL
    cmove eax, ecx
    call write_comment_loop
    call write_loop_top
    call p3_cond
    mov  eax, 3
    mov  ecx, [p3_chain]
    mov  edx, 1
    call p3_push
    jmp  .next
.for:                           ; for v = target:
    mov  rax, [rbx + 8]
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  eax, [fl_nsym]
    jae  p3_bail
    mov  [p3_forvar], eax
    inc  dword [p3_chain]
    mov  ecx, [p3_chain]
    mov  [cb_chain], ecx
    mov  dword [cb_k], 1
    call write_comment_for
    call write_for_decl
    mov  rax, [rbx + 16]
    call p3_atom
    call p3_for_head
    mov  eax, 5
    mov  ecx, [p3_chain]
    mov  edx, 1
    call p3_push
    call p3_top
    mov  eax, [p3_forvar]
    mov  [r8 + 12], eax         ; the loop variable (a symbol number)
    jmp  .next
.endfor:
    call p3_top
    cmp  dword [r8 + 8], 5
    jne  p3_bail
    mov  eax, [r8 + 12]
    mov  [p3_forvar], eax
    call p3_for_step
    call write_label_next
    dec  dword [p3_depth]
    jmp  .next
.endloop:
    call p3_top
    cmp  dword [r8 + 8], 3
    jne  p3_bail
    call write_jmp_top
    call write_label_next
    dec  dword [p3_depth]
    jmp  .next

; def name(params):  ...  enddef
.def:
    cmp  dword [p3_depth], 0
    jne  p3_bail
    mov  rax, [rbx + 8]
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    lea  edx, [eax + 1]
    mov  [cur_fn_id], edx
    imul rax, rax, FNT_SIZE
    lea  rdx, [fl_fnt]
    add  rdx, rax
    lea  r8, [p3_cur]
    mov  rax, [rdx]
    mov  [r8], rax
    mov  eax, [rdx + 8]
    mov  [r8 + 8], rax
    mov  qword [cur_fn], r8
    movzx eax, byte [rbx + 3]
    shr  eax, 1
    and  eax, 1                 ; DEF mods bit 1: a class
    mov  [cur_class], al
    call write_def_begin
    mov  r13, [rbx + 16]        ; parameters: the PARAM records behind the DEF
    xor  r14d, r14d
.param:
    cmp  r14, r13
    jae  .params_done
    lea  rax, [r14 + 1]
    shl  rax, 5
    cmp  word [rbx + rax], OP_PARAM
    jne  p3_bail
    mov  rax, [rbx + rax + 8]
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rcx, rax
    mov  edx, [cur_fn_id]
    dec  edx
    shl  edx, 3
    add  edx, r14d
    lea  r9, [p3_cp]
    mov  [r9 + rdx*4], ecx      ; the symbol of this parameter (a class's are global, so a call finds them here)
    push rax
    EMIT s_sec_bss
    pop  rax
    call p3_label
    EMIT s_resq
    EMIT s_sec_text
    inc  r14
    jmp  .param
.params_done:
    call write_def_enter
    mov  eax, 4
    xor  ecx, ecx
    xor  edx, edx
    call p3_push
    add  r12d, r13d
    jmp  .next
.enddef:
    call p3_top
    cmp  dword [r8 + 8], 4
    jne  p3_bail
    call write_def_end
    mov  byte [cur_class], 0
    mov  qword [cur_fn], 0
    mov  dword [cur_fn_id], 0
    dec  dword [p3_depth]
    jmp  .next

; ret [value]
.ret:
    cmp  dword [cur_fn_id], 0
    je   p3_bail
    test byte [rbx + 3], 1
    jz   .ret_jmp
    mov  rax, [rbx + 8]
    call p3_atom
.ret_jmp:
    call write_ret_void
    jmp  .next

; f(args) as a statement (a call whose value is used is written where it is used)
.call:
    mov  rax, [rbx + 16]
    shr  rax, 56
    cmp  eax, KIND_TEMP
    je   .call_skip
    mov  rax, rbx
    call p3_call
.call_skip:
    add  r12d, [rbx + 24]
    jmp  .next

.end:
    cmp  dword [p3_depth], 0
    jne  p3_bail
    xor  eax, eax
    jmp  p3_leave

; RAX = a VAR operand: RDX = the name of its symbol, R8 = its length
p3_symname:
    mov  ecx, 0x00FFFFFF
    and  eax, ecx
    cmp  eax, [fl_nsym]
    jae  p3_bail
    imul eax, eax, SYM_SIZE
    lea  rdx, [fl_syms]
    add  rdx, rax
    mov  r8d, [rdx + 8]
    mov  rdx, [rdx]
    ret

; RAX = a TEMP operand: EAX = the op of the record that defines it (0 if none)
p3_tempop:
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  .no
    lea  rdx, [p3_tdef]
    mov  eax, [rdx + rax*4]
    test eax, eax
    jz   .no
    dec  eax
    shl  rax, 5
    lea  rdx, [fl_buf]
    movzx eax, word [rdx + rax]
    ret
.no:
    xor  eax, eax
    ret

; RDX = a TIDX record: the code that leaves the character in rax
p3_tidx:
    push rdx
    mov  rax, [rdx + 16]
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    mov  rdx, [rsp]
    mov  rax, [rdx + 16]
    call p3_symtype
    cmp  eax, 3
    je   .ti_bin
    mov  ecx, EX_STR_IDX
    cmp  eax, 1
    je   .ti1
    mov  ecx, EX_LSTR_IDX
.ti1:
    mov  [expr_kind], cl
    mov  byte [expr_type], 1
    mov  byte [ex_type], 1
    pop  rdx
    mov  rax, [rdx + 24]        ; the index: a number or a number variable
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_IMM
    je   .ti_imm
    cmp  ecx, KIND_VAR
    jne  p3_bail
    call p3_symname
    mov  [opd_name], rdx
    mov  [opd_len], r8
    mov  byte [opd_kind], 1
    jmp  .ti_go
.ti_imm:
    shl  rax, 8
    sar  rax, 8
    mov  [opd_imm], rax
    mov  byte [opd_kind], 0
.ti_go:
    jmp  write_expr

; bin[position]: push rbx, the position, then the old compiler's index code.  RDX = the TIDX record (on the stack)
.ti_bin:
    pop  rdx
    push rdx
    EMIT s_push_rbx
    mov  rdx, [rsp]
    mov  rax, [rdx + 24]
    call p3_atom
    pop  rdx
    mov  rax, [rdx + 16]
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    jmp  write_bin_idx_end

; RAX = a bin value (a bin literal, or a bin variable): the code that leaves its address in rax
p3_binval:
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_TEMP
    je   .chain
    jmp  p3_binterm
.chain:                         ; [not] t0 op t1 ...: the old compiler's accumulator code
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  p3_bail
    lea  rdx, [p3_tdef]
    mov  eax, [rdx + rax*4]
    test eax, eax
    jz   p3_bail
    dec  eax
    shl  rax, 5
    lea  rdx, [fl_buf]
    add  rdx, rax
    movzx eax, word [rdx]
    cmp  eax, OP_BSHIFT
    je   .bshift
    cmp  eax, OP_BFROM
    je   .bfrom
    cmp  eax, OP_BSLICE
    je   .bslice
    cmp  eax, OP_BCHAIN
    jne  p3_bail
    mov  [p3_bch], rdx
    mov  rax, [rdx + 16]
    call p3_binterm
    mov  rdx, [p3_bch]
    mov  byte [p3_acc], 0
    test byte [rdx + 3], 1
    jz   .nolead
    call write_bin_load
    call write_bin_not
    call write_bin_result
    mov  byte [p3_acc], 1
    jmp  .terms
.nolead:
    cmp  qword [rdx + 24], 0
    je   p3_bail
.terms:
    mov  dword [p3_bi], 0
.t: mov  rdx, [p3_bch]
    mov  eax, [p3_bi]
    cmp  rax, [rdx + 24]
    jae  .out
    inc  eax
    mov  [p3_bi], eax
    shl  rax, 5
    add  rdx, rax
    cmp  word [rdx], OP_BTERM
    jne  p3_bail
    movzx eax, byte [rdx + 2]
    cmp  eax, 8
    je   .join
    mov  [ex_op], al
    cmp  byte [p3_acc], 0
    jne  .have
    push rdx
    call write_bin_load         ; the first term goes into the accumulator
    pop  rdx
    mov  byte [p3_acc], 1
.have:
    mov  rax, [rdx + 8]
    call p3_binterm
    call write_bin_op
    call write_bin_result
    jmp  .t
.join:                          ; a , b : the left bin waits on the stack, the right one in rax, then the concatenation
    push rdx
    call write_push_rax
    pop  rdx
    mov  rax, [rdx + 8]
    call p3_binterm
    call write_bin_cat
    mov  byte [p3_acc], 1
    jmp  .t
.out:
    ret
.bslice:                        ; b[lo:hi]: lo waits on the stack, hi in rax
    push rdx
    call write_sub_begin
    mov  rdx, [rsp]
    mov  rax, [rdx + 24]
    call p3_atom
    call write_push_rax
    mov  rdx, [rsp]
    mov  rax, [rdx + 32 + 8]    ; the BHI record behind it
    call p3_atom
    pop  rdx
    mov  rax, [rdx + 16]
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    jmp  write_bin_slice_end
.bshift:                        ; term << amount: the bin waits on the stack, the amount goes to rax
    push rdx
    mov  rax, [rdx + 16]
    call p3_binval
    call write_push_rax
    mov  rdx, [rsp]
    mov  rax, [rdx + 24]
    call p3_atom
    pop  rdx
    movzx eax, byte [rdx + 2]
    jmp  write_shift_end
.bfrom:                         ; bin(n)
    mov  rax, [rdx + 16]
    call p3_atom
    jmp  write_bin_from_num

p3_binterm:
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_TEMP
    je   p3_binval
    cmp  ecx, KIND_IMM
    jne  .nobit
    push rbx
    push r12
    push rsi
    mov  [bin_buf], al          ; a lone 0 or 1: a one-bit constant
    mov  qword [bin_bits], 1
    call write_lit_bin
    pop  rsi
    pop  r12
    pop  rbx
    ret
.nobit:
    push rbx
    push r12
    push rsi
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_STR
    je   .lit
    cmp  ecx, KIND_VAR
    jne  p3_bail
    push rax
    call p3_symname
    mov  [expr_name], rdx
    mov  [expr_len], r8
    pop  rax
    call p3_symtype
    cmp  eax, 3
    jne  p3_bail
    mov  byte [expr_type], 3
    mov  byte [ex_type], 3
    mov  byte [expr_kind], EX_COPY
    call write_expr
    jmp  .out
.lit:
    call p3_litget
    mov  rsi, [vd_lit_ptr]
    mov  r12, rsi
    add  r12, [vd_lit_len]
    call parse_bin_lit
    call write_lit_bin
.out:
    pop  rsi
    pop  r12
    pop  rbx
    ret

; RAX = a VAR operand: EAX = the type of its symbol (0 num, 1 str, 2 lstr, 3 bin)
p3_symtype:
    mov  ecx, 0x00FFFFFF
    and  eax, ecx
    imul eax, eax, SYM_SIZE
    lea  rcx, [fl_syms]
    movzx eax, byte [rcx + rax + 17]
    ret

; RAX = a KIND_STR operand: vd_lit_ptr / vd_lit_len = the literal
p3_litget:
    mov  ecx, 0x00FFFFFF
    and  eax, ecx
    cmp  eax, [p1_nlits]
    jae  p3_bail
    shl  eax, 4
    lea  rdx, [fl_lits]
    add  rdx, rax
    mov  rax, [rdx]
    mov  [vd_lit_ptr], rax
    mov  rax, [rdx + 8]
    mov  [vd_lit_len], rax
    ret

; EAX = 1 when the current def owns a variable named [lbl_ptr] / [lbl_len]  (used by the old label writer while Phase 3 writes)
p3_isown:
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    xor  r9d, r9d
.l: cmp  r9d, [fl_nsym]
    jae  .no
    imul r8d, r9d, SYM_SIZE
    lea  rdx, [fl_syms]
    add  rdx, r8
    inc  r9d
    mov  eax, [cur_fn_id]
    cmp  [rdx + 12], eax
    jne  .l
    mov  rcx, [lbl_len]
    cmp  [rdx + 8], ecx
    jne  .l
    mov  rsi, [rdx]
    mov  rdi, [lbl_ptr]
    repe cmpsb
    jne  .l
    mov  eax, 1
    jmp  .r
.no:
    xor  eax, eax
.r: pop  r9
    pop  r8
    pop  rdi
    pop  rsi
    pop  rdx
    pop  rcx
    ret

; the declaration of the variable in RBX's DECL record: a slot in .bss
p3_declare:
    EMIT s_sec_bss
    mov  rax, [rbx + 8]
    call p3_label
    EMIT s_resq
    EMIT s_sec_text
    ret

; ---- the driver ---------------------------------------------------------------------------------------------------------------------
; compile: the new pipeline (source -> flags -> NASM text -> output) for the programs Phase 1 and Phase 3 handle, otherwise the old
; single-pass compiler (compile_legacy). --legacy and -v always use the old compiler.
compile:
    cmp  byte [legacy_flag], 0
    jne  compile_legacy
    cmp  byte [verbose], 0
    jne  compile_legacy
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub  rsp, 32
    mov  byte [is_ns], 0
    call detect_ns              ; a package file (.ns) is the old compiler's
    cmp  byte [is_ns], 0
    jne  .old
    call p1_run
    test eax, eax
    jnz  .old
    cmp  byte [p2_off], 0       ; Phase 2: optimize the flags
    jne  .nop2
    call p2_run
.nop2:
    mov  byte [mem_raw], 0
    mov  byte [mem_used], 0
    mov  byte [mem_sized], 0
    mov  dword [mem_size], 0x100000
    mov  dword [lit_ctr], 0
    mov  dword [ca_n], 0
    mov  byte [p3_active], 1
    call out_begin
    call p3_run
    mov  byte [p3_active], 0
    test eax, eax
    jnz  .old
    call print_start
    ; the summary line: names declared at top level
    xor  ecx, ecx
    xor  edx, edx
    lea  r8, [fl_syms]
.names:
    cmp  ecx, [fl_nsym]
    jae  .counted
    cmp  dword [r8 + 12], 0
    jne  .nn
    cmp  byte [r8 + 16], 0      ; (a tvar is dropped by the old compiler before the summary)
    jne  .nn
    inc  edx
.nn:
    add  r8, SYM_SIZE
    inc  ecx
    jmp  .names
.counted:
    lea  r15, [p3_names]
    mov  [r15], dl
    mov  eax, [p1_nstmt]
    mov  [stmt_count], eax
    mov  dword [skip_count], 0
    call out_end                ; footer, runtime helpers, optimizer, then the file (or --run)
    call print_summary
    call print_ok
    xor  eax, eax
    add  rsp, 32
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rdi
    pop  rsi
    pop  rbx
    ret
.old:
    mov  byte [p3_active], 0
    mov  dword [lit_ctr], 0
    mov  dword [ca_n], 0
    add  rsp, 32
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rdi
    pop  rsi
    pop  rbx
    jmp  compile_legacy
