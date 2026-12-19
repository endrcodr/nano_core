; nlang_flags.nasm - Phase 1 of the new pipeline (source -> flags) and the flag dump tool.  See PIPELINE.md.
; Included by nlang_main.nasm after nlang_compiler.nasm (needs buffer, bytes_read, os_write_std, STR).
;
; A flag is a 32-byte record:  +0 u16 op, +2 u8 type, +3 u8 mods, +4 u32 line, +8 u64 a, +16 u64 b, +24 u64 c.
; An operand is 64 bits: the top byte is the kind (KIND_*), the low 56 bits the value (a signed number for KIND_IMM).
;
; p1_run translates the source into flags.  It only knows a subset of Nano (num variables, arithmetic, one comparison per condition,
; if/elif/else, while/until, def/ret, calls).  Anything else, and any mistake in the source, makes it give up (EAX = 1): the driver
; then lets the old compiler handle the program, so unsupported programs keep working and the error messages stay the old ones.
bits 64
default rel

FL_MAX      equ 262144          ; records
SYM_MAX     equ 4096
SYM_SIZE    equ 32              ; +0 name ptr, +8 name len (dword), +12 owner (0 global, else function index + 1), +16 1 = a tvar, +17 type (0 num, 1 str, 2 lstr)
FNT_MAX     equ 64
FNT_SIZE    equ 48              ; +0 name ptr, +8 len (dword), +12 params (dword), +16 return type (byte), +17 1 = a class
P1_BLK_MAX  equ 32
P1_BLK_SIZE equ 16              ; +0 header indent (dword), +4 body indent (dword, -1 = not seen), +8 kind (dword)

; operand kinds
KIND_NONE   equ 0
KIND_VAR    equ 1
KIND_TEMP   equ 2
KIND_IMM    equ 3
KIND_FUNC   equ 4
KIND_STR    equ 5               ; a text literal: value = its number in fl_lits (+0 pointer into the source, +8 length)
FL_LITS     equ 4096

; ops
OP_NOP      equ 0
OP_DECL     equ 1               ; a = VAR
OP_MOVE     equ 2               ; a = dst, b = src
OP_ADD      equ 3               ; a = dst, b = x, c = y
OP_SUB      equ 4
OP_MUL      equ 5
OP_DIV      equ 6
OP_MOD      equ 7
OP_IF       equ 8               ; a = comparison (CMP_*), b = x, c = y; mods bit 0 = "not"
OP_ELIF     equ 9
OP_ELSE     equ 10
OP_ENDIF    equ 11
OP_WHILE    equ 12              ; like OP_IF
OP_UNTIL    equ 13
OP_ENDLOOP  equ 14
OP_DEF      equ 15              ; a = FUNC, b = number of parameters, type = return type
OP_PARAM    equ 16              ; a = VAR
OP_ENDDEF   equ 17
OP_RET      equ 18              ; a = value, mods bit 0 = there is a value
OP_CALL     equ 19              ; a = FUNC, b = result TEMP (or NONE), c = number of arguments (OP_ARG records follow)
OP_ARG      equ 20              ; a = value
OP_MEMSIZE  equ 21              ; a = IMM: mem.size N (the arena has N bytes)
OP_FOR      equ 22              ; a = VAR (the loop variable), b = VAR / IMM (the target): for v = target:
OP_ENDFOR   equ 23
OP_TSET     equ 24              ; a = VAR (a text variable), b = VAR / STR (text), mods bit 0 = += : text assignment
OP_TLEN     equ 25              ; a = TEMP, b = VAR (a text variable): its length (s.length)
OP_TIDX     equ 26              ; a = TEMP, b = VAR (a text variable), c = VAR / IMM (a number): the character s[c], a str
OP_BOOL     equ 27              ; a = TEMP, b = operand, c = operand (0 = the value alone: true when not 0), type byte = comparison: the value of  bool a < b  (1 or 0)
OP_BCHAIN   equ 28              ; a = TEMP (a bin), b = the first term (VAR bin / STR literal), c = number of BTERM records behind it, mods bit 0 = the chain starts with  not  : the value of  [not] t0 op1 t1 op2 t2 ...  (left to right)
OP_BTERM    equ 29              ; a = a term (VAR bin / STR literal), type byte = the operator: 0 and, 1 or, 2 xor, 3 add, +4 when written  not and  etc.
OP_BSHIFT   equ 30              ; a = TEMP (a bin), b = the bin (VAR / STR / TEMP), c = the amount (IMM / VAR num), type byte: 0 <<  1 >>  2 <<<  3 >>>
OP_BFROM    equ 31              ; a = TEMP (a bin), b = the number (IMM / VAR num): bin(n)
OP_BTONUM   equ 32              ; a = TEMP (a num), b = a bin (VAR / STR / TEMP): num(b), the lowest 64 bits
OP_BSLICE   equ 33              ; a = TEMP (a bin), b = the bin VAR, c = lo (IMM / VAR / TEMP): bin[lo:hi]; the next record is a BHI
OP_BHI      equ 34              ; a = hi (IMM / VAR / TEMP): the second half of the BSLICE before it
OP_COUNT    equ 35
FNT_BUILTIN equ 60              ; the last 4 slots of the function table stand in for the built-ins: 63 = mem.get, 62 = mem.set
FN_MEMGET   equ 63
FN_MEMSET   equ 62
FN_MEMCLEAR equ 61
FN_MEMCOPY  equ 60

CMP_NZ      equ 0               ; b is not zero (c unused)
CMP_EQ      equ 1
CMP_NE      equ 2
CMP_LT      equ 3
CMP_GT      equ 4
CMP_LE      equ 5
CMP_GE      equ 6

RT_NUM      equ 0
RT_VOID     equ 0xFE
RT_UNSET    equ 0xFF

BLK_P_IF    equ 1
BLK_P_ELSE  equ 2
BLK_P_LOOP  equ 3
BLK_P_DEF   equ 4
BLK_P_FOR   equ 5

%macro PP_PUTO 1
    lea  rsi, [%1]
    mov  ecx, %1_len
    call fd_put
%endmacro
section .data
STR p1_k_mem,   "mem"
STR p1_k_fs,    "fs"
%macro FSN 1
    db %1
    times 8 - %strlen(%1) db 0
%endmacro
p1_fsnames:                     ; the fs. functions, in the order of the old compiler's fs_table (eight bytes each)
    FSN "create"
    FSN "delete"
    FSN "move"
    FSN "copy"
    FSN "rename"
    FSN "read"
    FSN "write"
    FSN "append"
    FSN "list"
    FSN "exists"
    FSN "isdir"
    FSN "mkdir"
    FSN "rmdir"
    FSN "getdir"
    FSN "getsize"
    FSN "gettime"
p1_fsinfo:                      ; per function: number of parameters (all text), result (0 num, 2 lstr, 254 none)
    db 1, 254,  1, 254,  2, 254,  2, 254,  2, 254,  1, 2,  2, 254,  2, 254
    db 1, 2,    1, 0,    1, 0,    1, 254,  1, 254,  0, 2,  1, 0,    1, 0
STR p1_k_get,   "get"
STR p1_k_length, "length"
STR p1_k_set,   "set"
STR p1_k_size,  "size"
STR p1_k_clear, "clear"
STR p1_k_copy,  "copy"
STR p1_s_memclear, "mem.clear"
STR p1_s_memcopy, "mem.copy"
STR p1_s_memget, "mem.get"
STR p1_s_memset, "mem.set"
STR p1_k_private, "private"
STR p1_k_bin,   "bin"
STR p1_k_str,   "str"
STR p1_k_lstr,  "lstr"
STR p1_k_var,   "var"
STR p1_k_tvar,  "tvar"
STR p1_k_if,    "if"
STR p1_k_elif,  "elif"
STR p1_k_else,  "else"
STR p1_k_for,   "for"
STR p1_k_while, "while"
STR p1_k_until, "until"
STR p1_k_def,   "def"
STR p1_k_class, "class"
STR p1_k_call,  "call"
STR p1_k_ret,   "ret"
STR p1_k_not,   "not"
STR p1_k_and,   "and"
STR p1_k_or,    "or"
STR p1_k_xor,   "xor"
STR p1_k_add,   "add"
STR p1_k_num,   "num"
STR p1_k_int,   "int"
section .bss
    p1_defrec resd 1
section .text
section .data
STR fl_opnames, `NOP     DECL    MOVE    ADD     SUB     MUL     DIV     MOD     IF      ELIF    ELSE    ENDIF   WHILE   UNTIL   ENDLOOP DEF     PARAM   ENDDEF  RET     CALL    ARG     MEMSIZE FOR     ENDFOR  TSET    TLEN    TIDX    BOOL    BCHAIN  BTERM   BSHIFT  BFROM   BTONUM  BSLICE  BHI     `
STR fl_cmpnames, `nz eq ne lt gt le ge `
STR fl_s_not,   `not `
STR fl_s_t,     `t`
STR fl_s_ret,   ` -> `
STR fl_s_num,   `num`
STR fl_s_void,  `void`
STR fl_s_argc,  ` args`
STR fl_s_msg_unsup, `nlang: --flags: this program uses something the new front end does not handle yet (the old compiler would take it)\n`
; reserved words: a name that is one of these is never a variable or a def name here
p1_reserved:
    db 3, "var"
    db 3, "int"
    db 3, "num"
    db 3, "str"
    db 4, "lstr"
    db 4, "list"
    db 4, "tvar"
    db 4, "bool"
    db 3, "bin"
    db 4, "text"
    db 2, "if"
    db 4, "elif"
    db 4, "else"
    db 5, "while"
    db 5, "until"
    db 3, "for"
    db 3, "def"
    db 3, "ret"
    db 5, "class"
    db 7, "private"
    db 6, "public"
    db 6, "import"
    db 2, "fs"
    db 3, "mem"
    db 4, "call"
    db 3, "not"
    db 3, "and"
    db 2, "or"
    db 3, "xor"
    db 4, "true"
    db 5, "false"
    db 4, "exit"
    db 2, "in"
    db 0

section .bss
    fl_buf      resb FL_MAX * 32
    fl_n        resd 1
    fl_tmp      resq 1          ; temporaries made so far
    fl_syms     resb SYM_MAX * SYM_SIZE
    fl_nsym     resd 1
    fl_fnt      resb FNT_MAX * FNT_SIZE
    fl_nfn      resd 1
    p1_blk      resb P1_BLK_MAX * P1_BLK_SIZE
    p1_depth    resd 1
    p1_sp       resq 1          ; the stack pointer to go back to on give-up
    p1_curfn    resd 1          ; 0 = top level, else function index + 1
    p1_line     resd 1
    p1_nstmt    resd 1          ; statements seen (for the summary line)
    p1_hascall  resb 1
    p1_bn       resd 1          ; the terms of a bin chain read so far
    p1_blead    resb 1
    p1_bpre     resb 1
    p1_bkind    resb 1
    p1_bdepth   resb 1          ; 1 while p1_binexpr is running
    p1_bnoc     resb 1          ; 1 inside num( ): a comma is not a join
    p1_bops     resb 16
    p1_bterms   resq 17
    p1_memused  resb 1          ; a mem. function has been used
    p1_memsized resb 1          ; mem.size has been used
    p1_typed    resb 1          ; the var statement names its type
    p1_lnstart  resq 1          ; start of the current line
    p1_indent   resd 1
    p1_wstart   resq 1          ; the word just read by p1_word
    p1_wlen     resq 1
    p1_namep    resq 1
    p1_namel    resq 1
    p1_cond_not resb 1
    p1_cmpop    resb 1
    p1_indecl   resb 1          ; 1 while the value of a var declaration is read
    p1_fsidx    resb 1          ; the fs. call being read
    p1_fsmode   resb 1          ; 0 statement, 1 number value, 2 lstr value
    p1_fsparen  resb 1
    p1_fsn      resb 1
    p1_fsstart  resq 1
    p1_boolmode resb 1          ; 1 while  bool a < b  is read: no 'not', and no ':' at the end
    p1_argc     resq 1
    p1_callfn   resq 1
    p1_dstop    resq 1
    p1_asp      resq 1
    p1_stage    resq 64
    p1_stmtcall resb 1
    p1_ctype    resb 1          ; the type of the operand p1_cond_operand just read: 0 num, 1 str
    p1_ltype    resb 1
    p1_decltype resb 1          ; the type of the variable being declared: 0 num, 1 str, 2 lstr
    p1_nlits    resd 1
    fl_lits     resq FL_LITS * 2
    p1_tvar     resb 1          ; the declaration being read is a tvar
    p1_classmode resb 1         ; 1 from a class header to its end: the names declared are global
    fd_buf      resb 4194304
    fd_len      resq 1
    fd_num      resb 32
