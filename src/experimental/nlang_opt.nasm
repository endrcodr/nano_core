; nlang_opt.nasm - Phase 2 of the Nano pipeline: optimize the flags.
; Included by nlang_compiler.nasm after nlang_flags.nasm and before nlang_gen.nasm.
;
; What it does today (each pass is a separate routine; the three run in a loop until nothing changes):
;   p2_constvars  a variable that is set once, to a number, where the code always reaches it (a global at top level, a
;                 local at the top level of its def) and never written again is replaced by the number at every read.
;   p2_fold       arithmetic on numbers is done at compile time (same results as the program would give: 64-bit wrap,
;                 division cut toward zero; a division by zero is left for the program to report).
;   p2_branches   if / elif / else chains and loops whose condition is known are cut down to the branch that can run.
;   p2_inline     a call that is the whole value of a statement (x = f(a), var x = f(a), ret f(a), f(a)) to a small def that
;                 makes no calls and has its only ret at the end is replaced by the body of the def: the arguments are
;                 stored into the def's own parameters, the body follows, the value goes where the call's value went.
;                 (the def keeps its declarations and stays in the program; the copy uses the same storage, which is safe because
;                 the def calls nothing, so it can not be running twice at once.)
;   p2_elif      else: / if ... (nothing else in the else) becomes elif.
;   p2_dead       a variable that is never read (and is not a parameter) goes, with its stores, when every stored
;                 value is free of calls and of anything that could fail (a division by something that is not a known
;                 number other than 0).
; for v = target: is a block (FOR .. ENDFOR); v counts as written and read, the target as read; a def with a for is not inlined.
; Removed records become OP_NOP. Nothing is removed that holds a declaration (a name must stay declared).
; --no-p2 skips this phase (--no-opt skips it too).
;
; Written by an AI. An experienced human must review it before it is trusted (see the README).

P2_ROUNDS   equ 8
P2_NOINIT   equ 0x10                ; DECL mods bit 4: no initial value
INL_MAX     equ 40                  ; longest def body (records) that is inlined
IMM_MASK    equ 0x00FFFFFFFFFFFFFF
IMM_KIND    equ 0x0300000000000000      ; KIND_IMM << 56

section .bss
    p2_tk       resb FL_MAX             ; temporary -> known number?
    p2_tv       resq FL_MAX             ; its value
    p2_td       resd FL_MAX             ; its record + 1
    p2_sw       resb SYM_MAX            ; symbol: 2 = written other than by its first declaration
    p2_sc       resb SYM_MAX            ; symbol: 1 = declared once with a number, always reached
    p2_sv       resq SYM_MAX            ; that number
    p2_rd       resb SYM_MAX            ; symbol: 1 = read (or kept)
    p2_dd       resd FL_MAX             ; temporary -> its record + 1
    p2_changed  resb 1
    p2_inl_any  resb 1
    p2_on       resd 1                  ; records in p2_ib
    p2_gen      resd 1                  ; inlined copies so far (stamps the temporary renaming)
    p2_curfn    resd 1
    p2_ib       resb FL_MAX * 32        ; the records Phase 2's inliner writes
    p2_od       resd FL_MAX             ; temporary -> its record in p2_ib + 1
    p2_tg       resd FL_MAX             ; temporary of a def body -> the copy it was renamed for
    p2_tm       resd FL_MAX             ; ... and its new number
    p2_fdef     resd FNT_MAX            ; def -> its DEF record in p2_ib
    p2_fbs      resd FNT_MAX            ; first body record
    p2_fbe      resd FNT_MAX            ; the ENDDEF
    p2_fok      resb FNT_MAX            ; 1 = may be inlined
    p2_fval     resb FNT_MAX            ; 1 = returns a value
    p2_round    resd 1
section .text

p2_run:
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    mov  dword [p2_round], 0
.again:
    mov  byte [p2_changed], 0
    call p2_inline
    call p2_constvars
    call p2_fold
    call p2_branches
    call p2_elif
    call p2_dead
    cmp  byte [p2_changed], 0
    je   .done
    inc  dword [p2_round]
    cmp  dword [p2_round], P2_ROUNDS
    jb   .again
.done:
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rdi
    pop  rsi
    pop  rbx
    ret

; ---- small helpers -------------------------------------------------------------------------------------------
; RAX = a signed number -> RAX = the operand (IMM)
p2_mkimm:
    mov  rcx, IMM_MASK
    and  rax, rcx
    mov  rcx, IMM_KIND
    or   rax, rcx
    ret

; RAX = an IMM operand -> RAX = the number (sign extended)
p2_imm:
    shl  rax, 8
    sar  rax, 8
    ret

; ZF set when RAX is an operand of the kind in ECX
p2_iskind:
    push rdx
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, ecx
    pop  rdx
    ret

; RAX = a number: ZF set when it fits the 56 bits of an IMM
p2_fits:
    mov  rcx, rax
    shl  rcx, 8
    sar  rcx, 8
    cmp  rcx, rax
    ret

; RBX = the record of index R12
p2_rec:
    mov  eax, r12d
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax
    ret

; ---- pass 1: variables that are constants -----------------------------------------------------------------------------
; in: RAX = an operand.  out: RAX = the operand, a VAR that is a constant replaced by its number.
p2_subst:
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_VAR
    jne  .no
    mov  rdx, IMM_MASK
    and  rdx, rax
    cmp  rdx, SYM_MAX
    jae  .no
    lea  rcx, [p2_sw]
    cmp  byte [rcx + rdx], 0
    jne  .no
    lea  rcx, [p2_sc]
    cmp  byte [rcx + rdx], 1
    jne  .no
    lea  rcx, [p2_sv]
    mov  rax, [rcx + rdx*8]
    call p2_mkimm
    mov  byte [p2_changed], 1
.no:
    ret

; in: RAX = the symbol operand, EDX = scope depth wanted (0 global, 1 local of a def): marks it not constant when it is wrong
p2_constvars:
    lea  rdi, [p2_sw]
    mov  ecx, SYM_MAX
    xor  eax, eax
    rep  stosb
    lea  rdi, [p2_sc]
    mov  ecx, SYM_MAX
    rep  stosb
    mov  r13d, [fl_n]
    xor  r12d, r12d
    xor  r14d, r14d             ; depth