section .text

; ---- helpers ------------------------------------------------------------------------------------------------------------------

p1_bail:                        ; give up (jumped to from anywhere inside p1_run)
    mov  rsp, [p1_sp]
    mov  eax, 1
    jmp  p1_leave

; the operand  kind:value
; in: EAX = kind, RDX = value (signed)  out: RAX
p1_mkop:
    shl  rax, 56
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rdx, rcx
    or   rax, rdx
    ret

; append a record.  in: EAX = op, RDX = a, R8 = b, R9 = c, R10D = type | mods << 8
p1_emit:
    mov  ecx, [fl_n]
    cmp  ecx, FL_MAX
    jae  p1_bail
    shl  rcx, 5
    lea  rdi, [fl_buf]
    add  rdi, rcx
    mov  [rdi], ax
    mov  [rdi + 2], r10w
    mov  eax, [p1_line]
    mov  [rdi + 4], eax
    mov  [rdi + 8], rdx
    mov  [rdi + 16], r8
    mov  [rdi + 24], r9
    inc  dword [fl_n]
    ret

%macro P1_IS 1                  ; the word just read is the text %1 ?  EAX = 1 / 0
    lea  rsi, [%1]
    mov  ecx, %1_len
    call p1_wordis
    test eax, eax
%endmacro

; text.length: in: EDX = the symbol of the text variable, R12 at the '.'.  out: RAX = a temporary holding the length
p1_tlen:
    cmp  byte [p1_hascall], 0
    jne  p1_bail
    push rdx
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_length
    jz   p1_bail
    call p1_newtemp
    pop  rcx
    push rax
    mov  eax, KIND_VAR
    mov  edx, ecx
    call p1_mkop
    mov  r8, rax
    pop  rdx
    mov  eax, OP_TLEN
    xor  r9d, r9d
    xor  r10d, r10d
    push rdx
    call p1_emit
    pop  rax
    ret

; text[index]: in: EDX = the symbol of the text variable, R12 at the '['.  out: RAX = a temporary holding the character (a str)
p1_tidx:
    push rdx
    inc  r12
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    movzx eax, byte [r12]
    cmp  al, '-'
    je   .n
    sub  eax, '0'
    cmp  eax, 9
    jbe  .n
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 0
    jne  p1_bail
    mov  eax, KIND_VAR
    call p1_mkop
    jmp  .g
.n: call p1_number
    mov  rax, 0x0080000000000000
    cmp  rdx, rax
    jge  p1_bail
    neg  rax
    cmp  rdx, rax
    jl   p1_bail
    mov  eax, KIND_IMM
    call p1_mkop
.g: push rax                    ; the index
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ']'
    jne  p1_bail
    inc  r12
    call p1_newtemp
    pop  r9                     ; c = the index
    pop  rcx                    ; the symbol
    push rax
    push r9
    mov  eax, KIND_VAR
    mov  edx, ecx
    call p1_mkop
    mov  r8, rax
    pop  r9
    pop  rdx                    ; a = the temporary
    mov  eax, OP_TIDX
    xor  r10d, r10d
    push rdx
    call p1_emit
    pop  rax
    ret

; a bin value at R12: a literal 0b... / 0x... (a KIND_STR operand naming the text) or a bin variable.  out: RAX = the operand
p1_binoperand:
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '0'
    je   p1_binlit
    call p1_word
    test eax, eax
    jz   p1_bail
    cmp  r12, r13
    jae  .v
    mov  al, [r12]
    cmp  al, '('
    je   p1_bail
    cmp  al, '.'
    je   p1_bail
    cmp  al, '['
    je   .sl
.v: call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 3
    jne  p1_bail
    mov  eax, KIND_VAR
    jmp  p1_mkop
.sl:                            ; bin[lo:hi]  (bin[p] is a number: the old compiler's here)
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 3
    jne  p1_bail
    mov  eax, KIND_VAR
    call p1_mkop
    push rax                    ; the bin
    inc  r12                    ; [
    call p1_scan_call
    call p1_expr
    push rax                    ; lo
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ':'
    jne  p1_bail
    inc  r12
    call p1_expr
    push rax                    ; hi
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ']'
    jne  p1_bail
    inc  r12
    call p1_newtemp
    mov  rdx, rax
    pop  r11                    ; hi
    pop  r9                     ; lo
    pop  r8                     ; the bin
    push rdx
    push r11
    mov  eax, OP_BSLICE
    xor  r10d, r10d
    call p1_emit
    pop  rdx
    mov  eax, OP_BHI
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    pop  rax                    ; the result temporary
    ret

; a lone 0 or 1 (not followed by a letter, digit, _ or .): consumed, RAX = the IMM operand; else RAX = 0
p1_bitlit:
    cmp  r12, r13
    jae  .no
    mov  al, [r12]
    cmp  al, '0'
    je   .ok
    cmp  al, '1'
    jne  .no
.ok:
    lea  rcx, [r12 + 1]
    cmp  rcx, r13
    jae  .yes
    movzx edx, al
    movzx eax, byte [r12 + 1]
    cmp  al, '.'
    je   .no
    call p1_isid
    test eax, eax
    jnz  .no
    mov  eax, edx
.yes:
    movzx edx, al
    sub  edx, '0'
    inc  r12
    mov  eax, KIND_IMM
    jmp  p1_mkop
.no:
    xor  eax, eax
    ret

; a number argument (an IMM or a num VAR): out RAX
p1_numarg:
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    call p1_cond_operand
    cmp  byte [p1_ctype], 0
    jne  p1_bail
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_IMM
    je   .ok
    cmp  ecx, KIND_VAR
    jne  p1_bail
.ok:ret

; a bin term: bin(n), or a bin variable / literal followed by shifts  << >> <<< >>> amount     out: RAX
p1_binterm:
    lea  rax, [r12 + 4]
    cmp  rax, r13
    jae  .plain
    cmp  word [r12], 'bi'
    jne  .plain
    cmp  byte [r12 + 2], 'n'
    jne  .plain
    lea  rcx, [r12 + 3]
.sk:cmp  rcx, r13
    jae  .plain
    cmp  byte [rcx], ' '
    je   .skn
    cmp  byte [rcx], 9
    jne  .chk
.skn:
    inc  rcx
    jmp  .sk
.chk:
    cmp  byte [rcx], '('
    jne  .plain
    lea  r12, [rcx + 1]
    call p1_scan_call           ; (the numbers inside may hold calls: f(x))
    call p1_expr
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ')'
    jne  p1_bail
    inc  r12
    call p1_newtemp
    mov  rdx, rax
    pop  r8
    push rdx
    mov  eax, OP_BFROM
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    pop  rax
    push rax                    ; the term so far
    jmp  .shift
.plain:
    call p1_binoperand
    push rax                    ; the term so far
.shift:
    call p1_blanks
    lea  rcx, [r12 + 3]
    cmp  rcx, r13
    ja   .out
    mov  al, [r12]
    cmp  al, '<'
    je   .chk2
    cmp  al, '>'
    jne  .out
.chk2:
    cmp  [r12 + 1], al
    jne  .out
    xor  edx, edx
    cmp  al, '>'
    jne  .k1
    mov  edx, 1
.k1:
    cmp  [r12 + 2], al
    jne  .two
    add  edx, 2
    add  r12, 3
    jmp  .go
.two:
    add  r12, 2
.go:
    mov  [p1_bkind], dl
    call p1_numarg              ; RAX = the amount
    push rax
    call p1_newtemp
    mov  rdx, rax
    pop  r9
    pop  r8                     ; the term
    movzx r10d, byte [p1_bkind]
    push rdx
    mov  eax, OP_BSHIFT
    call p1_emit
    pop  rax
    push rax                    ; the new term
    jmp  .shift
.out:
    pop  rax
    ret

; a bin expression: [not] term { [not] and|or|xor|add term }   out: RAX = the operand (a term, or a temporary defined by a BCHAIN record)
p1_binexpr:
    cmp  byte [p1_bdepth], 0    ; its state is global: a bin expression inside another (bin( ... num( ... ) ... )) is the old compiler's
    jne  p1_bail
    mov  byte [p1_bdepth], 1
    mov  dword [p1_bn], 0
    mov  byte [p1_blead], 0
    call p1_blanks
    lea  rax, [r12 + 4]
    cmp  rax, r13
    jae  .first
    cmp  word [r12], 'no'
    jne  .first
    cmp  byte [r12 + 2], 't'
    jne  .first
    mov  al, [r12 + 3]
    cmp  al, ' '
    je   .lead
    cmp  al, 9
    jne  .first
.lead:
    add  r12, 3
    mov  byte [p1_blead], 1
    call p1_blanks
.first:
    call p1_binterm
    push rax                    ; the first term
.loop:
    call p1_blanks
    cmp  r12, r13
    jae  .done
    mov  al, [r12]
    cmp  al, 10
    je   .done
    cmp  al, 13
    je   .done
    cmp  al, '#'
    je   .done
    cmp  al, ')'
    je   .done
    cmp  al, ','
    je   .join
    call p1_word
    test eax, eax
    jz   p1_bail
    mov  byte [p1_bpre], 0
    P1_IS p1_k_not
    jz   .op
    mov  byte [p1_bpre], 4
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
.op:
    P1_IS p1_k_and
    jz   .o1
    xor  eax, eax
    jmp  .got
.o1:
    P1_IS p1_k_or
    jz   .o2
    mov  eax, 1
    jmp  .got
.o2:
    P1_IS p1_k_xor
    jz   .o3
    mov  eax, 2
    jmp  .got
.o3:
    P1_IS p1_k_add
    jz   p1_bail
    mov  eax, 3
.got:
    movzx edx, byte [p1_bpre]
    or   eax, edx
    mov  ecx, [p1_bn]
    cmp  ecx, 16
    jae  p1_bail
    lea  rdx, [p1_bops]
    mov  [rdx + rcx], al
    call p1_blanks
    call p1_binterm
    mov  ecx, [p1_bn]
    lea  rdx, [p1_bterms]
    mov  [rdx + rcx*8], rax
    inc  dword [p1_bn]
    jmp  .loop
.join:                          ; a , b  joins the bits (a , 0 / a , 1 add one bit)
    cmp  byte [p1_bnoc], 0
    jne  .done                  ; inside num( ): not a join
    inc  r12
    mov  ecx, [p1_bn]
    cmp  ecx, 16
    jae  p1_bail
    lea  rdx, [p1_bops]
    mov  byte [rdx + rcx], 8
    call p1_blanks
    call p1_bitlit
    test rax, rax
    jnz  .jt
    call p1_binterm
.jt:
    mov  ecx, [p1_bn]
    lea  rdx, [p1_bterms]
    mov  [rdx + rcx*8], rax
    inc  dword [p1_bn]
    jmp  .loop
.done:
    pop  rax
    cmp  dword [p1_bn], 0
    jne  .chain
    cmp  byte [p1_blead], 0
    je   .ret                   ; a single term
.chain:
    push rax
    call p1_newtemp
    mov  rdx, rax
    push rdx
    pop  rdx
    pop  r8                     ; the first term
    push rdx
    mov  eax, OP_BCHAIN
    mov  r9d, [p1_bn]
    movzx r10d, byte [p1_blead]
    shl  r10d, 8
    call p1_emit
    xor  esi, esi
.t: cmp  esi, [p1_bn]
    jae  .emitted
    lea  rdx, [p1_bterms]
    mov  rdx, [rdx + rsi*8]
    lea  rcx, [p1_bops]
    movzx r10d, byte [rcx + rsi]
    mov  eax, OP_BTERM
    xor  r8d, r8d
    xor  r9d, r9d
    push rsi
    call p1_emit
    pop  rsi
    inc  esi
    jmp  .t
.emitted:
    pop  rax
.ret:
    mov  byte [p1_bdepth], 0
    ret

; 0b1010 / 0x3F (the text is checked here; Phase 3 reads it with the old compiler's own routine)
p1_binlit:
    lea  rax, [r12 + 3]
    cmp  rax, r13
    ja   p1_bail
    mov  al, [r12 + 1]
    or   al, 0x20
    mov  r9d, 1
    cmp  al, 'b'
    je   .go
    mov  r9d, 4
    cmp  al, 'x'
    jne  p1_bail
.go:
    mov  rdx, r12
    lea  rsi, [r12 + 2]
    xor  r10d, r10d
.c: cmp  rsi, r13
    jae  .counted
    movzx eax, byte [rsi]
    cmp  eax, '0'
    jb   .counted
    cmp  r9d, 1
    jne  .hex
    cmp  eax, '1'
    ja   .counted
    jmp  .ok
.hex:
    cmp  eax, '9'
    jbe  .ok
    or   eax, 0x20
    cmp  eax, 'a'
    jb   .counted
    cmp  eax, 'f'
    ja   .counted
.ok:
    inc  r10
    inc  rsi
    jmp  .c
.counted:
    test r10, r10
    jz   p1_bail
    cmp  rsi, r13
    jae  .sized
    mov  al, [rsi]
    cmp  al, '_'
    je   p1_bail
    cmp  al, '.'
    je   p1_bail
    cmp  al, '0'
    jb   .sized
    cmp  al, '9'
    jbe  p1_bail
    or   al, 0x20
    cmp  al, 'a'
    jb   .sized
    cmp  al, 'z'
    jbe  p1_bail
.sized:
    mov  rax, r10
    imul rax, r9
    cmp  rax, BIN_BITS
    ja   p1_bail
    mov  rcx, rsi
    sub  rcx, rdx               ; the length of the literal text
    mov  r12, rsi
    mov  eax, [p1_nlits]
    cmp  eax, FL_LITS
    jae  p1_bail
    shl  rax, 4
    lea  rdi, [fl_lits]
    add  rdi, rax
    mov  [rdi], rdx
    mov  [rdi + 8], rcx
    mov  edx, [p1_nlits]
    inc  dword [p1_nlits]
    mov  eax, KIND_STR
    jmp  p1_mkop

; a text literal at R12 ('...' or "..." on one line, no escapes): out: RAX = the operand (KIND_STR), RCX = its length
p1_literal:
    cmp  r12, r13
    jae  p1_bail
    mov  al, [r12]
    cmp  al, "'"
    je   .o
    cmp  al, '"'
    jne  p1_bail
.o: inc  r12
    mov  rdx, r12
.s: cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], 10
    je   p1_bail
    cmp  [r12], al
    je   .c
    inc  r12
    jmp  .s
.c: mov  rcx, r12
    sub  rcx, rdx
    inc  r12
    cmp  rcx, LSTR_MAX
    ja   p1_bail
    mov  eax, [p1_nlits]
    cmp  eax, FL_LITS
    jae  p1_bail
    shl  rax, 4
    lea  rdi, [fl_lits]
    add  rdi, rax
    mov  [rdi], rdx
    mov  [rdi + 8], rcx
    mov  edx, [p1_nlits]
    inc  dword [p1_nlits]
    push rcx
    mov  eax, KIND_STR
    call p1_mkop
    pop  rcx
    ret

; a new temporary: RAX = its operand
p1_newtemp:
    mov  rdx, [fl_tmp]
    inc  qword [fl_tmp]
    mov  eax, KIND_TEMP
    jmp  p1_mkop

; blanks (spaces, tabs) at R12 skipped
p1_blanks:
    cmp  r12, r13
    jae  .r
    mov  al, [r12]
    cmp  al, ' '
    je   .s
    cmp  al, 9
    jne  .r
.s: inc  r12
    jmp  p1_blanks
.r: ret

; EAX = 1 when AL is a letter, digit or underscore
p1_isid:
    cmp  al, '_'
    je   .y
    cmp  al, '0'
    jb   .n
    cmp  al, '9'
    jbe  .y
    cmp  al, 'A'
    jb   .n
    cmp  al, 'Z'
    jbe  .y
    cmp  al, 'a'
    jb   .n
    cmp  al, 'z'
    ja   .n
.y: mov  eax, 1
    ret
.n: xor  eax, eax
    ret

; a word (letters, digits, underscore; not starting with a digit) at R12 -> [p1_wstart], [p1_wlen], R12 moved.  EAX = 1, or 0 (R12 unchanged)
p1_word:
    cmp  r12, r13
    jae  .no
    movzx eax, byte [r12]
    cmp  al, '0'
    jb   .st
    cmp  al, '9'
    jbe  .no
.st:
    call p1_isid
    test eax, eax
    jz   .no
    mov  rdx, r12
.l: inc  r12
    cmp  r12, r13
    jae  .e
    movzx eax, byte [r12]
    call p1_isid
    test eax, eax
    jnz  .l
.e: mov  [p1_wstart], rdx
    mov  rax, r12
    sub  rax, rdx
    cmp  rax, 255
    ja   p1_bail                ; too long a name: the old compiler words the error
    mov  [p1_wlen], rax
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; does the word [p1_wstart]/[p1_wlen] equal the literal at RSI, length RCX?  EAX = 1 / 0
p1_wordis:
    cmp  rcx, [p1_wlen]
    jne  .n
    mov  rdi, [p1_wstart]
    repe cmpsb
    jne  .n
    mov  eax, 1
    ret
.n: xor  eax, eax
    ret


; end of the statement: only blanks, then the end of the line or a # comment
p1_end:
    call p1_blanks
    cmp  r12, r13
    jae  .ok
    mov  al, [r12]
    cmp  al, 10
    je   .ok
    cmp  al, 13
    je   .ok
    cmp  al, '#'
    je   .ok
    jmp  p1_bail
.ok:
    ret

; is the word [p1_wstart]/[p1_wlen] reserved?  EAX = 1 / 0 (names starting with two underscores are reserved too)
p1_isreserved:
    mov  rax, [p1_wlen]
    cmp  rax, 2
    jb   .tab
    mov  rdx, [p1_wstart]
    cmp  word [rdx], '__'
    je   .y
.tab:
    lea  r8, [p1_reserved]
.l: movzx ecx, byte [r8]
    test ecx, ecx
    jz   .n
    cmp  rcx, [p1_wlen]
    jne  .nx
    lea  rsi, [r8 + 1]
    mov  rdi, [p1_wstart]
    push rcx
    repe cmpsb
    pop  rcx
    je   .y
.nx:
    lea  r8, [r8 + rcx + 1]
    jmp  .l
.y: mov  eax, 1
    ret
.n: xor  eax, eax
    ret

; the variable [p1_wstart]/[p1_wlen] that is visible here (a local of the current def, then a global).  EAX = symbol index + 1, or 0
p1_findvar:
    mov  ecx, [fl_nsym]
    mov  r9d, [p1_curfn]
    test r9d, r9d
    jz   .glob
    mov  edx, ecx
.l1:test edx, edx
    jz   .glob
    dec  edx
    imul r8d, edx, SYM_SIZE
    lea  r10, [fl_syms]
    add  r10, r8
    cmp  [r10 + 12], r9d
    jne  .l1
    call p1_symeq
    test eax, eax
    jz   .l1
    lea  eax, [edx + 1]
    ret
.glob:
    mov  edx, [fl_nsym]
.l2:test edx, edx
    jz   .none
    dec  edx
    imul r8d, edx, SYM_SIZE
    lea  r10, [fl_syms]
    add  r10, r8
    cmp  dword [r10 + 12], 0
    jne  .l2
    call p1_symeq
    test eax, eax
    jz   .l2
    lea  eax, [edx + 1]
    ret
.none:
    xor  eax, eax
    ret

; does the symbol at R10 have the name of the current word?  (keeps EDX, R9)
p1_symeq:
    mov  rax, [p1_wlen]
    cmp  eax, [r10 + 8]
    jne  .n
    push rdx
    push r9
    mov  rsi, [r10]
    mov  rdi, [p1_wstart]
    mov  rcx, rax
    repe cmpsb
    pop  r9
    pop  rdx
    jne  .n
    mov  eax, 1
    ret
.n: xor  eax, eax
    ret

; the function named like the current word.  EAX = function index + 1, or 0
p1_findfn:
    mov  edx, [fl_nfn]
.l: test edx, edx
    jz   .none
    dec  edx
    imul r8d, edx, FNT_SIZE
    lea  r10, [fl_fnt]
    add  r10, r8
    mov  rax, [p1_wlen]
    cmp  eax, [r10 + 8]
    jne  .l
    push rdx
    mov  rsi, [r10]
    mov  rdi, [p1_wstart]
    mov  rcx, rax
    repe cmpsb
    pop  rdx
    jne  .l
    lea  eax, [edx + 1]
    ret
.none:
    xor  eax, eax
    ret

; declare the variable [p1_wstart]/[p1_wlen] here.  Gives up when the name is taken (a variable visible here, or a def) or reserved.
; out: RAX = the VAR operand
p1_declare:
    call p1_isreserved
    test eax, eax
    jnz  p1_bail
    call p1_findvar
    test eax, eax
    jnz  p1_bail
    call p1_findfn
    test eax, eax
    jnz  p1_bail
    mov  ecx, [fl_nsym]
    cmp  ecx, SYM_MAX
    jae  p1_bail
    imul eax, ecx, SYM_SIZE
    lea  rdi, [fl_syms]
    add  rdi, rax
    mov  rax, [p1_wstart]
    mov  [rdi], rax
    mov  rax, [p1_wlen]
    mov  [rdi + 8], eax
    mov  eax, [p1_curfn]
    cmp  byte [p1_classmode], 0
    je   .scope
    xor  eax, eax               ; the names of a class are global
.scope:
    mov  [rdi + 12], eax
    mov  al, [p1_tvar]
    mov  [rdi + 16], al
    mov  byte [p1_tvar], 0
    mov  al, [p1_decltype]
    mov  [rdi + 17], al
    mov  edx, [fl_nsym]
    inc  dword [fl_nsym]
    mov  eax, KIND_VAR
    jmp  p1_mkop

; ---- numbers, atoms, expressions ------------------------------------------------------------------------------------------------

; a decimal number at R12 (not followed by a letter, digit or underscore), up to 18 digits, optional leading '-'.  out: RDX = value
p1_number:
    xor  r8d, r8d               ; negative?
    cmp  byte [r12], '-'
    jne  .d
    mov  r8d, 1
    inc  r12
.d: xor  edx, edx
    xor  ecx, ecx
    lea  rax, [r12 + 2]         ; 0x... : hexadecimal (as in the old compiler, 0x or 0X)
    cmp  rax, r13
    ja   .l
    cmp  byte [r12], '0'
    jne  .l
    movzx eax, byte [r12 + 1]
    or   eax, 0x20
    cmp  eax, 'x'
    jne  .l
    add  r12, 2
.hx:
    cmp  r12, r13
    jae  .end
    movzx eax, byte [r12]
    mov  r9d, eax
    sub  eax, '0'
    cmp  eax, 9
    jbe  .hv
    mov  eax, r9d
    or   eax, 0x20
    sub  eax, 'a'
    cmp  eax, 5
    ja   .end
    add  eax, 10
.hv:
    cmp  ecx, 15                ; (more digits than that are left to the old compiler)
    jae  p1_bail
    shl  rdx, 4
    add  rdx, rax
    inc  ecx
    inc  r12
    jmp  .hx
.l: cmp  r12, r13
    jae  .end
    movzx eax, byte [r12]
    sub  eax, '0'
    cmp  eax, 9
    ja   .end
    cmp  ecx, 18
    jae  p1_bail
    imul rdx, rdx, 10
    add  rdx, rax
    inc  ecx
    inc  r12
    jmp  .l
.end:
    test ecx, ecx
    jz   p1_bail
    cmp  r12, r13
    jae  .ok
    movzx eax, byte [r12]
    call p1_isid
    test eax, eax
    jnz  p1_bail                ; 0x.., 12abc, ...
.ok:
    test r8d, r8d
    jz   .pos
    neg  rdx
.pos:
    ret

; an atom: a number, a variable, or a call f(args).  out: RAX = operand
p1_atom:
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    movzx eax, byte [r12]
    cmp  al, '-'
    je   .num
    sub  eax, '0'
    cmp  eax, 9
    jbe  .num
    call p1_word
    test eax, eax
    jz   p1_bail
    cmp  r12, r13
    jae  .var
    mov  al, [r12]
    cmp  al, '('
    je   .paren
    cmp  al, '.'
    je   .dot
    P1_IS p1_k_call
    jnz  .callname
    mov  al, [r12]
    cmp  al, '['
    je   .bidx
.var:
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 0
    jne  p1_bail                ; text is not a number
    mov  eax, KIND_VAR
    call p1_mkop
    cmp  byte [p1_hascall], 0
    je   .out
    push rax                    ; the expression has a call: take the value now (a call may change the variable)
    call p1_newtemp
    pop  r8
    push rax
    mov  rdx, rax
    mov  eax, OP_MOVE
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    pop  rax
.out:
    ret
.paren:
    P1_IS p1_k_num
    jz   .call
    cmp  byte [p1_hascall], 0    ; num( bin ): the bits as a number
    jne  p1_bail
    inc  r12
    call p1_blanks
    mov  byte [p1_bnoc], 1
    call p1_binexpr
    mov  byte [p1_bnoc], 0
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ')'
    jne  p1_bail
    inc  r12
    call p1_newtemp
    mov  rdx, rax
    pop  r8
    push rdx
    mov  eax, OP_BTONUM
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    pop  rax
    ret
.bidx:                          ; bin[position]: a number (the bit)
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 3
    jne  p1_bail
    cmp  byte [p1_hascall], 0
    jne  p1_bail
    call p1_tidx
    cmp  byte [p1_indecl], 0
    je   .bret
    push rax                    ; in a declaration the old compiler writes the code of  b[i]  twice when an operator follows: left to it
    call p1_blanks
    cmp  r12, r13
    jae  .bok
    mov  cl, [r12]
    cmp  cl, '+'
    je   p1_bail
    cmp  cl, '-'
    je   p1_bail
    cmp  cl, '*'
    je   p1_bail
    cmp  cl, '/'
    je   p1_bail
    cmp  cl, '%'
    je   p1_bail
.bok:
    pop  rax
.bret:
    ret
.dot:                           ; text.length, or mem.get(...)
    call p1_findvar
    test eax, eax
    jz   .dotmem
    dec  eax
    imul r8d, eax, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 0
    je   .dotmem
    cmp  byte [p1_hascall], 0
    jne  p1_bail
    push rax                    ; the symbol
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_length
    jz   p1_bail
    call p1_newtemp
    mov  rdx, rax
    pop  rcx
    push rdx
    mov  eax, KIND_VAR
    mov  edx, ecx
    call p1_mkop
    mov  r8, rax
    pop  rdx
    mov  eax, OP_TLEN
    xor  r9d, r9d
    xor  r10d, r10d
    push rdx
    call p1_emit
    pop  rax
    ret
.dotmem:
    P1_IS p1_k_fs
    jz   .dmem
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_fsfind
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, 1
    jmp  p1_fscall
.dmem:
    P1_IS p1_k_mem
    jz   p1_bail
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_get
    jz   p1_bail
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '('
    jne  p1_bail
    mov  byte [p1_memused], 1
    mov  eax, FN_MEMGET
    jmp  .callgo
.num:
    call p1_number
    mov  rax, 0x0080000000000000
    cmp  rdx, rax
    jge  p1_bail
    neg  rax
    cmp  rdx, rax
    jl   p1_bail
    mov  eax, KIND_IMM
    jmp  p1_mkop
.callname:                      ; call NAME(args): runs a class
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '('
    jne  p1_bail
    call p1_findfn
    test eax, eax
    jz   p1_bail
    dec  eax
    imul ecx, eax, FNT_SIZE
    lea  rdx, [fl_fnt]
    cmp  byte [rdx + rcx + 17], 0
    je   p1_bail                ; call needs a class
    jmp  .callgo
.call:
    call p1_findfn
    test eax, eax
    jz   p1_bail
    dec  eax
    imul ecx, eax, FNT_SIZE
    lea  rdx, [fl_fnt]
    cmp  byte [rdx + rcx + 17], 0
    jne  p1_bail                ; a class is not called like a function
.callgo:
    push rax                    ; the function
    movzx eax, byte [p1_stmtcall]
    mov  byte [p1_stmtcall], 0
    push rax                    ; 1 = a call statement (no value wanted)
    inc  r12                    ; (
    mov  rax, [p1_asp]
    push rax                    ; where this call's arguments start in the staging area
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ')'
    jne  .arg
    inc  r12
    jmp  .finish
.arg:
    call p1_expr
    mov  rdx, [p1_asp]
    cmp  rdx, 64
    jae  p1_bail
    lea  rcx, [p1_stage]
    mov  [rcx + rdx * 8], rax
    inc  qword [p1_asp]
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    mov  al, [r12]
    inc  r12
    cmp  al, ','
    je   .arg
    cmp  al, ')'
    jne  p1_bail
.finish:
    pop  r11                    ; start in the staging area
    pop  rax                    ; statement?
    pop  rbx                    ; the function
    mov  [p1_callfn], rbx
    mov  rcx, [p1_asp]
    sub  rcx, r11               ; the number of arguments
    mov  [p1_argc], rcx
    mov  [p1_dstop], r11
    imul r10d, ebx, FNT_SIZE
    lea  r9, [fl_fnt]
    add  r10, r9
    cmp  ecx, [r10 + 12]
    jne  p1_bail
    test eax, eax
    jnz  .nores
    cmp  byte [r10 + 16], RT_NUM
    jne  p1_bail                ; used as a value: the function has to return a number
    call p1_newtemp
    jmp  .have
.nores:
    xor  eax, eax
.have:
    push rax                    ; the result operand
    mov  rdx, [p1_callfn]
    push rdx
    mov  eax, KIND_FUNC
    call p1_mkop
    mov  rdx, rax
    pop  rax
    mov  r8, [rsp]
    mov  r9, [p1_argc]
    xor  r10d, r10d
    mov  eax, OP_CALL
    call p1_emit
    xor  ebx, ebx               ; the arguments, in order
.ea:
    cmp  rbx, [p1_argc]
    jae  .eadone
    mov  rax, [p1_dstop]
    add  rax, rbx
    lea  rcx, [p1_stage]
    mov  rdx, [rcx + rax * 8]
    mov  eax, OP_ARG
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    inc  rbx
    jmp  .ea
.eadone:
    mov  rax, [p1_dstop]
    mov  [p1_asp], rax          ; the arguments are used up
    pop  rax                    ; the result
    ret

; the word just read is an fs. function name: out: EAX = its number + 1, 0 when it is none
p1_fsfind:
    mov  rcx, [p1_wlen]
    cmp  rcx, 7
    ja   .no
    lea  rdx, [p1_fsnames]
    xor  r8d, r8d
.n: cmp  r8d, 16
    jae  .no
    mov  rsi, [p1_wstart]
    xor  r9d, r9d
.c: cmp  r9, rcx
    jae  .end
    mov  al, [rsi + r9]
    cmp  al, [rdx + r9]
    jne  .s
    inc  r9
    jmp  .c
.end:
    cmp  byte [rdx + r9], 0
    jne  .s
    lea  eax, [r8 + 1]
    ret
.s: add  rdx, 8
    inc  r8d
    jmp  .n
.no:
    xor  eax, eax
    ret

; fs.name ...: in: EAX = the function (0..15), EDX = 0 statement / 1 number value / 2 lstr value, R12 just after the name.
; Statements are  fs.write 'a', 'b'  or  fs.write('a', 'b');  values need the '(' right behind the name.  Every argument is a text literal or a text variable.
; out (values): RAX = the temporary that holds the result
p1_fscall:
    mov  [p1_fsidx], al
    mov  [p1_fsmode], dl
    lea  rcx, [p1_fsinfo]
    movzx eax, byte [p1_fsidx]
    movzx r9d, byte [rcx + rax*2 + 1]
    cmp  dl, 0
    je   .mok
    cmp  dl, 1
    jne  .m2
    test r9d, r9d
    jnz  p1_bail
    jmp  .mok
.m2:
    cmp  r9d, 2
    jne  p1_bail
.mok:
    mov  rax, [p1_asp]
    mov  [p1_fsstart], rax
    mov  byte [p1_fsparen], 0
    mov  byte [p1_fsn], 0
    cmp  r12, r13
    jae  .bare
    cmp  byte [r12], '('
    jne  .bare
    inc  r12
    mov  byte [p1_fsparen], 1
    jmp  .loop
.bare:
    cmp  byte [p1_fsmode], 0
    jne  p1_bail                ; a value needs its '('
.loop:
    lea  rcx, [p1_fsinfo]
    movzx eax, byte [p1_fsidx]
    movzx ecx, byte [rcx + rax*2]
    movzx edx, byte [p1_fsn]
    cmp  edx, ecx
    jae  .done
    test edx, edx
    jz   .first
    call p1_blanks
    mov  al, ','
    call p1_expect_ch
.first:
    call p1_blanks
    call p1_fsarg
    inc  byte [p1_fsn]
    jmp  .loop
.done:
    call p1_blanks
    cmp  byte [p1_fsparen], 0
    je   .emit
    mov  al, ')'
    call p1_expect_ch
.emit:
    cmp  byte [p1_fsmode], 0
    jne  .rec
    call p1_end
.rec:
    movzx eax, byte [p1_fsidx]
    add  eax, FS_ID_BASE
    mov  [p1_callfn], rax
    mov  rcx, [p1_asp]
    sub  rcx, [p1_fsstart]
    mov  [p1_argc], rcx
    mov  rax, [p1_fsstart]
    mov  [p1_dstop], rax
    xor  eax, eax
    cmp  byte [p1_fsmode], 0
    je   p1_atom.have
    call p1_newtemp
    jmp  p1_atom.have

; an argument of an fs. call: a text literal or a text variable, into the staging area
p1_fsarg:
    cmp  r12, r13
    jae  p1_bail
    mov  al, [r12]
    cmp  al, "'"
    je   .lit
    cmp  al, '"'
    je   .lit
    call p1_word
    test eax, eax
    jz   p1_bail
    cmp  r12, r13
    jae  .v
    mov  al, [r12]
    cmp  al, '('
    je   p1_bail
    cmp  al, '.'
    je   p1_bail
    cmp  al, '['
    je   p1_bail
.v: call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    movzx ecx, byte [r9 + r8 + 17]
    dec  ecx
    cmp  ecx, 1
    ja   p1_bail
    mov  eax, KIND_VAR
    call p1_mkop
    jmp  .st
.lit:
    call p1_literal
.st:
    call p1_stage_push
    jmp  p1_blanks

; an argument of a mem. statement: an expression, into the staging area, blanks after it
p1_mem_arg:
    call p1_expr
    call p1_stage_push
    jmp  p1_blanks

; AL = the character that must come next (it is consumed)
p1_expect_ch:
    cmp  r12, r13
    jae  p1_bail
    cmp  [r12], al
    jne  p1_bail
    inc  r12
    ret

; RAX = an argument operand: into the staging area
p1_stage_push:
    mov  rdx, [p1_asp]
    cmp  rdx, 64
    jae  p1_bail
    lea  rcx, [p1_stage]
    mov  [rcx + rdx * 8], rax
    inc  qword [p1_asp]
    ret

; a term: atoms joined by * / %
p1_term:
    call p1_atom
.l: push rax
    call p1_blanks
    cmp  r12, r13
    jae  .out
    movzx eax, byte [r12]
    mov  ecx, OP_MUL
    cmp  al, '*'
    je   .op
    mov  ecx, OP_DIV
    cmp  al, '/'
    je   .op
    mov  ecx, OP_MOD
    cmp  al, '%'
    je   .op
.out:
    pop  rax
    ret
.op:
    inc  r12
    push rcx
    call p1_atom
    mov  r8, rax                ; right
    pop  rcx
    pop  rbx                    ; left
    call p1_binop
    jmp  .l

; a binary operation: ECX = op, RBX = left, R8 = right.  out: RAX = the result (a new temporary)
p1_binop:
    push rcx
    push r8
    call p1_newtemp
    mov  rdx, rax
    pop  r8
    pop  rcx
    mov  r9, r8
    mov  r8, rbx
    mov  eax, ecx
    xor  r10d, r10d
    push rdx
    call p1_emit
    pop  rax
    ret

; an expression: terms joined by + -
p1_expr:
    call p1_blanks
    lea  rax, [r12 + 5]
    cmp  rax, r13
    jae  .nb
    cmp  dword [r12], 'bool'
    jne  .nb
    mov  al, [r12 + 4]
    cmp  al, ' '
    je   p1_boolexpr
    cmp  al, 9
    je   p1_boolexpr
.nb:
    call p1_term
.l: push rax
    call p1_blanks
    cmp  r12, r13
    jae  .out
    movzx eax, byte [r12]
    mov  ecx, OP_ADD
    cmp  al, '+'
    je   .op
    mov  ecx, OP_SUB
    cmp  al, '-'
    je   .op
.out:
    pop  rax
    ret
.op:
    inc  r12
    push rcx
    call p1_term
    mov  r8, rax
    pop  rcx
    pop  rbx
    call p1_binop
    jmp  .l

; look ahead on the line: is there a '(' (a call) in the rest of it?  -> [p1_hascall]
p1_scan_call:
    mov  byte [p1_hascall], 0
    mov  rsi, r12
.l: cmp  rsi, r13
    jae  .r
    mov  al, [rsi]
    cmp  al, 10
    je   .r
    cmp  al, '('
    jne  .n
    lea  rcx, [rsi - 3]         ; num(  and  bin(  are not calls
    cmp  rcx, r12
    jb   .call
    cmp  word [rcx], 'nu'
    jne  .isbin
    cmp  byte [rcx + 2], 'm'
    jne  .call
    jmp  .bound
.isbin:
    cmp  word [rcx], 'bi'
    jne  .call
    cmp  byte [rcx + 2], 'n'
    jne  .call
.bound:
    cmp  rcx, r12
    je   .n                     ; (at the start of the scan)
    movzx eax, byte [rcx - 1]
    cmp  al, '_'
    je   .call
    cmp  al, '0'
    jb   .n
    cmp  al, '9'
    jbe  .call
    or   al, 0x20
    cmp  al, 'a'
    jb   .n
    cmp  al, 'z'
    jbe  .call
    jmp  .n
.call:
    mov  byte [p1_hascall], 1
    ret
.n: inc  rsi
    jmp  .l
.r: ret

; ---- conditions ----------------------------------------------------------------------------------------------------------------------
; [not] operand [op operand] ':'   (the operands are numbers or variables; no calls here)
; out: [p1_cond_not], [p1_cmpop], RDX = x, R8 = y (the operands are kept in memory p1_cx / p1_cy)
section .bss
    p1_cx   resq 1
    p1_cy   resq 1
section .text

p1_cond_operand:                ; out: RAX; [p1_ctype] = 0 num, 1 str
    mov  byte [p1_ctype], 0
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    movzx eax, byte [r12]
    cmp  al, '-'
    je   .num
    cmp  al, "'"
    je   .lit
    cmp  al, '"'
    je   .lit
    sub  eax, '0'
    cmp  eax, 9
    jbe  .num
    call p1_word
    test eax, eax
    jz   p1_bail
    cmp  r12, r13
    jae  .var
    mov  al, [r12]
    cmp  al, '('
    je   .cparen
    cmp  al, '.'
    je   .dot
    cmp  al, '['
    je   .idx
.var:
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    movzx eax, byte [r9 + r8 + 17]
    cmp  eax, 2
    je   p1_bail                ; an lstr can not be compared
    mov  [p1_ctype], al
    mov  eax, KIND_VAR
    jmp  p1_mkop
.cparen:                        ; num( bin ): the bits as a number, as a condition operand
    P1_IS p1_k_num
    jz   p1_bail
    inc  r12
    call p1_blanks
    mov  byte [p1_bnoc], 1
    call p1_binexpr
    mov  byte [p1_bnoc], 0
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ')'
    jne  p1_bail
    inc  r12
    call p1_newtemp
    mov  rdx, rax
    pop  r8
    push rdx
    mov  eax, OP_BTONUM
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    pop  rax
    mov  byte [p1_ctype], 0
    ret
.lit:
    call p1_literal
    cmp  rcx, 8
    ja   p1_bail
    mov  byte [p1_ctype], 1
    ret
.dot:                           ; text.length
    call p1_findvar
    test eax, eax
    jz   .cfs
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 0
    je   p1_bail
    jmp  p1_tlen
.cfs:                           ; fs.exists(x) ... : a number
    P1_IS p1_k_fs
    jz   p1_bail
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_fsfind
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, 1
    call p1_fscall
    mov  byte [p1_ctype], 0
    ret
.idx:                           ; text[i]
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    movzx eax, byte [r9 + r8 + 17]
    test eax, eax
    jz   p1_bail
    mov  byte [p1_ctype], 1
    cmp  eax, 3
    jne  .idx2
    mov  byte [p1_ctype], 0     ; the bit of a bin is a number
.idx2:
    jmp  p1_tidx
.num:
    call p1_number
    mov  rax, 0x0080000000000000        ; a number that does not fit 56 bits is left to the old compiler
    cmp  rdx, rax
    jge  p1_bail
    neg  rax
    cmp  rdx, rax
    jl   p1_bail
    mov  eax, KIND_IMM
    jmp  p1_mkop

; bool a < b  /  bool a   (the whole value; nothing may follow it): a new temporary holds 1 or 0
p1_boolexpr:
    add  r12, 4
    mov  byte [p1_boolmode], 1
    call p1_condition
    mov  byte [p1_boolmode], 0
    call p1_blanks
    cmp  r12, r13
    jae  .end
    mov  al, [r12]
    cmp  al, 10
    je   .end
    cmp  al, 13
    je   .end
    cmp  al, '#'
    je   .end
    jmp  p1_bail
.end:
    call p1_newtemp
    mov  rdx, rax
    mov  r8, [p1_cx]
    mov  r9, [p1_cy]
    movzx r10d, byte [p1_cmpop]
    mov  eax, OP_BOOL
    push rdx
    call p1_emit
    pop  rax
    ret

p1_condition:
    mov  byte [p1_cond_not], 0
    call p1_blanks
    cmp  byte [p1_boolmode], 0
    jne  .nn
    lea  rax, [r12 + 4]
    cmp  rax, r13
    jae  .nn
    cmp  word [r12], 'no'
    jne  .nn
    cmp  byte [r12 + 2], 't'
    jne  .nn
    mov  al, [r12 + 3]
    cmp  al, ' '
    je   .y
    cmp  al, 9
    jne  .nn
.y: add  r12, 3
    mov  byte [p1_cond_not], 1
.nn:
    call p1_cond_operand
    mov  [p1_cx], rax
    mov  al, [p1_ctype]
    mov  [p1_ltype], al
    mov  qword [p1_cy], 0
    call p1_blanks
    cmp  byte [p1_boolmode], 0
    je   .nbm
    cmp  r12, r13
    jae  .btruthy
    mov  al, [r12]
    cmp  al, 10
    je   .btruthy
    cmp  al, 13
    je   .btruthy
    cmp  al, '#'
    jne  .nbm2
.btruthy:                       ; bool a : true when a is not 0
    cmp  byte [p1_ltype], 0
    jne  p1_bail
    mov  byte [p1_cmpop], CMP_NZ
    ret
.nbm:
    cmp  r12, r13
    jae  p1_bail
.nbm2:
    mov  al, [r12]
    cmp  al, ':'
    jne  .op
    cmp  byte [p1_ltype], 0
    jne  p1_bail                ; "if text:" is an error in the old compiler
    mov  byte [p1_cmpop], CMP_NZ
    jmp  .colon
.op:
    inc  r12
    cmp  al, '='
    je   .eq
    cmp  al, '!'
    je   .ne
    cmp  al, '<'
    je   .lt
    cmp  al, '>'
    je   .gt
    jmp  p1_bail
.eq:
    mov  cl, CMP_EQ
    jmp  .need_eq
.ne:
    mov  cl, CMP_NE
.need_eq:
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    jne  p1_bail
    inc  r12
    mov  [p1_cmpop], cl
    jmp  .rhs
.lt:
    mov  cl, CMP_LT
    mov  dl, '<'
    mov  ch, CMP_LE
    jmp  .ltgt
.gt:
    mov  cl, CMP_GT
    mov  dl, '>'
    mov  ch, CMP_GE
.ltgt:
    cmp  r12, r13
    jae  p1_bail
    cmp  [r12], dl
    jne  .maybe_eq
    inc  r12                    ; << and >> are less and greater
.maybe_eq:
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    jne  .set
    inc  r12
    mov  cl, ch
.set:
    mov  [p1_cmpop], cl
.rhs:
    call p1_cond_operand
    mov  [p1_cy], rax
    mov  al, [p1_ctype]
    cmp  al, [p1_ltype]
    jne  p1_bail
    test al, al
    jz   .rhs_ok
    cmp  byte [p1_cmpop], CMP_NE        ; text: only == and !=
    ja   p1_bail
.rhs_ok:
    cmp  byte [p1_boolmode], 0
    jne  .bret
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ':'
    jne  p1_bail
.colon:
    inc  r12
    jmp  p1_end
.bret:
    ret

; write the record of a condition: EAX = op
p1_emit_cond:
    movzx edx, byte [p1_cmpop]
    mov  r8, [p1_cx]
    mov  r9, [p1_cy]
    movzx r10d, byte [p1_cond_not]
    shl  r10d, 8
    jmp  p1_emit

; ---- blocks ---------------------------------------------------------------------------------------------------------------------------

; push a block: ECX = kind.  The header indentation is [p1_indent].
p1_push_blk:
    mov  eax, [p1_depth]
    cmp  eax, P1_BLK_MAX
    jae  p1_bail
    imul eax, eax, P1_BLK_SIZE
    lea  rdx, [p1_blk]
    add  rdx, rax
    mov  eax, [p1_indent]
    mov  [rdx], eax
    mov  dword [rdx + 4], -1
    mov  [rdx + 8], ecx
    inc  dword [p1_depth]
    ret

; R10 = the top block
p1_top:
    mov  eax, [p1_depth]
    dec  eax
    imul eax, eax, P1_BLK_SIZE
    lea  r10, [p1_blk]
    add  r10, rax
    ret

; close the top block: write its end record
p1_pop_blk:
    call p1_top
    mov  ecx, [r10 + 8]
    dec  dword [p1_depth]
    mov  eax, OP_ENDIF
    cmp  ecx, BLK_P_IF
    je   .e
    cmp  ecx, BLK_P_ELSE
    je   .e
    mov  eax, OP_ENDLOOP
    cmp  ecx, BLK_P_LOOP
    je   .e
    mov  eax, OP_ENDFOR
    cmp  ecx, BLK_P_FOR
    je   .e
    call p1_curfn_rec
    movzx eax, byte [r10 + 16]
    cmp  eax, RT_UNSET
    jne  .k
    mov  byte [r10 + 16], RT_VOID
    mov  eax, RT_VOID
.k: mov  ecx, [p1_defrec]
    shl  rcx, 5
    lea  rdi, [fl_buf]
    mov  [rdi + rcx + 2], al
    mov  eax, OP_ENDDEF
    mov  dword [p1_curfn], 0
    mov  byte [p1_classmode], 0
.e: xor  edx, edx
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    jmp  p1_emit

; ---- statements -----------------------------------------------------------------------------------------------------------------------

; the line at R12 (the indentation is read already, R12 is at the first character that is not a blank, R13 = end of the text)
; R14 = the end of this line (the newline or the end of the text)
p1_statement:
    mov  byte [p1_decltype], 0
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_private          ; private var / tvar / class / def: with one file it changes nothing (the word after it decides)
    jz   .nopriv
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_var
    jnz  .privok
    P1_IS p1_k_tvar
    jnz  .privok
    P1_IS p1_k_def
    jnz  .privok
    P1_IS p1_k_class
    jz   p1_bail
.privok:
.nopriv:
    P1_IS p1_k_var
    jnz  .var
    P1_IS p1_k_tvar
    jnz  .tvar
    P1_IS p1_k_if
    jnz  .if
    P1_IS p1_k_elif
    jnz  .elif
    P1_IS p1_k_else
    jnz  .else
    P1_IS p1_k_while
    jnz  .while
    P1_IS p1_k_until
    jnz  .until
    P1_IS p1_k_for
    jnz  .for
    P1_IS p1_k_def
    jnz  .def
    P1_IS p1_k_class
    jnz  .class
    P1_IS p1_k_call
    jnz  .callclass
    P1_IS p1_k_ret
    jnz  .ret
    P1_IS p1_k_mem
    jz   .nomem
    cmp  r12, r13
    jae  .assign
    cmp  byte [r12], '.'
    je   .mem
    jmp  .assign
.nomem:
    P1_IS p1_k_fs
    jz   .assign
    cmp  r12, r13
    jae  .assign
    cmp  byte [r12], '.'
    jne  .assign
    inc  r12                    ; fs.name arguments   /   fs.name(arguments)
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_fsfind
    test eax, eax
    jz   p1_bail
    dec  eax
    xor  edx, edx
    jmp  p1_fscall

; mem.size N   mem.set address = value
.mem:
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_size
    jnz  .memsize
    mov  ebx, FN_MEMSET
    P1_IS p1_k_set
    jnz  .mgo
    mov  ebx, FN_MEMCLEAR
    P1_IS p1_k_clear
    jnz  .mgo
    mov  ebx, FN_MEMCOPY
    P1_IS p1_k_copy
    jz   p1_bail
.mgo:
    mov  byte [p1_memused], 1
    call p1_scan_call
    push rbx                    ; the function
    mov  rax, [p1_asp]
    push rax                    ; where the arguments start
    call p1_mem_arg
    mov  rax, [rsp + 8]
    cmp  eax, FN_MEMSET
    je   .mset
    cmp  eax, FN_MEMCLEAR
    je   .mclear
    cmp  r12, r13               ; mem.copy a:b, dst   or   mem.copy src, dst
    jae  p1_bail
    cmp  byte [r12], ':'
    je   .mcolon
    cmp  byte [r12], ','
    jne  p1_bail
    inc  r12
    call p1_mem_arg
    jmp  .mdone
.mcolon:
    inc  r12
    call p1_mem_arg
    mov  al, ','
    call p1_expect_ch
    call p1_mem_arg
    jmp  .mdone
.mclear:
    mov  al, ':'
    call p1_expect_ch
    call p1_mem_arg
    jmp  .mdone
.mset:
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    jne  p1_bail
    inc  r12
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    je   p1_bail
    call p1_mem_arg
.mdone:
    call p1_end
    pop  r11
    pop  rax
    mov  [p1_callfn], rax
    mov  rcx, [p1_asp]
    sub  rcx, r11
    mov  [p1_argc], rcx
    mov  [p1_dstop], r11
    xor  eax, eax               ; no value wanted
    jmp  p1_atom.have
.memsize:
    cmp  byte [p1_memused], 0
    jne  p1_bail
    cmp  byte [p1_memsized], 0
    jne  p1_bail
    cmp  dword [p1_depth], 0
    jne  p1_bail
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    movzx eax, byte [r12]
    sub  eax, '0'
    cmp  eax, 9
    ja   p1_bail
    call p1_number
    test rdx, rdx
    jz   p1_bail
    cmp  rdx, MEM_MAX
    ja   p1_bail
    mov  byte [p1_memsized], 1
    push rdx
    call p1_end
    pop  rdx
    mov  eax, KIND_IMM
    call p1_mkop
    mov  rdx, rax
    mov  eax, OP_MEMSIZE
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    jmp  p1_emit

.tvar:                          ; a temporary variable: written like a var; the old compiler drops it at the end of the program (not in the summary)
    mov  byte [p1_tvar], 1
    jmp  .var0
.var:
    mov  byte [p1_tvar], 0
.var0:
    mov  byte [p1_typed], 0
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_str
    jz   .nstr
    mov  byte [p1_decltype], 1
    jmp  .vtext
.nstr:
    P1_IS p1_k_lstr
    jz   .nlstr
    mov  byte [p1_decltype], 2
    jmp  .vtext
.nlstr:
    P1_IS p1_k_bin
    jz   .nbin
    cmp  dword [p1_curfn], 0
    jne  p1_bail                ; a bin inside a def is the old compiler's to report (or to accept in a class)
    mov  byte [p1_decltype], 3
    jmp  .vtext
.nbin:
    P1_IS p1_k_num
    jnz  .vt
    P1_IS p1_k_int
    jz   .vname
.vt:
    mov  byte [p1_typed], 1
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
.vname:
    mov  rax, [p1_wstart]
    mov  [p1_namep], rax
    mov  rax, [p1_wlen]
    mov  [p1_namel], rax
    call p1_blanks
    cmp  r12, r13
    jae  .noinit
    mov  al, [r12]
    cmp  al, 10
    je   .noinit
    cmp  al, 13
    je   .noinit
    cmp  al, '#'
    je   .noinit
    cmp  byte [r12], '='
    jne  p1_bail
    inc  r12
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    je   p1_bail
    call p1_scan_call
    mov  byte [p1_indecl], 1
    call p1_expr
    mov  byte [p1_indecl], 0
    push rax
    call p1_end
    ; the variable comes into existence after its value is known
    mov  rax, [p1_namep]
    mov  [p1_wstart], rax
    mov  rax, [p1_namel]
    mov  [p1_wlen], rax
    call p1_declare
    mov  rdx, rax
    push rdx
    mov  eax, OP_DECL
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    cmp  byte [p1_typed], 0
    jne  .typed_decl
    mov  r10d, 0x2000           ; mods = MOD_EXPRFIRST: "var x = value" without a type: the old compiler writes the value first
.typed_decl:
    call p1_emit
    pop  rdx
    pop  r8
    mov  eax, OP_MOVE
    xor  r9d, r9d
    xor  r10d, r10d
    jmp  p1_emit

.vtext:                         ; var|tvar str|lstr name [= 'literal']
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    mov  rax, [p1_wstart]
    mov  [p1_namep], rax
    mov  rax, [p1_wlen]
    mov  [p1_namel], rax
    call p1_blanks
    cmp  r12, r13
    jae  .tnoinit
    mov  al, [r12]
    cmp  al, 10
    je   .tnoinit
    cmp  al, 13
    je   .tnoinit
    cmp  al, '#'
    je   .tnoinit
    cmp  al, '='
    jne  p1_bail
    inc  r12
    call p1_blanks
    cmp  byte [p1_decltype], 3
    je   .vbin
    cmp  r12, r13
    jae  p1_bail
    mov  al, [r12]
    cmp  al, "'"
    je   .vlit
    cmp  al, '"'
    je   .vlit
    cmp  byte [p1_decltype], 2  ; var lstr x = fs.read(...)   (at the top level)
    jne  p1_bail
    cmp  dword [p1_curfn], 0
    jne  p1_bail
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_fs
    jz   p1_bail
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '.'
    jne  p1_bail
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_fsfind
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, 2
    call p1_fscall
    jmp  .tl
.vlit:
    call p1_literal             ; RAX = the operand, RCX = its length
    cmp  byte [p1_decltype], 1
    jne  .tl
    cmp  rcx, 8                 ; a str holds 8 characters
    ja   p1_bail
    jmp  .tl
.vbin:                          ; a bin starts from a bin literal (0b1010, 0xF0), another bin variable, or a chain  a and b
    call p1_binexpr
.tl:
    push rax
    call p1_end
    mov  rax, [p1_namep]
    mov  [p1_wstart], rax
    mov  rax, [p1_namel]
    mov  [p1_wlen], rax
    call p1_declare
    mov  rdx, rax
    push rdx
    mov  eax, OP_DECL
    xor  r8d, r8d
    xor  r9d, r9d
    movzx r10d, byte [p1_decltype]
    call p1_emit
    pop  rdx
    pop  r8
    mov  eax, OP_MOVE
    xor  r9d, r9d
    xor  r10d, r10d
    jmp  p1_emit
.tnoinit:
    mov  rax, [p1_namep]
    mov  [p1_wstart], rax
    mov  rax, [p1_namel]
    mov  [p1_wlen], rax
    call p1_declare
    mov  rdx, rax
    mov  eax, OP_DECL
    xor  r8d, r8d
    xor  r9d, r9d
    movzx r10d, byte [p1_decltype]
    or   r10d, 0x1000           ; mods = MOD_NOINIT
    jmp  p1_emit

.noinit:                        ; var num x
    cmp  byte [p1_typed], 0
    je   p1_bail                ; "var x" with no type and no value is an error in the old compiler : DECL only (a global stays 0, a local is set to 0 by phase 3)
    mov  rax, [p1_namep]
    mov  [p1_wstart], rax
    mov  rax, [p1_namel]
    mov  [p1_wlen], rax
    call p1_declare
    mov  rdx, rax
    mov  eax, OP_DECL
    xor  r8d, r8d
    xor  r9d, r9d
    mov  r10d, 0x1000           ; mods = MOD_NOINIT
    jmp  p1_emit

.assign:                        ; name = expr   name += expr   name -= expr   name(args)
    call p1_isreserved
    test eax, eax
    jnz  p1_bail
    mov  rax, [p1_wstart]
    mov  [p1_namep], rax
    mov  rax, [p1_wlen]
    mov  [p1_namel], rax
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '('
    je   .callstmt
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 3
    je   .bassign               ; a bin
    cmp  byte [r9 + r8 + 17], 0
    jne  .tassign               ; a text variable
    mov  eax, KIND_VAR
    call p1_mkop
    push rax                    ; the variable
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    movzx eax, byte [r12]
    mov  ecx, 0
    cmp  al, '='
    je   .plain
    mov  ecx, OP_ADD
    cmp  al, '+'
    je   .compound
    mov  ecx, OP_SUB
    cmp  al, '-'
    jne  p1_bail
.compound:
    cmp  r12, r13
    jae  p1_bail
    lea  rax, [r12 + 1]
    cmp  rax, r13
    jae  p1_bail
    cmp  byte [r12 + 1], '='
    jne  p1_bail
    add  r12, 2
    push rcx
    call p1_scan_call
    cmp  byte [p1_hascall], 0
    jne  p1_bail                ; x += f(): the old compiler's order of evaluation is not copied here
    call p1_expr
    pop  rcx
    mov  r9, rax                ; y
    pop  rdx                    ; the variable
    push rdx
    mov  r8, rdx
    mov  eax, ecx
    xor  r10d, r10d
    call p1_emit
    pop  rax
    jmp  p1_end
.plain:
    inc  r12
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    je   p1_bail
    call p1_scan_call
    call p1_expr
    mov  r8, rax
    pop  rdx
    mov  eax, OP_MOVE
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    jmp  p1_end

.bassign:                       ; bin = literal | bin_var    (only =)
    mov  eax, KIND_VAR
    call p1_mkop
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    jne  p1_bail
    inc  r12
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    je   p1_bail
    call p1_blanks
    call p1_binexpr
    push rax
    call p1_end
    pop  r8
    pop  rdx
    mov  eax, OP_TSET
    xor  r9d, r9d
    xor  r10d, r10d
    jmp  p1_emit

.tassign:                       ; text = 'literal' | text_var     text += 'literal' | text_var
    mov  eax, KIND_VAR
    call p1_mkop
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    xor  ecx, ecx
    mov  al, [r12]
    cmp  al, '='
    je   .tplain
    cmp  al, '+'
    jne  p1_bail
    inc  r12
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    jne  p1_bail
    mov  ecx, 1
.tplain:
    inc  r12
    test ecx, ecx
    jnz  .tv
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    je   p1_bail
.tv:
    push rcx
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    mov  al, [r12]
    cmp  al, "'"
    je   .tlit
    cmp  al, '"'
    je   .tlit
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_fs
    jz   .tnfs
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '.'
    jne  p1_bail
    inc  r12
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_fsfind
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, 2
    call p1_fscall
    jmp  .tgot
.tnfs:
    cmp  r12, r13
    jae  .tvar2
    mov  al, [r12]
    cmp  al, '('
    je   p1_bail
    cmp  al, '.'
    je   p1_bail
    cmp  al, '['
    je   .tbr
.tvar2:
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    movzx ecx, byte [r9 + r8 + 17]
    dec  ecx
    cmp  ecx, 1
    ja   p1_bail                ; a number or a bin is not text
    mov  eax, KIND_VAR
    call p1_mkop
    jmp  .tgot
.tbr:                           ; text[index]
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    movzx ecx, byte [r9 + r8 + 17]
    dec  ecx
    cmp  ecx, 1
    ja   p1_bail
    call p1_tidx
    jmp  .tgot
.tlit:
    call p1_literal
.tgot:
    push rax
    call p1_end
    pop  r8
    pop  rcx
    pop  rdx
    mov  eax, OP_TSET
    xor  r9d, r9d
    mov  r10d, ecx
    shl  r10d, 8
    jmp  p1_emit

.callstmt:                      ; the word is a function: rewind to the start of the word and read the call as an atom
    mov  rax, [p1_namep]
    mov  r12, rax
    call p1_scan_call
    mov  byte [p1_stmtcall], 1
    call p1_atom
    jmp  p1_end

.ret:
    mov  eax, [p1_curfn]
    test eax, eax
    jz   p1_bail
    call p1_blanks
    cmp  r12, r13
    jae  .retbare
    mov  al, [r12]
    cmp  al, 10
    je   .retbare
    cmp  al, 13
    je   .retbare
    cmp  al, '#'
    je   .retbare
    call p1_scan_call
    call p1_expr
    push rax
    call p1_end
    call p1_curfn_rec
    movzx eax, byte [r10 + 16]
    cmp  eax, RT_VOID
    je   p1_bail
    mov  byte [r10 + 16], RT_NUM
    pop  rdx
    mov  eax, OP_RET
    xor  r8d, r8d
    xor  r9d, r9d
    mov  r10d, 0x0100
    jmp  p1_emit
.retbare:
    call p1_end
    call p1_curfn_rec
    movzx eax, byte [r10 + 16]
    cmp  eax, RT_NUM
    je   p1_bail
    mov  byte [r10 + 16], RT_VOID
    xor  edx, edx
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    mov  eax, OP_RET
    jmp  p1_emit

.if:
    call p1_condition
    mov  eax, OP_IF
    call p1_emit_cond
    mov  ecx, BLK_P_IF
    jmp  p1_push_blk
.while:
    call p1_condition
    mov  eax, OP_WHILE
    call p1_emit_cond
    mov  ecx, BLK_P_LOOP
    jmp  p1_push_blk
.until:
    call p1_condition
    mov  eax, OP_UNTIL
    call p1_emit_cond
    mov  ecx, BLK_P_LOOP
    jmp  p1_push_blk
.for:                            ; for v = target:   (v is a variable, the target a number or a variable)
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_findvar
    test eax, eax
    jz   p1_bail
    dec  eax
    mov  edx, eax
    imul r8d, edx, SYM_SIZE
    lea  r9, [fl_syms]
    cmp  byte [r9 + r8 + 17], 0
    jne  p1_bail
    mov  eax, KIND_VAR
    call p1_mkop
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    jne  p1_bail
    inc  r12
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], '='
    je   p1_bail
    call p1_cond_operand
    cmp  byte [p1_ctype], 0
    jne  p1_bail                ; the target of a for is a number
    mov  rcx, rax
    shr  rcx, 56
    cmp  ecx, KIND_TEMP
    je   p1_bail                ; (and not text.length)
    push rax
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ':'
    jne  p1_bail
    inc  r12
    call p1_end
    pop  r8
    pop  rdx
    mov  eax, OP_FOR
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    mov  ecx, BLK_P_FOR
    jmp  p1_push_blk
.elif:                          ; the chain was found open by the line loop: the top block is the if
    call p1_condition
    mov  eax, OP_ELIF
    call p1_emit_cond
    call p1_top
    mov  dword [r10 + 4], -1
    ret
.else:
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ':'
    jne  p1_bail
    inc  r12
    call p1_end
    mov  eax, OP_ELSE
    xor  edx, edx
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    call p1_top
    mov  dword [r10 + 4], -1
    mov  dword [r10 + 8], BLK_P_ELSE
    ret

.callclass:                     ; call NAME(args) as a statement: read as an atom from the word "call"
    mov  rax, [p1_wstart]
    mov  [p1_namep], rax
    jmp  .callstmt
.class:
    mov  byte [p1_classmode], 1
    jmp  .defgo
.def:
    mov  byte [p1_classmode], 0
.defgo:
    cmp  dword [p1_depth], 0
    jne  p1_bail
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_isreserved
    test eax, eax
    jnz  p1_bail
    call p1_findvar
    test eax, eax
    jnz  p1_bail
    call p1_findfn
    test eax, eax
    jnz  p1_bail
    mov  ecx, [fl_nfn]
    cmp  ecx, FNT_BUILTIN
    jae  p1_bail
    imul eax, ecx, FNT_SIZE
    lea  rdi, [fl_fnt]
    add  rdi, rax
    mov  rax, [p1_wstart]
    mov  [rdi], rax
    mov  rax, [p1_wlen]
    mov  [rdi + 8], eax
    mov  dword [rdi + 12], 0
    mov  byte [rdi + 16], RT_UNSET
    mov  al, [p1_classmode]
    mov  [rdi + 17], al
    inc  dword [fl_nfn]
    lea  eax, [ecx + 1]
    mov  [p1_curfn], eax        ; the parameters belong to the def
    mov  [p1_callfn], rcx
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    mov  qword [p1_argc], 0
    cmp  byte [r12], '('
    je   .paren
    cmp  byte [p1_classmode], 0 ; class NAME:  has no parameters
    je   p1_bail
    cmp  byte [r12], ':'
    jne  p1_bail
    dec  r12
    jmp  .noparams
.paren:
    inc  r12
    xor  r11d, r11d
    mov  [p1_argc], r11
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ')'
    je   .noparams
    ; the parameters are declared first, then the DEF record and the PARAM records are written (records are appended in order, so DEF is
    ; written now with the count patched in afterwards)
    mov  rax, [p1_callfn]
    mov  edx, eax
    mov  eax, KIND_FUNC
    call p1_mkop
    mov  rdx, rax
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    movzx r10d, byte [p1_classmode]
    shl  r10d, 9                ; mods bit 1: a class
    mov  eax, OP_DEF
    call p1_emit
    mov  eax, [fl_n]
    dec  eax
    mov  [p1_defrec], eax
.param:
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_num
    jnz  .pt
    P1_IS p1_k_int
    jz   p1_bail
.pt:
    call p1_blanks
    call p1_word
    test eax, eax
    jz   p1_bail
    call p1_declare
    mov  rdx, rax
    mov  eax, OP_PARAM
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    call p1_emit
    inc  qword [p1_argc]
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    mov  al, [r12]
    inc  r12
    cmp  al, ','
    je   .param
    cmp  al, ')'
    jne  p1_bail
    jmp  .hdr_end
.noparams:
    inc  r12
    mov  rax, [p1_callfn]
    mov  edx, eax
    mov  eax, KIND_FUNC
    call p1_mkop
    mov  rdx, rax
    xor  r8d, r8d
    xor  r9d, r9d
    xor  r10d, r10d
    movzx r10d, byte [p1_classmode]
    shl  r10d, 9                ; mods bit 1: a class
    mov  eax, OP_DEF
    call p1_emit
    mov  eax, [fl_n]
    dec  eax
    mov  [p1_defrec], eax
.hdr_end:
    ; the count of parameters, into the function record and the DEF record
    mov  rax, [p1_callfn]
    imul eax, eax, FNT_SIZE
    lea  r10, [fl_fnt]
    add  r10, rax
    mov  rax, [p1_argc]
    mov  [r10 + 12], eax
    mov  ecx, [p1_defrec]
    shl  rcx, 5
    lea  rdi, [fl_buf]
    mov  [rdi + rcx + 16], rax
    ; an optional return type, then the colon
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
    cmp  byte [r12], ':'
    je   .nortype
    cmp  byte [p1_classmode], 0 ; (a class has no return type word)
    jne  p1_bail
    call p1_word
    test eax, eax
    jz   p1_bail
    P1_IS p1_k_num
    jnz  .rt
    P1_IS p1_k_int
    jz   p1_bail
.rt:
    mov  rax, [p1_callfn]
    imul eax, eax, FNT_SIZE
    lea  r10, [fl_fnt]
    add  r10, rax
    mov  byte [r10 + 16], RT_NUM
    call p1_blanks
    cmp  r12, r13
    jae  p1_bail
.nortype:
    cmp  byte [r12], ':'
    jne  p1_bail
    inc  r12
    call p1_end
    mov  ecx, [p1_defrec]
    shl  rcx, 5
    lea  rdi, [fl_buf]
    mov  rax, [p1_callfn]
    imul eax, eax, FNT_SIZE
    lea  r10, [fl_fnt]
    add  r10, rax
    movzx eax, byte [r10 + 16]
    mov  [rdi + rcx + 2], al
    mov  ecx, BLK_P_DEF
    jmp  p1_push_blk

; R10 = the record of the def we are in
p1_curfn_rec:
    mov  eax, [p1_curfn]
    dec  eax
    imul eax, eax, FNT_SIZE
    lea  r10, [fl_fnt]
    add  r10, rax
    ret


; ---- the whole program ---------------------------------------------------------------------------------------------------------------
; EAX = 0: [fl_buf] holds [fl_n] records.  EAX = 1: not handled here.
p1_run:
    push rbx
    push rsi
    push rdi
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov  [p1_sp], rsp
    cmp  qword [bytes_read], 2
    jb   .nobom
    movzx eax, word [buffer]
    cmp  ax, 0xFEFF
    je   p1_bail
    cmp  ax, 0xFFFE
    je   p1_bail
.nobom:
    mov  dword [fl_n], 0
    mov  qword [fl_tmp], 0
    mov  dword [fl_nsym], 0
    mov  dword [fl_nfn], 0
    mov  byte [p1_classmode], 0
    mov  byte [p1_tvar], 0
    mov  dword [p1_nlits], 0
    mov  byte [p1_boolmode], 0
    mov  byte [p1_indecl], 0
    mov  byte [p1_decltype], 0
    mov  byte [p1_bdepth], 0
    mov  byte [p1_bnoc], 0
    mov  dword [p1_nstmt], 0
    mov  byte [p1_memused], 0
    mov  byte [p1_memsized], 0
    lea  rdi, [fl_fnt + FN_MEMGET * FNT_SIZE]       ; the stand-ins for mem.get and mem.set
    lea  rax, [p1_s_memget]
    mov  [rdi], rax
    mov  dword [rdi + 8], p1_s_memget_len
    mov  dword [rdi + 12], 1
    mov  byte [rdi + 16], RT_NUM
    lea  rdi, [fl_fnt + FN_MEMSET * FNT_SIZE]
    lea  rax, [p1_s_memset]
    mov  [rdi], rax
    mov  dword [rdi + 8], p1_s_memset_len
    mov  dword [rdi + 12], 2
    mov  byte [rdi + 16], RT_VOID
    lea  rdi, [fl_fnt + FN_MEMCLEAR * FNT_SIZE]
    lea  rax, [p1_s_memclear]
    mov  [rdi], rax
    mov  dword [rdi + 8], p1_s_memclear_len
    mov  dword [rdi + 12], 2
    mov  byte [rdi + 16], RT_VOID
    lea  rdi, [fl_fnt + FN_MEMCOPY * FNT_SIZE]
    lea  rax, [p1_s_memcopy]
    mov  [rdi], rax
    mov  dword [rdi + 8], p1_s_memcopy_len
    mov  dword [rdi + 12], 3
    mov  byte [rdi + 16], RT_VOID
    mov  dword [p1_depth], 0
    mov  dword [p1_curfn], 0
    mov  dword [p1_line], 0
    mov  qword [p1_asp], 0
    mov  byte [p1_stmtcall], 0
    lea  r12, [buffer]
    mov  r13, r12
    add  r13, [bytes_read]
.line:
    cmp  r12, r13
    jae  .done
    inc  dword [p1_line]
    mov  [p1_lnstart], r12
    ; the end of this line; no backquote, no backslash and no ### on it (quotes are text literals: p1_literal reads them)
    mov  rsi, r12
.scan:
    cmp  rsi, r13
    jae  .scanned
    mov  al, [rsi]
    test al, al
    jz   p1_bail                ; a NUL byte: the old compiler reports UTF-16
    cmp  al, 10
    je   .scanned
    cmp  al, '`'
    je   p1_bail
    cmp  al, '\'
    je   p1_bail
    cmp  al, '#'
    jne  .sn
    lea  rcx, [rsi + 2]
    cmp  rcx, r13
    jae  .sn
    cmp  word [rsi], '##'
    jne  .sn
    jmp  p1_bail
.sn:inc  rsi
    jmp  .scan
.scanned:
    mov  r14, rsi
    ; the indentation (a tab goes to the next multiple of 4)
    xor  ecx, ecx
.ind:
    cmp  r12, r14
    jae  .blank
    mov  al, [r12]
    cmp  al, ' '
    jne  .t
    inc  ecx
    inc  r12
    jmp  .ind
.t: cmp  al, 9
    jne  .ind_done
    add  ecx, 4
    and  ecx, -4
    inc  r12
    jmp  .ind
.ind_done:
    cmp  al, 13
    je   .blank
    cmp  al, '#'
    je   .blank
    cmp  al, '['
    je   p1_bail                ; a pragma line: the old compiler's business
    mov  [p1_indent], ecx
    ; close blocks the line has left; an elif / else may continue the if chain
.close:
    cmp  dword [p1_depth], 0
    je   .open_check
    call p1_top
    mov  ecx, [p1_indent]
    cmp  ecx, [r10]
    ja   .inside
    jb   .pop
    ; the same indentation as the header of the top block: elif / else continue an if
    cmp  dword [r10 + 8], BLK_P_IF
    jne  .pop
    call p1_is_elifelse
    test eax, eax
    jz   .pop
    jmp  .stmt
.pop:
    call p1_pop_blk
    jmp  .close
.inside:
    ; deeper than the header: the first line sets the indentation of the body, later lines must match it
    mov  eax, [r10 + 4]
    cmp  eax, -1
    jne  .have
    mov  [r10 + 4], ecx
    jmp  .stmt
.have:
    cmp  ecx, eax
    jne  p1_bail
    jmp  .stmt
.open_check:
.stmt:
    ; elif / else with no open if of the same indentation: let the word dispatch find out (it rejects)
    call p1_is_elifelse
    test eax, eax
    jz   .go
    call p1_top_is_if_here
    test eax, eax
    jz   p1_bail
.go:
    inc  dword [p1_nstmt]
    call p1_statement
    mov  r12, r14
.nl:
    cmp  r12, r13
    jae  .line
    cmp  byte [r12], 10
    jne  .line                  ; (stopped before the newline: cannot happen)
    inc  r12
    jmp  .line
.blank:
    mov  r12, r14
    cmp  r12, r13
    jae  .line
    inc  r12
    jmp  .line
.done:
.closeall:
    cmp  dword [p1_depth], 0
    je   .ok
    call p1_pop_blk
    jmp  .closeall
.ok:
    xor  eax, eax
p1_leave:
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rbp
    pop  rdi
    pop  rsi
    pop  rbx
    ret

; EAX = 1 when the line at R12 starts with the word elif or else
p1_is_elifelse:
    xor  eax, eax
    lea  rcx, [r12 + 4]
    cmp  rcx, r13
    ja   .no
    cmp  dword [r12], 'elif'
    je   .yes
    cmp  dword [r12], 'else'
    jne  .no
.yes:
    movzx ecx, byte [r12 + 4]
    mov  edx, ecx
    cmp  edx, ' '
    je   .ok2
    cmp  edx, ':'
    je   .ok2
    cmp  edx, 9
    jne  .no
.ok2:
    mov  eax, 1
.no:
    ret

; EAX = 1 when the top block is an if at the indentation of this line (so that an elif / else is allowed)
p1_top_is_if_here:
    xor  eax, eax
    cmp  dword [p1_depth], 0
    je   .r
    call p1_top
    cmp  dword [r10 + 8], BLK_P_IF
    jne  .r
    mov  ecx, [p1_indent]
    cmp  ecx, [r10]
    jne  .r
    mov  eax, 1
.r: ret

; ---- the dump ----------------------------------------------------------------------------------------------------------------------

fd_put:                         ; RSI = text, RCX = length
    mov  rdi, [fd_len]
    lea  rax, [fd_buf]
    add  rdi, rax
    mov  rax, [fd_len]
    add  rax, rcx
    cmp  rax, 4194000
    ja   .r
    mov  [fd_len], rax
    rep  movsb
.r: ret

fd_ch:                          ; AL
    mov  rdx, [fd_len]
    cmp  rdx, 4194000
    jae  .r
    lea  rcx, [fd_buf]
    mov  [rcx + rdx], al
    inc  qword [fd_len]
.r: ret

fd_nl:
    mov  al, 10
    jmp  fd_ch

fd_dec:                         ; RAX = a signed number
    test rax, rax
    jns  .p
    push rax
    mov  al, '-'
    call fd_ch
    pop  rax
    neg  rax
.p: lea  r9, [fd_num + 31]
    mov  r10, r9
    mov  ecx, 10
.d: xor  edx, edx
    div  rcx
    add  dl, '0'
    dec  r9
    mov  [r9], dl
    test rax, rax
    jnz  .d
    mov  rsi, r9
    mov  rcx, r10
    sub  rcx, r9
    jmp  fd_put

fd_pad:                         ; RAX = a number, padded with blanks on the left to 5 characters
    push rax
    xor  ecx, ecx
    mov  r8, rax
.c: inc  ecx
    xor  edx, edx
    mov  rax, r8
    mov  r9d, 10
    div  r9
    mov  r8, rax
    test rax, rax
    jnz  .c
    mov  edx, 5
    sub  edx, ecx
.s: cmp  edx, 0
    jle  .go
    push rdx
    mov  al, ' '
    call fd_ch
    pop  rdx
    dec  edx
    jmp  .s
.go:pop  rax
    jmp  fd_dec

fd_name:                        ; RSI = text, ECX = length (a name in the source)
    mov  ecx, ecx
    jmp  fd_put

; an operand (RAX) written as text
fd_operand:
    mov  rdx, rax
    shr  rdx, 56
    mov  rcx, 0x00FFFFFFFFFFFFFF
    and  rax, rcx
    cmp  edx, KIND_VAR
    je   .var
    cmp  edx, KIND_TEMP
    je   .tmp
    cmp  edx, KIND_IMM
    je   .imm
    cmp  edx, KIND_FUNC
    je   .fn
    mov  al, '_'
    jmp  fd_ch
.tmp:
    push rax
    mov  al, 't'
    call fd_ch
    pop  rax
    jmp  fd_dec
.imm:
    shl  rax, 8                 ; sign-extend the 56 bits
    sar  rax, 8
    jmp  fd_dec
.var:
    imul eax, eax, SYM_SIZE
    lea  rdx, [fl_syms]
    add  rdx, rax
    mov  eax, [rdx + 12]
    test eax, eax
    jz   .glob
    push rdx
    dec  eax
    imul eax, eax, FNT_SIZE
    lea  rcx, [fl_fnt]
    add  rcx, rax
    mov  rsi, [rcx]
    mov  ecx, [rcx + 8]
    call fd_name
    mov  al, '.'
    call fd_ch
    pop  rdx
.glob:
    mov  rsi, [rdx]
    mov  ecx, [rdx + 8]
    jmp  fd_name
.fn:
    imul eax, eax, FNT_SIZE
    lea  rdx, [fl_fnt]
    add  rdx, rax
    mov  rsi, [rdx]
    mov  ecx, [rdx + 8]
    jmp  fd_name

; the whole dump: one line per record  "   12  ADD     t3 = x, 5    ; line 7"
fl_dump:
    push rbx
    push r12
    mov  qword [fd_len], 0
    xor  r12d, r12d
.rec:
    cmp  r12d, [fl_n]
    jae  .out
    mov  eax, r12d
    call fd_pad
    mov  al, ' '
    call fd_ch
    mov  al, ' '
    call fd_ch
    mov  ebx, r12d
    shl  ebx, 5
    lea  rdx, [fl_buf]
    add  rbx, rdx                ; the record
    movzx eax, word [rbx]
    cmp  eax, OP_COUNT
    jae  .next
    lea  rsi, [fl_opnames]
    lea  rsi, [rsi + rax * 8]
    mov  ecx, 8
    call fd_put
    mov  eax, [rbx]
    movzx eax, ax
    cmp  eax, OP_DECL
    je   .one
    cmp  eax, OP_PARAM
    je   .one
    cmp  eax, OP_ARG
    je   .one
    cmp  eax, OP_MOVE
    je   .move
    cmp  eax, OP_ADD
    jb   .rest
    cmp  eax, OP_MOD
    jbe  .bin
.rest:
    cmp  eax, OP_IF
    je   .cond
    cmp  eax, OP_ELIF
    je   .cond
    cmp  eax, OP_WHILE
    je   .cond
    cmp  eax, OP_UNTIL
    je   .cond
    cmp  eax, OP_DEF
    je   .def
    cmp  eax, OP_RET
    je   .ret
    cmp  eax, OP_CALL
    je   .call
    jmp  .next
.one:
    mov  rax, [rbx + 8]
    call fd_operand
    jmp  .next
.move:
    mov  rax, [rbx + 8]
    call fd_operand
    mov  al, ' '
    call fd_ch
    mov  al, '='
    call fd_ch
    mov  al, ' '
    call fd_ch
    mov  rax, [rbx + 16]
    call fd_operand
    jmp  .next
.bin:
    mov  rax, [rbx + 8]
    call fd_operand
    mov  al, ' '
    call fd_ch
    mov  al, '='
    call fd_ch
    mov  al, ' '
    call fd_ch
    mov  rax, [rbx + 16]
    call fd_operand
    mov  al, ','
    call fd_ch
    mov  al, ' '
    call fd_ch
    mov  rax, [rbx + 24]
    call fd_operand
    jmp  .next
.cond:
    test byte [rbx + 3], 1
    jz   .nn
    PP_PUTO fl_s_not
.nn:
    mov  rax, [rbx + 16]
    call fd_operand
    mov  rax, [rbx + 8]
    test eax, eax
    jz   .next
    mov  al, ' '
    call fd_ch
    mov  rax, [rbx + 8]
    lea  rax, [rax + rax * 2]
    lea  rsi, [fl_cmpnames]
    add  rsi, rax
    mov  ecx, 2
    call fd_put
    mov  al, ' '
    call fd_ch
    mov  rax, [rbx + 24]
    call fd_operand
    jmp  .next
.def:
    mov  rax, [rbx + 8]
    call fd_operand
    mov  al, '/'
    call fd_ch
    mov  rax, [rbx + 16]
    call fd_dec
    PP_PUTO fl_s_ret
    movzx eax, byte [rbx + 2]
    cmp  eax, RT_NUM
    je   .tnum
    PP_PUTO fl_s_void
    jmp  .next
.tnum:
    PP_PUTO fl_s_num
    jmp  .next
.ret:
    test byte [rbx + 3], 1
    jz   .next
    mov  rax, [rbx + 8]
    call fd_operand
    jmp  .next
.call:
    mov  rax, [rbx + 16]
    mov  rdx, rax
    shr  rdx, 56
    test edx, edx
    jz   .nores
    call fd_operand
    mov  al, ' '
    call fd_ch
    mov  al, '='
    call fd_ch
    mov  al, ' '
    call fd_ch
.nores:
    mov  rax, [rbx + 8]
    call fd_operand
    mov  al, ' '
    call fd_ch
    mov  rax, [rbx + 24]
    call fd_dec
    PP_PUTO fl_s_argc
.next:
    mov  al, ' '
    call fd_ch
    mov  al, ' '
    call fd_ch
    mov  al, ';'
    call fd_ch
    mov  al, ' '
    call fd_ch
    mov  al, 'L'
    call fd_ch
    mov  eax, [rbx + 4]
    call fd_dec
    call fd_nl
    inc  r12d
    jmp  .rec
.out:
    mov  ecx, 1
    lea  rdx, [fd_buf]
    mov  r8, [fd_len]
    call os_write_std
    pop  r12
    pop  rbx
    ret