.rec:
    cmp  r12d, r13d
    jae  .subst
    call p2_rec
    movzx eax, word [rbx]
    cmp  eax, OP_IF
    je   .open
    cmp  eax, OP_WHILE
    je   .open
    cmp  eax, OP_UNTIL
    je   .open
    cmp  eax, OP_DEF
    je   .open
    cmp  eax, OP_FOR
    je   .for
    cmp  eax, OP_ENDIF
    je   .close
    cmp  eax, OP_ENDLOOP
    je   .close
    cmp  eax, OP_ENDFOR
    je   .close
    cmp  eax, OP_ENDDEF
    je   .close
    cmp  eax, OP_PARAM
    je   .param
    cmp  eax, OP_DECL
    je   .decl
    cmp  eax, OP_MOVE
    je   .write
    cmp  eax, OP_ADD
    jb   .next
    cmp  eax, OP_MOD
    jbe  .write
.next:
    inc  r12d
    jmp  .rec
.open:
    inc  r14d
    jmp  .next
.close:
    dec  r14d
    jmp  .next
.param:
    call .symof
    jae  .next
    lea  rcx, [p2_sw]
    mov  byte [rcx + rdx], 2
    jmp  .next
.for:                           ; for v = target: a block, and v is written (the loop steps it)
    inc  r14d
    jmp  .write
.write:                         ; a store to a variable (a temporary is not one)
    mov  rax, [rbx + 8]
    mov  ecx, KIND_VAR
    call p2_iskind
    jne  .next
    call .symof
    jae  .next
    lea  rcx, [p2_sw]
    mov  byte [rcx + rdx], 2
    jmp  .next
.decl:
    call .symof
    jae  .next
    mov  r15, rdx               ; the symbol
    cmp  byte [rbx + 2], 0      ; text: never a constant (a text variable without a value is not the number 0)
    jne  .bad
    lea  rcx, [fl_syms]
    mov  rax, r15
    imul rax, rax, SYM_SIZE
    cmp  dword [rcx + rax + 12], 0
    setne al                    ; the depth wanted: 1 inside a def, 0 at top level
    movzx r8d, al
    cmp  r14d, r8d
    jne  .bad
    test byte [rbx + 3], 0x10   ; no initial value: the variable starts at 0
    jnz  .zero
    lea rax, [r12 + 1]
    cmp  eax, r13d
    jae  .bad
    shl  rax, 5
    lea  rcx, [fl_buf]
    add  rcx, rax               ; the MOVE behind the DECL
    cmp  word [rcx], OP_MOVE
    jne  .bad
    mov  rax, [rcx + 8]
    cmp  rax, [rbx + 8]
    jne  .bad
    mov  rax, [rcx + 16]
    push rax
    mov  ecx, KIND_IMM
    call p2_iskind
    pop  rax
    jne  .badskip
    call p2_imm
    lea  rcx, [p2_sv]
    mov  [rcx + r15*8], rax
    lea  rcx, [p2_sc]
    mov  byte [rcx + r15], 1
    add  r12d, 2
    jmp  .rec
.zero:
    lea  rcx, [p2_sv]
    mov  qword [rcx + r15*8], 0
    lea  rcx, [p2_sc]
    mov  byte [rcx + r15], 1
    jmp  .next
.badskip:                       ; not a number: not a constant, and the MOVE behind the DECL is its initial store
    lea  rcx, [p2_sw]
    mov  byte [rcx + r15], 2
    add  r12d, 2
    jmp  .rec
.bad:
    lea  rcx, [p2_sw]
    mov  byte [rcx + r15], 2
    jmp  .next
; RDX = the symbol of operand a of RBX; carry clear (AE) when it is out of range
.symof:
    mov  rdx, IMM_MASK
    and  rdx, [rbx + 8]
    cmp  rdx, SYM_MAX
    ret
.subst:                         ; every read of a constant becomes its number
    xor  r12d, r12d
.srec:
    cmp  r12d, r13d
    jae  .out
    call p2_rec
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .s_b
    cmp  eax, OP_ADD
    jb   .s_more
    cmp  eax, OP_MOD
    jbe  .s_bin
.s_more:
    cmp  eax, OP_FOR
    je   .s_b                   ; the target (the loop variable is written, so it is never a constant)
    cmp  eax, OP_IF
    je   .s_bc
    cmp  eax, OP_ELIF
    je   .s_bc
    cmp  eax, OP_WHILE
    je   .s_bc
    cmp  eax, OP_UNTIL
    je   .s_bc
    cmp  eax, OP_ARG
    je   .s_a
    cmp  eax, OP_RET
    jne  .s_next
    test byte [rbx + 3], 1
    jz   .s_next
.s_a:
    mov  rax, [rbx + 8]
    call p2_subst
    mov  [rbx + 8], rax
    jmp  .s_next
.s_bin:                         ; x += y reads x as well, but x is written there, so it is never constant
    mov  rax, [rbx + 8]
    mov  ecx, KIND_VAR
    call p2_iskind
    je   .s_c
.s_bc:
    mov  rax, [rbx + 16]
    call p2_subst
    mov  [rbx + 16], rax
.s_c:
    mov  rax, [rbx + 24]
    call p2_subst
    mov  [rbx + 24], rax
    jmp  .s_next
.s_b:
    mov  rax, [rbx + 16]
    call p2_subst
    mov  [rbx + 16], rax
.s_next:
    inc  r12d
    jmp  .srec
.out:
    ret

; ---- pass 2: arithmetic on numbers ------------------------------------------------------------------------------------
; in: RAX = an operand.  A temporary that holds a known number becomes that number and its record goes.
p2_res:
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_TEMP
    jne  .r
    mov  rdx, IMM_MASK
    and  rdx, rax
    lea  rcx, [p2_tk]
    cmp  byte [rcx + rdx], 0
    je   .r
    lea  rcx, [p2_tv]
    mov  rax, [rcx + rdx*8]
    lea  rcx, [p2_td]
    mov  ecx, [rcx + rdx*4]
    dec  ecx
    shl  rcx, 5
    lea  r8, [fl_buf]
    mov  word [r8 + rcx], OP_NOP
    call p2_mkimm
    mov  byte [p2_changed], 1
.r:
    ret

p2_fold:
    mov  r13d, [fl_n]
    lea  rdi, [p2_tk]
    mov  rcx, [fl_tmp]
    xor  eax, eax
    rep  stosb
    xor  r12d, r12d
.rec:
    cmp  r12d, r13d
    jae  .out
    call p2_rec
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .move
    cmp  eax, OP_ADD
    jb   .more
    cmp  eax, OP_MOD
    jbe  .bin
.more:
    cmp  eax, OP_ARG
    je   .a
    cmp  eax, OP_RET
    jne  .next
    test byte [rbx + 3], 1
    jz   .next
.a:
    mov  rax, [rbx + 8]
    call p2_res
    mov  [rbx + 8], rax
.next:
    inc  r12d
    jmp  .rec
.move:
    mov  rax, [rbx + 16]
    call p2_res
    mov  [rbx + 16], rax
    mov  rax, [rbx + 8]         ; into a temporary: remember a number
    mov  ecx, KIND_TEMP
    call p2_iskind
    jne  .next
    mov  rax, [rbx + 16]
    mov  ecx, KIND_IMM
    call p2_iskind
    jne  .next
    mov  rax, [rbx + 16]
    call p2_imm
    mov  rdx, IMM_MASK
    and  rdx, [rbx + 8]
    lea  rcx, [p2_tv]
    mov  [rcx + rdx*8], rax
    lea  rcx, [p2_tk]
    mov  byte [rcx + rdx], 1
    lea  rcx, [p2_td]
    lea  eax, [r12d + 1]
    mov  [rcx + rdx*4], eax
    jmp  .next
.bin:
    mov  rax, [rbx + 8]
    mov  ecx, KIND_TEMP
    call p2_iskind
    jne  .compound
    mov  rax, [rbx + 16]
    call p2_res
    mov  [rbx + 16], rax
    mov  rax, [rbx + 24]
    call p2_res
    mov  [rbx + 24], rax
    mov  rax, [rbx + 16]
    mov  ecx, KIND_IMM
    call p2_iskind
    jne  .next
    mov  rax, [rbx + 24]
    mov  ecx, KIND_IMM
    call p2_iskind
    jne  .next
    mov  rax, [rbx + 16]
    call p2_imm
    mov  rsi, rax               ; x
    mov  rax, [rbx + 24]
    call p2_imm
    mov  rdi, rax               ; y
    movzx eax, word [rbx]
    cmp  eax, OP_ADD
    je   .f_add
    cmp  eax, OP_SUB
    je   .f_sub
    cmp  eax, OP_MUL
    je   .f_mul
    test rdi, rdi               ; a division by zero is the program's error to report
    jz   .next
    mov  rax, rsi
    cmp  rdi, -1
    je   .f_m1
    cqo
    idiv rdi
    cmp  word [rbx], OP_MOD
    jne  .f_done
    mov  rax, rdx
    jmp  .f_done
.f_m1:
    cmp  word [rbx], OP_MOD
    jne  .f_neg
    xor  eax, eax
    jmp  .f_done
.f_neg:
    neg  rax
    jmp  .f_done
.f_add:
    lea  rax, [rsi + rdi]
    jmp  .f_done
.f_sub:
    mov  rax, rsi
    sub  rax, rdi
    jmp  .f_done
.f_mul:
    mov  rax, rsi
    imul rax, rdi
.f_done:
    call p2_fits
    jne  .next
    mov  rsi, rax               ; the number
    call p2_mkimm
    mov  word [rbx], OP_MOVE    ; the record becomes  t = number
    mov  [rbx + 16], rax
    mov  qword [rbx + 24], 0
    mov  rdx, IMM_MASK
    and  rdx, [rbx + 8]
    lea  rcx, [p2_tv]
    mov  [rcx + rdx*8], rsi
    lea  rcx, [p2_tk]
    mov  byte [rcx + rdx], 1
    lea  rcx, [p2_td]
    lea  eax, [r12d + 1]
    mov  [rcx + rdx*4], eax
    mov  byte [p2_changed], 1
    jmp  .next
.compound:                      ; x += y
    mov  rax, [rbx + 24]
    call p2_res
    mov  [rbx + 24], rax
    jmp  .next
.out:
    ret

; ---- pass 3: conditions that are known ----------------------------------------------------------------------------------
; the condition of record RBX: EAX = 0 not known, 1 true, 2 false
p2_cond:
    mov  rax, [rbx + 16]
    mov  ecx, KIND_IMM
    call p2_iskind
    jne  .unknown
    mov  rax, [rbx + 16]
    call p2_imm
    mov  r8, rax                ; x
    movzx edx, byte [rbx + 8]
    test edx, edx
    jz   .nz
    mov  rax, [rbx + 24]
    mov  ecx, KIND_IMM
    call p2_iskind
    jne  .unknown
    mov  rax, [rbx + 24]
    call p2_imm
    mov  r9, rax                ; y
    cmp  edx, CMP_EQ
    je   .eq
    cmp  edx, CMP_NE
    je   .ne
    cmp  edx, CMP_LT
    je   .lt
    cmp  edx, CMP_GT
    je   .gt
    cmp  edx, CMP_LE
    je   .le
    cmp  edx, CMP_GE
    jne  .unknown
    cmp  r8, r9
    setge al
    jmp  .got
.eq: cmp  r8, r9
    sete al
    jmp  .got
.ne: cmp  r8, r9
    setne al
    jmp  .got
.lt: cmp  r8, r9
    setl al
    jmp  .got
.gt: cmp  r8, r9
    setg al
    jmp  .got
.le: cmp  r8, r9
    setle al
    jmp  .got
.nz:
    test r8, r8
    setne al
.got:
    movzx eax, al
    movzx ecx, byte [rbx + 3]
    and  ecx, 1                 ; not
    xor  eax, ecx
    inc  eax                    ; true -> 2?  (see below)
    ; eax is now 1 for "false" and 2 for "true": swap to 1 = true, 2 = false
    mov  ecx, 3
    sub  ecx, eax
    mov  eax, ecx
    ret
.unknown:
    xor  eax, eax
    ret

; ECX = first record, EDX = mode (0 stop at elif / else / endif, 1 stop at the endif, 2 stop at the endloop), both at nesting depth 0
; out: EAX = the record, or the record count when the blocks are not well formed
p2_find:
    xor  r8d, r8d
.l:
    cmp  ecx, r13d
    jae  .none
    mov  eax, ecx
    shl  rax, 5
    lea  r9, [fl_buf]
    add  r9, rax
    movzx eax, word [r9]
    cmp  eax, OP_IF
    je   .open
    cmp  eax, OP_WHILE
    je   .open
    cmp  eax, OP_UNTIL
    je   .open
    cmp  eax, OP_FOR
    je   .open
    cmp  eax, OP_ENDFOR
    je   .endfor
    cmp  eax, OP_ELIF
    je   .sib
    cmp  eax, OP_ELSE
    je   .sib
    cmp  eax, OP_ENDIF
    je   .endif
    cmp  eax, OP_ENDLOOP
    je   .endloop
    cmp  eax, OP_DEF
    je   .none
    cmp  eax, OP_ENDDEF
    je   .none
    inc  ecx
    jmp  .l
.open:
    inc  r8d
    inc  ecx
    jmp  .l
.sib:
    test r8d, r8d
    jnz  .nx
    test edx, edx
    jz   .found
.nx:
    inc  ecx
    jmp  .l
.endif:
    test r8d, r8d
    jz   .endif0
    dec  r8d
    inc  ecx
    jmp  .l
.endif0:
    cmp  edx, 2
    je   .none
    jmp  .found
.endfor:                        ; the end of a for inside what is searched (one at depth 0 means the blocks are not well formed)
    test r8d, r8d
    jz   .none
    dec  r8d
    inc  ecx
    jmp  .l
.endloop:
    test r8d, r8d
    jz   .endloop0
    dec  r8d
    inc  ecx
    jmp  .l
.endloop0:
    cmp  edx, 2
    jne  .none
.found:
    mov  eax, ecx
    ret
.none:
    mov  eax, r13d
    ret

; ECX = first, EDX = end (not included): EAX = 1 when a declaration is in there (a name must stay declared)
p2_hasdecl:
.l:
    cmp  ecx, edx
    jae  .no
    mov  eax, ecx
    shl  rax, 5
    lea  r9, [fl_buf]
    movzx eax, word [r9 + rax]
    cmp  eax, OP_DECL
    je   .yes
    cmp  eax, OP_DEF
    je   .yes
    cmp  eax, OP_PARAM
    je   .yes
    inc  ecx
    jmp  .l
.yes:
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; ECX = first, EDX = end (not included): the records become OP_NOP
p2_nop:
.l:
    cmp  ecx, edx
    jae  .r
    mov  eax, ecx
    shl  rax, 5
    lea  r9, [fl_buf]
    mov  word [r9 + rax], OP_NOP
    inc  ecx
    jmp  .l
.r:
    ret

p2_branches:
    mov  r13d, [fl_n]
    xor  r12d, r12d
.rec:
    cmp  r12d, r13d
    jae  .out
    call p2_rec
    movzx eax, word [rbx]
    cmp  eax, OP_IF
    je   .chain
    cmp  eax, OP_ELIF
    je   .chain
    cmp  eax, OP_WHILE
    je   .loop
    cmp  eax, OP_UNTIL
    je   .loop
.next:
    inc  r12d
    jmp  .rec

; the loop that can not run: while <false>  /  until <true>
.loop:
    call p2_cond
    test eax, eax
    jz   .next
    mov  r14d, eax              ; 1 true, 2 false
    cmp  word [rbx], OP_UNTIL
    je   .until
    cmp  r14d, 2                ; while false
    jne  .next
    jmp  .cut
.until:
    cmp  r14d, 1                ; until true
    jne  .next
.cut:
    lea  ecx, [r12d + 1]
    mov  edx, 2
    call p2_find
    cmp  eax, r13d
    jae  .next
    mov  r15d, eax              ; the ENDLOOP
    mov  ecx, r12d
    mov  edx, r15d
    call p2_hasdecl
    test eax, eax
    jnz  .next
    mov  ecx, r12d
    lea  edx, [r15d + 1]
    call p2_nop
    mov  byte [p2_changed], 1
    lea  r12d, [r15d + 1]
    jmp  .rec

; an if or an elif whose condition is known
.chain:
    call p2_cond
    test eax, eax
    jz   .next
    mov  r14d, eax              ; 1 true, 2 false
    lea  ecx, [r12d + 1]
    xor  edx, edx
    call p2_find                ; the end of this branch
    cmp  eax, r13d
    jae  .next
    mov  r15d, eax
    lea  ecx, [r12d + 1]
    mov  edx, 1
    call p2_find                ; the endif of the chain
    cmp  eax, r13d
    jae  .next
    mov  ebp, eax
    cmp  r14d, 1
    jne  .false
    ; true: this branch stays, every later branch goes
    mov  ecx, r15d
    mov  edx, ebp
    call p2_hasdecl
    test eax, eax
    jnz  .next
    mov  ecx, r15d
    mov  edx, ebp
    call p2_nop
    cmp  word [rbx], OP_IF
    jne  .t_elif
    mov  ecx, r12d              ; an if: the condition and the endif go, the branch stays as plain code
    lea  edx, [r12d + 1]
    call p2_nop
    mov  ecx, ebp
    lea  edx, [ebp + 1]
    call p2_nop
    jmp  .changed_next
.t_elif:                        ; an elif: it becomes the else
    mov  word [rbx], OP_ELSE
    mov  qword [rbx + 8], 0
    mov  qword [rbx + 16], 0
    mov  qword [rbx + 24], 0
    mov  byte [rbx + 3], 0
    jmp  .changed_next
.false:
    mov  ecx, r12d
    mov  edx, r15d
    call p2_hasdecl
    test eax, eax
    jnz  .next
    cmp  word [rbx], OP_IF
    mov  ecx, r12d
    mov  edx, r15d
    jne  .f_elif
    call p2_nop                 ; an if: it and its branch go, the next branch takes its place
    mov  eax, r15d
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax               ; the record that ends the branch
    movzx eax, word [rbx]
    cmp  eax, OP_ELIF
    je   .f_to_if
    mov  word [rbx], OP_NOP     ; an else (its code stays as plain code) or the endif
    cmp  eax, OP_ELSE
    jne  .f_done
    mov  eax, ebp
    shl  rax, 5
    lea  rbx, [fl_buf]
    mov  word [rbx + rax], OP_NOP
.f_done:
    mov  byte [p2_changed], 1
    lea  r12d, [r15d + 1]
    jmp  .rec
.f_to_if:
    mov  word [rbx], OP_IF
    mov  byte [p2_changed], 1
    mov  r12d, r15d
    jmp  .rec
.f_elif:                        ; an elif: only its branch goes
    call p2_nop
    mov  byte [p2_changed], 1
    mov  r12d, r15d
    jmp  .rec
.changed_next:
    mov  byte [p2_changed], 1
    jmp  .next
.out:
    ret

; ---- pass 4: else + if -> elif ------------------------------------------------------------------------------------------
; ECX = a record index: EAX = the first record at or after it that is not an OP_NOP (the record count when none)
p2_skipnop:
.l:
    cmp  ecx, r13d
    jae  .e
    mov  eax, ecx
    shl  rax, 5
    lea  r9, [fl_buf]
    cmp  word [r9 + rax], OP_NOP
    jne  .e
    inc  ecx
    jmp  .l
.e:
    mov  eax, ecx
    ret

p2_elif:
    mov  r13d, [fl_n]
    xor  r12d, r12d
.rec:
    cmp  r12d, r13d
    jae  .out
    call p2_rec
    cmp  word [rbx], OP_ELSE
    jne  .next
    lea  ecx, [r12d + 1]
    call p2_skipnop
    cmp  eax, r13d
    jae  .next
    mov  r14d, eax              ; the record behind the else
    shl  rax, 5
    lea  rsi, [fl_buf]
    add  rsi, rax
    cmp  word [rsi], OP_IF
    jne  .next
    lea  ecx, [r14d + 1]
    mov  edx, 1
    call p2_find                ; the endif of that inner chain
    cmp  eax, r13d
    jae  .next
    mov  r15d, eax
    lea  ecx, [r15d + 1]
    call p2_skipnop             ; right behind it: the endif of the outer chain, nothing else in the else
    cmp  eax, r13d
    jae  .next
    shl  rax, 5
    lea  rdx, [fl_buf]
    cmp  word [rdx + rax], OP_ENDIF
    jne  .next
    mov  rax, [rsi + 8]         ; the else takes the condition of the inner if
    mov  [rbx + 8], rax
    mov  rax, [rsi + 16]
    mov  [rbx + 16], rax
    mov  rax, [rsi + 24]
    mov  [rbx + 24], rax
    mov  al, [rsi + 2]
    mov  [rbx + 2], al
    mov  al, [rsi + 3]
    mov  [rbx + 3], al
    mov  eax, [rsi + 4]
    mov  [rbx + 4], eax
    mov  word [rbx], OP_ELIF
    mov  word [rsi], OP_NOP     ; the inner if and its endif go
    mov  eax, r15d
    shl  rax, 5
    lea  rdx, [fl_buf]
    mov  word [rdx + rax], OP_NOP
    mov  byte [p2_changed], 1
    jmp  .rec                   ; the same record again: an elif now, and the chain may go on
.next:
    inc  r12d
    jmp  .rec
.out:
    ret

; ---- pass 5: variables that are never read ------------------------------------------------------------------------------
; RAX = an operand: marks a variable as read
p2_markread:
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_VAR
    jne  .r
    mov  rdx, IMM_MASK
    and  rdx, rax
    cmp  rdx, SYM_MAX
    jae  .r
    lea  rcx, [p2_rd]
    mov  byte [rcx + rdx], 1
.r:
    ret

; RAX = an operand: EAX = 1 when evaluating it can not fail and has no effect
p2_pure:
    push rbx
    mov  rbx, rax
    shr  rax, 56
    cmp  eax, KIND_TEMP
    je   .t
    mov  eax, 1
    pop  rbx
    ret
.t:
    mov  rax, rbx
    mov  rcx, IMM_MASK
    and  rax, rcx
    lea  rdx, [p2_dd]
    mov  eax, [rdx + rax*4]
    test eax, eax
    jz   .no
    dec  eax
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .move
    cmp  eax, OP_ADD
    jb   .no
    cmp  eax, OP_MOD
    ja   .no
    push rax
    mov  rax, [rbx + 16]
    call p2_pure
    mov  ecx, eax
    pop  rax
    test ecx, ecx
    jz   .no
    push rax
    mov  rax, [rbx + 24]
    call p2_pure
    mov  ecx, eax
    pop  rax
    test ecx, ecx
    jz   .no
    cmp  eax, OP_DIV
    jb   .yes
    mov  rax, [rbx + 24]        ; a division: the divisor must be a number other than 0
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_IMM
    jne  .no
    shl  rax, 8
    jz   .no
    jmp  .yes
.move:
    mov  rax, [rbx + 16]
    call p2_pure
    pop  rbx
    ret
.yes:
    mov  eax, 1
    pop  rbx
    ret
.no:
    xor  eax, eax
    pop  rbx
    ret

; RAX = an operand: the records that compute it go (it was checked to be free of effects)
p2_nop_tree:
    push rbx
    mov  rbx, rax
    shr  rax, 56
    cmp  eax, KIND_TEMP
    jne  .r
    mov  rax, rbx
    mov  rcx, IMM_MASK
    and  rax, rcx
    lea  rdx, [p2_dd]
    mov  eax, [rdx + rax*4]
    test eax, eax
    jz   .r
    dec  eax
    shl  rax, 5
    lea  rbx, [fl_buf]
    add  rbx, rax
    movzx eax, word [rbx]
    cmp  eax, OP_NOP
    je   .r
    mov  word [rbx], OP_NOP
    cmp  eax, OP_MOVE
    je   .one
    mov  rax, [rbx + 16]
    call p2_nop_tree
    mov  rax, [rbx + 24]
    call p2_nop_tree
    jmp  .r
.one:
    mov  rax, [rbx + 16]
    call p2_nop_tree
.r:
    pop  rbx
    ret

; RBX = a record that stores into a variable: RDX = the symbol, ZF clear when it does; RAX = the value operand
; (MOVE: b, x += y: c)
p2_store:
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .m
    cmp  eax, OP_ADD
    jb   .no
    cmp  eax, OP_MOD
    ja   .no
    mov  rax, [rbx + 24]
    jmp  .c
.m:
    mov  rax, [rbx + 16]
.c:
    mov  rdx, [rbx + 8]
    mov  rcx, rdx
    shr  rcx, 56
    cmp  ecx, KIND_VAR
    jne  .no
    mov  rcx, IMM_MASK
    and  rdx, rcx
    cmp  rdx, SYM_MAX
    jae  .no
    cmp  eax, eax               ; (set ZF to 1 = "no" for the caller: see below)
    test rsp, rsp               ; ZF clear
    ret
.no:
    cmp  eax, eax               ; ZF set
    ret

p2_dead:
    mov  r13d, [fl_n]
    lea  rdi, [p2_rd]
    mov  ecx, SYM_MAX
    xor  eax, eax
    rep  stosb
    lea  rdi, [p2_dd]
    mov  ecx, FL_MAX
    rep  stosd
    xor  r12d, r12d
.scan:                          ; temporaries' records, and every read
    cmp  r12d, r13d
    jae  .scanned
    call p2_rec
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .s_move
    cmp  eax, OP_ADD
    jb   .s_more
    cmp  eax, OP_MOD
    jbe  .s_bin
.s_more:
    cmp  eax, OP_TSET
    je   .s_tset
    cmp  eax, OP_DECL
    je   .s_tdecl
    cmp  eax, OP_TLEN
    je   .s_tlen
    cmp  eax, OP_BOOL
    je   .s_bool
    cmp  eax, OP_BSHIFT
    je   .s_bool
    cmp  eax, OP_BFROM
    je   .s_bool
    cmp  eax, OP_BTONUM
    je   .s_bool
    cmp  eax, OP_BSLICE
    je   .s_bool
    cmp  eax, OP_BHI
    je   .s_a
    cmp  eax, OP_TIDX
    je   .s_tidx
    cmp  eax, OP_FOR
    je   .s_for
    cmp  eax, OP_IF
    je   .s_bc
    cmp  eax, OP_ELIF
    je   .s_bc
    cmp  eax, OP_WHILE
    je   .s_bc
    cmp  eax, OP_UNTIL
    je   .s_bc
    cmp  eax, OP_ARG
    je   .s_a
    cmp  eax, OP_PARAM
    je   .s_a
    cmp  eax, OP_CALL
    je   .s_call
    cmp  eax, OP_RET
    jne  .s_next
    test byte [rbx + 3], 1
    jz   .s_next
.s_a:
    mov  rax, [rbx + 8]
    call p2_markread
    jmp  .s_next
.s_tset:                        ; text assignment: the variable and the value are read (a text variable is never removed)
    mov  rax, [rbx + 16]
    call p2_markread
    jmp  .s_a
.s_bool:                        ; bool a < b reads both operands
    mov  rax, [rbx + 16]
    call p2_markread
    mov  rax, [rbx + 24]
    call p2_markread
    jmp  .s_next
.s_tlen:                        ; text.length reads the text variable
    mov  rax, [rbx + 16]
    call p2_markread
    jmp  .s_next
.s_tidx:                        ; text[i] reads the text variable and the index
    mov  rax, [rbx + 16]
    call p2_markread
    mov  rax, [rbx + 24]
    call p2_markread
    jmp  .s_next
.s_tdecl:
    cmp  byte [rbx + 2], 0
    je   .s_next
    jmp  .s_a
.s_for:                         ; the loop variable is read (the loop compares it) and so is the target
    mov  rax, [rbx + 8]
    call p2_markread
    mov  rax, [rbx + 16]
    call p2_markread
    jmp  .s_next
.s_call:
    mov  rax, [rbx + 16]
    jmp  .s_def
.s_move:
    mov  rax, [rbx + 16]
    call p2_markread
    jmp  .s_dest
.s_bin:
    mov  rax, [rbx + 8]
    mov  ecx, KIND_VAR
    call p2_iskind
    je   .s_compound
    mov  rax, [rbx + 16]
    call p2_markread
.s_compound:
    mov  rax, [rbx + 24]
    call p2_markread
.s_dest:
    mov  rax, [rbx + 8]
.s_def:                         ; a temporary defined here
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_TEMP
    jne  .s_next
    mov  rcx, IMM_MASK
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  .s_next
    lea  rdx, [p2_dd]
    lea  ecx, [r12d + 1]
    mov  [rdx + rax*4], ecx
    jmp  .s_next
.s_bc:
    mov  rax, [rbx + 16]
    call p2_markread
    mov  rax, [rbx + 24]
    call p2_markread
.s_next:
    inc  r12d
    jmp  .scan
.scanned:
    xor  r12d, r12d             ; a store whose value could fail or has an effect keeps its variable
.keep:
    cmp  r12d, r13d
    jae  .kept
    call p2_rec
    call p2_store
    jz   .k_next
    push rdx
    call p2_pure
    pop  rdx
    test eax, eax
    jnz  .k_next
    lea  rcx, [p2_rd]
    mov  byte [rcx + rdx], 1
.k_next:
    inc  r12d
    jmp  .keep
.kept:
    xor  r12d, r12d
.cut:
    cmp  r12d, r13d
    jae  .out
    call p2_rec
    cmp  word [rbx], OP_DECL
    je   .decl
    call p2_store
    jz   .c_next
    lea  rcx, [p2_rd]
    cmp  byte [rcx + rdx], 0
    jne  .c_next
    call p2_nop_tree            ; RAX = the value
    mov  word [rbx], OP_NOP
    mov  byte [p2_changed], 1
    jmp  .c_next
.decl:
    mov  rdx, IMM_MASK
    and  rdx, [rbx + 8]
    cmp  rdx, SYM_MAX
    jae  .c_next
    lea  rcx, [p2_rd]
    cmp  byte [rcx + rdx], 0
    jne  .c_next
    mov  word [rbx], OP_NOP     ; the declaration; its initial store (the MOVE behind it) goes in the next steps
    mov  byte [p2_changed], 1
.c_next:
    inc  r12d
    jmp  .cut
.out:
    ret

; ---- pass 0: inline small defs ---------------------------------------------------------------------------------------
; ECX = input record index: RAX = its address
p2_inrec:
    mov  eax, ecx
    shl  rax, 5
    lea  rdx, [fl_buf]
    add  rax, rdx
    ret

; ECX = input record index: EAX = the first index at or after it that is not an OP_NOP
p2_innop:
.l:
    cmp  ecx, r13d
    jae  .e
    mov  eax, ecx
    shl  rax, 5
    lea  rdx, [fl_buf]
    cmp  word [rdx + rax], OP_NOP
    jne  .e
    inc  ecx
    jmp  .l
.e:
    mov  eax, ecx
    ret

; RSI = a record: it is appended to p2_ib.  RDI = the new record.
p2_put:
    mov  eax, [p2_on]
    mov  ecx, eax
    shl  rax, 5
    lea  rdi, [p2_ib]
    add  rdi, rax
    movups xmm0, [rsi]
    movups [rdi], xmm0
    movups xmm0, [rsi + 16]
    movups [rdi + 16], xmm0
    movzx eax, word [rdi]
    cmp  eax, OP_MOVE
    je   .a
    cmp  eax, OP_ADD
    jb   .c
    cmp  eax, OP_MOD
    jbe  .a
.c:
    cmp  eax, OP_CALL
    jne  .n
    mov  rax, [rdi + 16]
    jmp  .t
.a:
    mov  rax, [rdi + 8]
.t:
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_TEMP
    jne  .n
    mov  rdx, IMM_MASK
    and  rax, rdx
    cmp  rax, FL_MAX
    jae  .n
    lea  rdx, [p2_od]
    inc  ecx
    mov  [rdx + rax*4], ecx
.n:
    inc  dword [p2_on]
    ret

; RAX = an operand of a def body being copied: a temporary gets a number of its own in this copy
p2_remap:
    mov  rdx, rax
    shr  rdx, 56
    cmp  edx, KIND_TEMP
    jne  .r
    mov  rdx, IMM_MASK
    and  rdx, rax
    cmp  rdx, FL_MAX
    jae  .r
    lea  r8, [p2_tg]
    mov  ecx, [p2_gen]
    cmp  [r8 + rdx*4], ecx
    jne  .new
    lea  r8, [p2_tm]
    mov  eax, [r8 + rdx*4]
    jmp  .mk
.new:
    mov  [r8 + rdx*4], ecx
    mov  rax, [fl_tmp]
    inc  qword [fl_tmp]
    lea  r8, [p2_tm]
    mov  [r8 + rdx*4], eax
.mk:
    mov  rcx, KIND_TEMP
    shl  rcx, 56
    or   rax, rcx
.r:
    ret

; RAX = an operand (of a record in p2_ib): EAX = 1 when computing it calls something
p2_hascall:
    push rbx
    mov  rbx, rax
    shr  rax, 56
    cmp  eax, KIND_TEMP
    jne  .no
    mov  rax, rbx
    mov  rcx, IMM_MASK
    and  rax, rcx
    cmp  rax, FL_MAX
    jae  .yes
    lea  rdx, [p2_od]
    mov  eax, [rdx + rax*4]
    test eax, eax
    jz   .yes
    dec  eax
    shl  rax, 5
    lea  rbx, [p2_ib]
    add  rbx, rax
    movzx eax, word [rbx]
    cmp  eax, OP_MOVE
    je   .m
    cmp  eax, OP_ADD
    jb   .yes
    cmp  eax, OP_MOD
    ja   .yes
    mov  rax, [rbx + 16]
    call p2_hascall
    test eax, eax
    jnz  .yes
    mov  rax, [rbx + 24]
    call p2_hascall
    jmp  .r
.m:
    mov  rax, [rbx + 16]
    call p2_hascall
    jmp  .r
.yes:
    mov  eax, 1
    jmp  .r
.no:
    xor  eax, eax
.r:
    pop  rbx
    ret

; the def that just ended (its ENDDEF is the last record of p2_ib): may it be inlined?
p2_finish:
    mov  eax, [p2_curfn]
    cmp  eax, FNT_MAX
    jae  .r
    mov  esi, eax
    imul eax, eax, FNT_SIZE
    lea  rdx, [fl_fnt]
    cmp  byte [rdx + rax + 17], 0
    jne  .r                     ; (a class is not inlined: its variables are global)
    lea  rdx, [p2_fdef]
    mov  ecx, [rdx + rsi*4]
    mov  r8d, ecx
    shl  r8, 5
    lea  r9, [p2_ib]
    add  r8, r9
    mov  r10, [r8 + 16]
    lea  r11d, [ecx + r10d + 1]
    mov  edx, [p2_on]
    dec  edx
    lea  rax, [p2_fbs]
    mov  [rax + rsi*4], r11d
    lea  rax, [p2_fbe]
    mov  [rax + rsi*4], edx
    mov  eax, edx
    sub  eax, r11d
    cmp  eax, INL_MAX
    ja   .r
    xor  edi, edi
    mov  ecx, r11d
.l:
    cmp  ecx, edx
    jae  .ok
    mov  eax, ecx
    shl  rax, 5
    lea  r9, [p2_ib]
    add  rax, r9
    movzx r8d, word [rax]
    cmp  r8d, OP_CALL
    je   .r
    cmp  r8d, OP_DEF
    je   .r
    cmp  r8d, OP_FOR
    je   .r                     ; (a def with a for loop is not inlined)
    cmp  r8d, OP_TSET
    je   .r                     ; (nor one with text)
    cmp  r8d, OP_TLEN
    je   .r
    cmp  r8d, OP_BOOL
    je   .r                     ; (nor one with bool)
    cmp  r8d, OP_BCHAIN
    je   .r
    cmp  r8d, OP_BSHIFT
    je   .r
    cmp  r8d, OP_BFROM
    je   .r
    cmp  r8d, OP_BTONUM
    je   .r
    cmp  r8d, OP_BSLICE
    je   .r
    cmp  r8d, OP_BHI
    je   .r
    cmp  r8d, OP_TIDX
    je   .r
    cmp  r8d, OP_DECL
    jne  .nd
    cmp  byte [rax + 2], 0
    jne  .r
.nd:
    cmp  r8d, OP_RET
    jne  .n
    lea  r8d, [ecx + 1]
    cmp  r8d, edx
    jne  .r                     ; a ret that is not the last record
    movzx edi, byte [rax + 3]
    and  edi, 1
.n:
    inc  ecx
    jmp  .l
.ok:
    lea  rax, [p2_fok]
    mov  byte [rax + rsi], 1
    lea  rax, [p2_fval]
    mov  [rax + rsi], dil
.r:
    ret

; RBX = the CALL record (input) at R12: EAX = 1 when it was replaced (R12 is then the last of its ARG records)
p2_try:
    push r14
    push r15
    push rbp
    push rsi
    push rdi
    mov  rax, [rbx + 8]
    mov  rcx, IMM_MASK
    and  rax, rcx
    cmp  rax, FNT_MAX
    jae  .no
    mov  r14, rax               ; the def
    lea  rdx, [p2_fok]
    cmp  byte [rdx + r14], 0
    je   .no
    mov  r15, [rbx + 24]        ; arguments
    xor  ebp, ebp
.args:                          ; the ARG records, none of them a call
    cmp  rbp, r15
    jae  .argsok
    lea  ecx, [r12d + ebp + 1]
    cmp  ecx, r13d
    jae  .no
    call p2_inrec
    cmp  word [rax], OP_ARG
    jne  .no
    mov  rax, [rax + 8]
    call p2_hascall
    test eax, eax
    jnz  .no
    inc  ebp
    jmp  .args
.argsok:
    lea  rdx, [p2_fval]
    movzx esi, byte [rdx + r14]
    mov  rax, [rbx + 16]
    shr  rax, 56
    cmp  eax, KIND_TEMP
    je   .value
    test esi, esi               ; a call as a statement of a def that returns a value: left alone
    jnz  .no
    jmp  .ok
.value:
    test esi, esi
    jz   .no
    lea  ecx, [r12d + r15d + 1]
    call p2_innop
    cmp  eax, r13d
    jae  .no
    mov  ebp, eax
    mov  ecx, eax
    call p2_inrec
    mov  rdi, rax               ; the record that uses the value
    movzx eax, word [rdi]
    cmp  eax, OP_MOVE
    je   .cm
    cmp  eax, OP_RET
    je   .cr
    cmp  eax, OP_DECL
    jne  .no
    lea  ecx, [ebp + 1]
    call p2_innop
    cmp  eax, r13d
    jae  .no
    mov  ecx, eax
    call p2_inrec
    cmp  word [rax], OP_MOVE
    jne  .no
    mov  rdx, [rax + 8]
    cmp  rdx, [rdi + 8]
    jne  .no
    mov  rdx, [rax + 16]
    cmp  rdx, [rbx + 16]
    jne  .no
    jmp  .ok
.cm:
    mov  rdx, [rdi + 8]
    shr  rdx, 56
    cmp  edx, KIND_VAR
    jne  .no
    mov  rdx, [rdi + 16]
    cmp  rdx, [rbx + 16]
    jne  .no
    jmp  .ok
.cr:
    test byte [rdi + 3], 1
    jz   .no
    mov  rdx, [rdi + 8]
    cmp  rdx, [rbx + 16]
    jne  .no
.ok:                            ; room for the copy?
    lea  rdx, [p2_fbs]
    mov  eax, [rdx + r14*4]
    lea  rdx, [p2_fbe]
    mov  ecx, [rdx + r14*4]
    sub  ecx, eax
    add  ecx, r15d
    mov  eax, [p2_on]
    add  eax, ecx
    cmp  eax, FL_MAX
    ja   .no
    mov  rax, [fl_tmp]
    add  rax, rcx
    cmp  rax, FL_MAX
    ja   .no
    inc  dword [p2_gen]
    xor  ebp, ebp
.pm:                            ; parameter = argument
    cmp  rbp, r15
    jae  .body
    sub  rsp, 32
    mov  word [rsp], OP_MOVE
    mov  word [rsp + 2], 0
    mov  eax, [rbx + 4]
    mov  [rsp + 4], eax
    lea  rdx, [p2_fdef]
    mov  eax, [rdx + r14*4]
    lea  eax, [eax + ebp + 1]
    shl  rax, 5
    lea  rdx, [p2_ib]
    mov  rax, [rdx + rax + 8]
    mov  [rsp + 8], rax
    lea  ecx, [r12d + ebp + 1]
    call p2_inrec
    mov  rax, [rax + 8]
    mov  [rsp + 16], rax
    mov  qword [rsp + 24], 0
    mov  rsi, rsp
    call p2_put
    add  rsp, 32
    inc  ebp
    jmp  .pm
.body:
    lea  rdx, [p2_fbs]
    mov  ebp, [rdx + r14*4]
.bl:
    lea  rdx, [p2_fbe]
    cmp  ebp, [rdx + r14*4]
    jae  .bdone
    mov  eax, ebp
    shl  rax, 5
    lea  rdx, [p2_ib]
    add  rax, rdx
    sub  rsp, 32
    movups xmm0, [rax]
    movups [rsp], xmm0
    movups xmm0, [rax + 16]
    movups [rsp + 16], xmm0
    mov  eax, [rbx + 4]
    mov  [rsp + 4], eax
    movzx eax, word [rsp]
    cmp  eax, OP_DECL
    je   .b_decl
    cmp  eax, OP_RET
    je   .b_ret
    mov  rax, [rsp + 8]
    call p2_remap
    mov  [rsp + 8], rax
    mov  rax, [rsp + 16]
    call p2_remap
    mov  [rsp + 16], rax
    mov  rax, [rsp + 24]
    call p2_remap
    mov  [rsp + 24], rax
    jmp  .b_put
.b_decl:                        ; the declaration stays in the def; a variable without a value starts at 0 on every call
    test byte [rsp + 3], P2_NOINIT
    jz   .b_skip
    mov  word [rsp], OP_MOVE
    mov  byte [rsp + 3], 0
    mov  rax, KIND_IMM
    shl  rax, 56
    mov  [rsp + 16], rax
    mov  qword [rsp + 24], 0
    jmp  .b_put
.b_ret:                         ; ret value  ->  the call's value
    test byte [rsp + 3], 1
    jz   .b_skip
    mov  rax, [rsp + 8]
    call p2_remap
    mov  [rsp + 16], rax
    mov  rax, [rbx + 16]
    mov  [rsp + 8], rax
    mov  word [rsp], OP_MOVE
    mov  byte [rsp + 3], 0
    mov  qword [rsp + 24], 0
.b_put:
    mov  rsi, rsp
    call p2_put
.b_skip:
    add  rsp, 32
    inc  ebp
    jmp  .bl
.bdone:
    mov  byte [p2_inl_any], 1
    add  r12d, r15d             ; behind the ARG records
    mov  eax, 1
    jmp  .out
.no:
    xor  eax, eax
.out:
    pop  rdi
    pop  rsi
    pop  rbp
    pop  r15
    pop  r14
    ret

p2_inline:
    mov  r13d, [fl_n]
    mov  dword [p2_on], 0
    mov  dword [p2_gen], 0
    mov  dword [p2_curfn], 0xFFFFFFFF
    mov  byte [p2_inl_any], 0
    lea  rdi, [p2_od]
    mov  ecx, FL_MAX
    xor  eax, eax
    rep  stosd
    lea  rdi, [p2_tg]
    mov  ecx, FL_MAX
    rep  stosd
    lea  rdi, [p2_fok]
    mov  ecx, FNT_MAX
    rep  stosb
    xor  r12d, r12d
.rec:
    cmp  r12d, r13d
    jae  .done
    mov  ecx, r12d
    call p2_inrec
    mov  rbx, rax
    movzx eax, word [rbx]
    test eax, eax
    jz   .skip
    cmp  eax, OP_DEF
    je   .def
    cmp  eax, OP_ENDDEF
    je   .enddef
    cmp  eax, OP_CALL
    je   .call
.copy:
    mov  rsi, rbx
    call p2_put
.skip:
    inc  r12d
    jmp  .rec
.def:
    mov  rax, [rbx + 8]
    mov  rcx, IMM_MASK
    and  rax, rcx
    mov  [p2_curfn], eax
    cmp  rax, FNT_MAX
    jae  .copy
    lea  rdx, [p2_fdef]
    mov  ecx, [p2_on]
    mov  [rdx + rax*4], ecx
    jmp  .copy
.enddef:
    mov  rsi, rbx
    call p2_put
    call p2_finish
    mov  dword [p2_curfn], 0xFFFFFFFF
    jmp  .skip
.call:
    call p2_try
    test eax, eax
    jnz  .skip
    jmp  .copy
.done:                          ; the new records replace the old (the dropped NOPs are gone as well)
    mov  ecx, [p2_on]
    mov  [fl_n], ecx
    shl  ecx, 2
    lea  rsi, [p2_ib]
    lea  rdi, [fl_buf]
    rep  movsq
    cmp  byte [p2_inl_any], 0
    je   .out
    mov  byte [p2_changed], 1
.out:
    ret
