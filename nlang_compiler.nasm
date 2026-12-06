; nlang_compiler.nasm - front end of the Nano compiler.
; Included by nlang_main.nasm AFTER nlang_opener.nasm (needs `buffer` and `bytes_read`).
;
; Calling convention: compile takes no args, returns EAX = 0 on success, and
; preserves the non-volatile registers (rbx, rsi, rdi, rbp, r12-r15). Compile errors jump to `error`,
; which exits the process with code 0x100 + BX.
bits 64
default rel

; ---- statement flags kept in R14 (0 = start of a statement) -----------------
FN_NONE   equ 0
FN_IF     equ 2
FN_ELIF   equ 3
FN_ELSE   equ 4
FN_VAR    equ 5
FN_WHILE  equ 6
FN_UNTIL  equ 7
FN_FOR    equ 8
FN_BOOL   equ 9
FN_DEF    equ 10
FN_IMPORT equ 11
FN_MEM    equ 12
FN_FS     equ 13
FN_TVAR   equ 14                ; like FN_VAR, but the variable is temporary
FN_LISTDECL equ 15              ; list num|str name
FN_LISTOP   equ 16              ; list.name.append / insert / remove / clear / sort
FN_ASSIGN   equ 17              ; x = expr / x += expr / x -= expr / name(args)
FN_RET      equ 18              ; ret [value]
FN_CLASS    equ 19              ; class name:
FN_PRIVATE  equ 20              ; private var / tvar / list / class / def (replaced by the word after it)
INC_POOL    equ 4194304         ; room for the text of all included files
INC_DEPTH   equ 8               ; i\ inside i\ ... this deep
INC_FILES   equ 63              ; included files per program
FN_MAX      equ 64              ; functions per program
FS_ID_BASE  equ 0x1000          ; function ids from here on are the built-in fs. functions
MEM_ID_BASE equ 0x1100          ; ... and from here on the mem. functions (get, set, clear, copy)
BI_COUNT    equ 20              ; built-in functions: 16 fs. + 4 mem.
MEM_MAX     equ 0x10000000      ; largest arena (mem.size)
FN_SIZE     equ 168             ; bytes per function record (see "functions" below)
MAX_PARAMS  equ 8
CA_MAX      equ 128             ; text (lstr) arguments in the whole program
BIN_BYTES   equ 4096            ; bytes of bits a bin can hold (BIN_BYTES in the generated code)
BIN_BITS    equ 32768
LSTR_MAX    equ 4096            ; bytes of text an lstr can hold (LSTR_CAP in the generated code)

; ---- open blocks (if / elif / else / while / until / for, and def which is not compiled yet) ----
BLK_MAX    equ 32               ; nesting depth
BLK_SIZE   equ 40               ; bytes per entry of blk_stack (layout: see "blocks" below)
BODY_UNSET equ 0xFFFFFFFF       ; the first line of a block's body has not been seen yet
BK_IF      equ 1                ; in an if / elif branch (an elif / else may follow)
BK_ELSE    equ 2                ; in an else branch
BK_OPAQUE  equ 3                ; def body (compiled later)
BK_LOOP    equ 4                ; while / until body
BK_FOR     equ 5                ; for body
BK_DEF     equ 6                ; def body

; ---- variable type byte -----------------------------------------------------
VAR_TEMP      equ 0x80          ; bit 7 set = temporary (tvar), removed by purge_tvars
VAR_TYPE_MASK equ 0x7F          ; low bits: 0 = num, 1 = str, 2 = lstr, 3 = list num, 4 = list str

; ---- value expressions (var initialisers): expr_kind -------------------------
EX_COPY     equ 1               ; other_var
EX_STR_LEN  equ 2               ; s.length         (s is a str)
EX_STR_IDX  equ 3               ; s[#]
EX_LSTR_LEN equ 4               ; l.length         (l is an lstr)
EX_LSTR_IDX equ 5               ; l[#]
EX_LIST_LEN equ 6               ; list.x.length
EX_LIST_IDX equ 7               ; list.x[#]
EX_BIN_LEN  equ 8               ; b.length (bits)
EX_BIN_IDX  equ 9               ; b[#]     (old form)
EX_DONE     equ 10              ; the code for the value was already written while parsing (b[#], b[a:b])

; ---- list statements: ls_op ---------------------------------------------------
LS_APPEND equ 1
LS_INSERT equ 2
LS_REMOVE equ 3
LS_CLEAR  equ 4
LS_SORT   equ 5

; ---- comment state kept in R13 ----------------------------------------------
CMT_NONE  equ 0
CMT_LINE  equ 1                 ; '#'   -> until end of line
CMT_BLOCK equ 2                 ; '###' -> until the next '###'

; ---- error codes (loaded into BX before `jmp error`) ------------------------
ERR_INVALID_VAR_SYNTAX equ 5    ; malformed var / tvar / list / if / elif / else statement
ERR_UNTERMINATED_CMT   equ 6    ; '###' never closed
ERR_NAME_TOO_LONG      equ 7    ; identifier longer than 255 (length is stored in 1 byte)
ERR_BAD_VAR_TYPE       equ 8    ; var/tvar type is not num, str or lstr (list: num or str)
ERR_STR_TOO_LONG       equ 9    ; 'str' literal longer than 8 characters (use lstr)
ERR_UNTERMINATED_STR   equ 10   ; string literal not closed on its line
ERR_REDECLARED         equ 11   ; name already in the variable table
ERR_TABLE_FULL         equ 12   ; 255 variables or 64 KiB table
ERR_OUTPUT_FULL        equ 13   ; generated NASM text exceeds the 1 MiB output buffer
ERR_WRITE_FAILED       equ 14   ; could not create / write the .nasm file
ERR_RESERVED_NAME      equ 15   ; name starting with "__" defined outside a .ns file
ERR_TYPE_MISMATCH      equ 16   ; value / operand has the wrong type for where it is used
ERR_UNKNOWN_VAR        equ 17   ; name is not declared
ERR_NOT_A_LIST         equ 18   ; list.x.<op> where x is not a list
ERR_NOT_A_STRING       equ 19   ; x.length / x[#] where x is not a str / lstr
ERR_UTF16              equ 20   ; input file is UTF-16 (BOM FF FE / FE FF)
ERR_EXPECT_COLON       equ 21   ; if / elif / else line does not end with ':'
ERR_ELSE_NO_IF         equ 22   ; elif / else with no open if at the same indentation
ERR_BAD_INDENT         equ 23   ; indentation matches no open block
ERR_BAD_COMPARE        equ 24   ; strings can only be compared with == and !=
ERR_TOO_DEEP           equ 25   ; more than BLK_MAX blocks nested
ERR_LSTR_TOO_BIG       equ 26   ; text longer than LSTR_MAX
ERR_DEF_NESTED         equ 27   ; def inside a block
ERR_RET_TYPE           equ 28   ; value of a function used before its type is known
ERR_ARG_COUNT          equ 29   ; wrong number of arguments
ERR_RET_OUTSIDE        equ 30   ; ret outside a def
ERR_BIN_TOO_BIG        equ 31   ; bin literal longer than BIN_BITS
ERR_BIN_LOCAL          equ 32   ; bin variable inside a def
ERR_CLASS_CALL        equ 33   ; a class is run with call(name), a def with name(args)
ERR_FS_UNKNOWN         equ 34   ; fs.name is not an fs. function (or is not available yet)
ERR_MEM_SIZE           equ 35   ; mem.size: not a number 1..MEM_MAX, used twice, after another mem. function, or in raw mode
ERR_MEM_MODE           equ 36   ; [mem-mode ...] is wrong or is not alone on the first line
ERR_IMPORT             equ 37   ; i\ : no path, not ending in .ns, not on a line of its own, or inside a block
ERR_IMPORT_READ        equ 38   ; the included file can't be read (or is bigger than the space for included files)
ERR_IMPORT_LIMIT       equ 39   ; too many included files or includes nested too deep
ERR_PRIVATE            equ 40   ; private is not followed by var, tvar, list, class or def
ERR_CLASS_CLASH        equ 41   ; a public class with this name exists in another file
ERR_INTERPRET          equ 42   ; [interpret] is wrong or is not alone on the first line
ERR_NEED_RUN           equ 43   ; the script starts with [interpret] but --run was not given
ERR_COUNT              equ 39   ; number of messages in err_msgs (codes 5..43)

VAR_TABLE_SIZE equ 0x10000

section .bss
    ; Variable table. This used to live at the absolute address 0xF000, which is
    ; inside the 64 KiB null-guard region of a Windows process -> instant access
    ; violation on first use. Layout is unchanged:
    ;   [0]            number of variables (1 byte)
    ;   per variable:  [len][type][name * len][value...]
    ;   type byte: bit 7 (VAR_TEMP) marks a temporary variable (tvar), the low
    ;              bits (VAR_TYPE_MASK) are the type below
    ;   type 0 = number : 8-byte value
    ;   type 1 = string : 8-byte value (max 8 characters)
    ;   type 2 = lstring: 8-byte big-endian length, then that many payload bytes
    ;   type 3 = list of numbers, type 4 = list of strings: 8 zero bytes
    ;            (the entries live in the generated program, not in this table)
    var_table resb VAR_TABLE_SIZE

    ; The declaration currently being compiled (filled by parse_var_decl, read by
    ; add_var and the writer's write_var).
    is_ns       resb 1              ; 1 when the input file is a .ns (package) file
    resb 7
    vd_name     resq 1              ; -> name in the source buffer
    vd_len      resq 1
    vd_type     resb 1              ; 0 num, 1 str, 2 lstr
    vd_temp     resb 1              ; 1 for tvar
    vd_has_init resb 1
    vd_start    resq 1              ; where the declaration's first word starts (untyped var)
    num_op      resb 1
    bc_ty       resb 1
    pp_type     resb 1
    sub_ty      resb 1
    vd_init_kind resb 1             ; 0 = literal in vd_value, 1 = expression in expr_*
    resb 4
    vd_value    resq 1              ; num value, or the str packed little-endian
    vd_lit_ptr  resq 1              ; lstr payload (in the source buffer)
    vd_lit_len  resq 1

    ; Operands, value expressions and list statements.
    opd_kind    resb 1              ; 0 immediate (opd_imm), 1 variable (opd_name)
    opd_want    resb 1              ; type the operand must have: 0 num, 1 str
    expr_kind   resb 1              ; EX_*
    expr_type   resb 1              ; type of the expression's value: 0 num, 1 str
    ls_op       resb 1              ; LS_*
    ls_type     resb 1              ; 3 list num, 4 list str
    resb 2
    opd_imm     resq 1
    opd_name    resq 1
    opd_len     resq 1
    expr_name   resq 1
    expr_len    resq 1
    ls_name     resq 1
    ls_len      resq 1

    ; Messages to the console.
    err_code    resd 1              ; 0x100 + ERR_*
    mb_len      resd 1              ; bytes used in msg_buf
    pd_buf      resb 32
    hx_buf      resb 8
    msg_buf     resb 1024
    stmt_count  resd 1              ; statements seen (a statement starts with a keyword)
    skip_count  resd 1              ; ... of which not compiled yet
    ns_flag     resb 1
    resb 3

    ; Blocks (if / elif / else) and indentation.
    blk_depth   resd 1              ; open blocks
    chain_ctr   resd 1              ; if-chains started so far: their number is used in the labels
    cur_indent  resd 1              ; indentation of the line being compiled
    bl_w        resd 1              ; indentation of the statement being started
    bl_kw       resd 1              ; its FN_* keyword (0 = not a keyword)
    bl_cont     resd 1              ; 1 = this elif / else continues the open if-chain
    cb_chain    resd 1              ; chain / branch numbers that the writer prints in labels
    cb_k        resd 1
    bl_first    resb 1              ; 1 = the statement is the first thing on its line
    cond_not    resb 1              ; the condition started with  not
    ls_short    resb 1              ; the list statement is  NAME.method  (no list. in front)
    cond_op     resb 1              ; comparison: 1 ==, 2 !=, 3 <, 4 >, 5 <=, 6 >=
    cmp_ltype   resb 1              ; type of the left operand: 0 num, 1 str
    cmp_tmp     resb 1
    cond_neg    resb 1              ; 1 = jump when the condition is TRUE (until)
    resb 7
    fo_name     resq 1              ; loop variable of a for
    fo_len      resq 1
    as_name     resq 1              ; assignment target: name in the source, length
    as_len      resq 1
    st_name     resq 1              ; where the writer stores a value: name, length, type of the variable
    st_len      resq 1
    ex_start    resq 1              ; start of the expression being parsed (to parse it again)
    lit_ctr     resd 1              ; long string literals emitted so far (lit_<n>)
    as_kind     resb 1              ; 0 '=', 1 '+=', 2 '-='
    st_type     resb 1
    ex_type     resb 1              ; type of the expression: 0 num, 1 str, 2 lstr
    ex_cur      resb 1              ; type of the value so far
    ex_sb       resb 1              ; 1 = the value so far is in the text builder
    ex_plus     resb 1              ; the operator being parsed is '+' (otherwise ',')
    ex_space    resb 1              ; ', ' joins with a space
    ex_pure     resb 1              ; a ',' started from a number: the right side has to be text
    cur_class   resb 1              ; 1 = the def being compiled is a class (its variables are global)
    ex_hint     resb 1              ; 1 = the next parse_expr reads 0x... literals as bits (set by the caller)
    ex_binctx   resb 1              ; ... and while the value so far is a bin
    ex_bin      resb 1              ; 1 = the value so far is in rt_bacc (a bit operation was done)
    ex_op       resb 1              ; the bit operation being parsed
    bin_bits    resq 1              ; a bin literal being built: its length
    bin_buf     resb BIN_BYTES + 8  ; ... and its bits
    ex_noc      resb 1              ; 1 = inside call arguments: a ',' ends the expression (it separates arguments)
    scope_cnt   resb 1              ; number of variables when the current def began
    w_rt        resb 1
    resb 5
    fv_hit      resq 1
    scope_lo    resq 1              ; variables at or above this address belong to the def being compiled (0 = none)
    cur_fn      resq 1              ; record of the def being compiled (0 = top level)
    call_fn     resq 1              ; the function a call refers to
    w_fn        resq 1              ; writer: the function being called
    cur_fn_id   resd 1
    fn_ids      resd 1              ; functions seen so far: their number is used in the labels
    fn_count    resd 1
    call_ctr    resd 1              ; call sites so far
    mem_seen    resb 1              ; mem_mode_scan has run once
    mem_raw     resb 1              ; [mem-mode ADVANCED] on the first line: mem. uses real addresses
    mem_used    resb 1              ; a mem. function has been used
    mem_sized   resb 1              ; mem.size has been used
    mem_size    resd 1              ; bytes of the arena
    cur_file    resb 1              ; 0 = the main script, 1.. = the included file being compiled
    file_cnt    resb 1              ; included files so far
    priv_flag   resb 1              ; the statement being compiled started with private
    fc_pub      resb 1
    decl_pub    resb 1
    ff_pass     resb 1
    inc_depth   resd 1
    cur_base    resq 1              ; text of the file being compiled: [cur_base, cur_end)
    cur_end     resq 1
    inc_top     resq 1              ; next free byte of inc_pool
    imp_ptr     resq 1
    imp_len     resq 1
    imp_bytes   resq 1
    imp_rem     resq 1
    inc_tab     resb 16 * (INC_FILES + 1)   ; per file: path pointer, path length (0 = the main script)
    inc_stack   resb 64 * INC_DEPTH         ; saved: +0 rsi +8 r12 +16 cur_base +24 cur_end +32 cur_file +33 is_ns
    fv_key      resb 264
    inc_pool    resb INC_POOL
    call_np     resb 1              ; the next parse_call reads its arguments without parentheses (fs.write a, b)
    w_id        resd 1
    w_site      resd 1
    w_idx       resd 1
    w_ci        resd 1
    ca_n        resd 1
    resd 1
    fn_table    resb FN_MAX * FN_SIZE
    ca_tab      resd CA_MAX
    cmp_imm     resq 1              ; literal operand
    tk_ptr      resq 1              ; the token being looked at (saved across calls that clobber RDI / RCX)
    tk_len      resq 1
    blk_stack   resb BLK_MAX * BLK_SIZE

section .data
; keyword table: [len][name][dw flag] ... terminated by a zero length byte
%macro KW 2
    db %%end - %%start
%%start: db %1
%%end:   dw %2
%endmacro

kw_table:
    KW "if",     FN_IF
    KW "elif",   FN_ELIF
    KW "else",   FN_ELSE
    KW "var",    FN_VAR
    KW "tvar",   FN_TVAR
    KW "list",   FN_LISTDECL
    KW "while",  FN_WHILE
    KW "until",  FN_UNTIL
    KW "for",    FN_FOR
    KW "bool",   FN_BOOL
    KW "def",    FN_DEF
    KW "ret",    FN_RET
    KW "class",  FN_CLASS
    KW "import", FN_IMPORT
    KW "private", FN_PRIVATE
    db 0
; "mem." and "fs." families are matched by prefix in match_keyword.

zero_char: db '0'               ; default value of an uninitialised str / lstr

; ---- the fs. functions: records like the ones of a def (see "functions"), parameters and result are text / numbers ----
%assign FS_I 0
%macro FSREC 6              ; name, id, number of parameters, result type (0xFE: none), type of every parameter, flags (+31)
;   flags: 1 = ':' may follow the first argument   2 = ... and the comma may not   4 = the 2nd argument can be left out (no ':')   8 = '=' may follow the first argument
    dq fs_names + 12 * FS_I
    dq %strlen(%1)
    dd %2
    db %3, %4
    times 8 db %5
    db 0, %6
    times 136 db 0
%assign FS_I FS_I + 1
%endmacro
%macro FSNM 1
    db %1
    times 12 - %strlen(%1) db 0
%endmacro
fs_names:
    FSNM "fs.create"
    FSNM "fs.delete"
    FSNM "fs.move"
    FSNM "fs.copy"
    FSNM "fs.rename"
    FSNM "fs.read"
    FSNM "fs.write"
    FSNM "fs.append"
    FSNM "fs.list"
    FSNM "fs.exists"
    FSNM "fs.isdir"
    FSNM "fs.mkdir"
    FSNM "fs.rmdir"
    FSNM "fs.getdir"
    FSNM "fs.getsize"
    FSNM "fs.gettime"
    FSNM "mem.get"
    FSNM "mem.set"
    FSNM "mem.clear"
    FSNM "mem.copy"
fs_table:
    FSREC "fs.create", FS_ID_BASE + 0, 1, 254, 2, 0
    FSREC "fs.delete", FS_ID_BASE + 1, 1, 254, 2, 0
    FSREC "fs.move", FS_ID_BASE + 2, 2, 254, 2, 0
    FSREC "fs.copy", FS_ID_BASE + 3, 2, 254, 2, 0
    FSREC "fs.rename", FS_ID_BASE + 4, 2, 254, 2, 0
    FSREC "fs.read", FS_ID_BASE + 5, 1, 2, 2, 0
    FSREC "fs.write", FS_ID_BASE + 6, 2, 254, 2, 0
    FSREC "fs.append", FS_ID_BASE + 7, 2, 254, 2, 0
    FSREC "fs.list", FS_ID_BASE + 8, 1, 2, 2, 0
    FSREC "fs.exists", FS_ID_BASE + 9, 1, 0, 2, 0
    FSREC "fs.isdir", FS_ID_BASE + 10, 1, 0, 2, 0
    FSREC "fs.mkdir", FS_ID_BASE + 11, 1, 254, 2, 0
    FSREC "fs.rmdir", FS_ID_BASE + 12, 1, 254, 2, 0
    FSREC "fs.getdir", FS_ID_BASE + 13, 0, 2, 2, 0
    FSREC "fs.getsize", FS_ID_BASE + 14, 1, 0, 2, 0
    FSREC "fs.gettime", FS_ID_BASE + 15, 1, 0, 2, 0
    FSREC "mem.get", MEM_ID_BASE + 0, 1, 0, 0, 0
    FSREC "mem.set", MEM_ID_BASE + 1, 2, 254, 0, 8
    FSREC "mem.clear", MEM_ID_BASE + 2, 2, 254, 0, 3
    FSREC "mem.copy", MEM_ID_BASE + 3, 3, 254, 0, 5

; STR name, text  ->  name: db text   /   name_len equ <length>      (also used by the writer)
%macro STR 2
%1:      db %2
%1_len   equ $ - %1
%endmacro

; one length-prefixed message per error code, in code order (5, 6, 7, ...)
%macro MSG 1
    db %%end - %%start
%%start: db %1
%%end:
%endmacro
err_msgs:
    MSG "malformed var / tvar / list / if / elif / else / while / until / for statement" ; 5
    MSG "block comment '###' is never closed"                   ; 6
    MSG "name is longer than 255 characters"                    ; 7
    MSG "unknown type (use num, str or lstr; lists: num or str)" ; 8
    MSG "a str holds at most 8 characters (use lstr)"           ; 9
    MSG "string is not closed on its line"                      ; 10
    MSG "name is already declared"                              ; 11
    MSG "too many variables"                                    ; 12
    MSG "generated output is too large"                         ; 13
    MSG "could not write the output file"                       ; 14
    MSG "names starting with __ are reserved for .ns files"     ; 15
    MSG "value has the wrong type here"                         ; 16
    MSG "unknown name"                                          ; 17
    MSG "that name is not a list"                               ; 18
    MSG "that name is not a str / lstr"                         ; 19
    MSG "file is UTF-16: save it as UTF-8 or ANSI"              ; 20
    MSG "expected ':' at the end of the line (conditions can't be joined: use bool)" ; 21
    MSG "elif / else without a matching if"                     ; 22
    MSG "indentation does not match any open block"             ; 23
    MSG "strings can only be compared with == and !="           ; 24
    MSG "blocks are nested too deeply (32 levels at most)"      ; 25
    MSG "text is longer than 4096 bytes (the lstr limit)"       ; 26
    MSG "def is only allowed at the top level (not inside a block)" ; 27
    MSG "the return type is not known yet: put a ret with a value first, or write it in the header: def f (num n) num:" ; 28
    MSG "wrong number of arguments"                             ; 29
    MSG "ret outside of a def"                                  ; 30
    MSG "binary literal is longer than 32768 bits"              ; 31
    MSG "bin variables can only be declared outside a def (they can still be used inside one)" ; 32
    MSG "a class is run with call(name); a def is called as name(args)" ; 33
    MSG "unknown fs. / mem. function (fs.zip, unzip, secure, unsecure and the permission / owner functions are not available yet)" ; 34
    MSG "mem.size needs one number from 1 to 268435456, once, before any other mem. function (and not with [mem-mode ADVANCED])" ; 35
    MSG "unknown [mem-mode]: the only one is [mem-mode ADVANCED], alone on the very first line" ; 36
    MSG "i\ needs a path ending in .ns, on a line of its own outside any block" ; 37
    MSG "cannot read the included .ns file (missing, or bigger than the space left for included files)" ; 38
    MSG "too many included files (63), or includes nested more than 8 deep" ; 39
    MSG "private goes in front of var, tvar, list, class or def" ; 40
    MSG "a public class with this name is already defined in another file (use private or another name)" ; 41
    MSG "[interpret] must be alone on its line, once, before any code (nothing but blanks or a # comment after it)" ; 42
    MSG "this script is marked [interpret]: it is never compiled, run it with  nlang --run <file>" ; 43

STR s_msg_err,  "nlang: error 0x"
STR s_msg_line, " (line "
STR s_msg_in,   " (in "
STR s_msg_cl,   ", line "
STR s_msg_end,  "): "
STR s_msg_nl,   `\n`
STR s_msg_wrote, "nlang: wrote "
STR s_msg_comp,  "nlang: compiling "
STR s_msg_open,  " ("
STR s_msg_bytes, " bytes"
STR s_msg_pkg,   ", package file"
STR s_msg_adv,   ", [mem-mode ADVANCED]: mem. uses real addresses, unchecked"
STR s_msg_close, `)\n`
STR s_msg_done,  "nlang: done - "
STR s_msg_stmts, " statements"
STR s_msg_skipd, " not compiled yet)"
STR s_msg_names, " names declared"
STR s_msg_comma, ", "
STR s_msg_ind,   "  ["
STR s_msg_rb,    "] "
STR s_msg_todo,  "   (not compiled yet)"
hex_digits: db "0123456789abcdef"

section .text

; From this point on is the compiler for the code.
; The functions are as follows:
; if ### % ###: - Basic logic, depends on a boolean value, represented here by hashes for the values and a % for the type of comparison operation.
; elif ### % ###: - More logic, allowing nested if-else conditions to be replaced with a single, longer block of code. Identical in functionality to the 'if' function.
; else: - Function for what happens should an if condition and all elif conditions are not met.
; while ### % ###: - Loop that continues until a condition is not met
; until ### % ###: - Loop that continues until a contition is met
; for @ = *: - Loop that continues until a value, here represented as an @, is equal to a number, represented as an *.
; var num/str/lstr @@@ [= *] - Defines a variable. Its name is represented here as '@@@', and the brackets show an optional way of defining the variable immediately. Otherwise, the variable is initialized to 0 or '0'. Num sets the variable type to a number. Str sets the variable type to a string, at most 8 characters. Lstr sets the variable type to a long string, using RAM space to store the value. Lstr variables are slower, but can contain much more data at once.
; tvar num/str/lstr @@@ [= *] - Defines a temporary variable. Its name is represented here as '@@@', and the brackets show an optional way of defining the variable immediately. Otherwise, the variable is initialized to 0 or '0'. Num sets the variable type to a number. Str sets the variable type to a string, at most 8 characters. Lstr sets the variable type to a long string, using RAM space to store the value. Lstr variables are slower, but can contain much more data at once. Temporary variables only exist in the compiled variable table for the duration of the active function, script, or function.
; list functions - Functions that allow the user to manipulate lists, which are arrays of values. The functions are as follows:
; list num/str @@@ - Creates a list of values, named here as '@@@'. The list can be of numbers or strings, but not long strings. The list is stored in RAM, and entries can be accessed with the list.@@@[#] function.
; list.@@@[#] - Used to access a value in a list, where the list is named here as '@@@', and the index of the value is represented here as '#'.
; list.@@@.append * - Appends a value, represented here as '*', to the end of a list, where the list is named here as '@@@'.
; list.@@@.insert #, * - Inserts a value, represented here as '*', into a list, where the list is named here as '@@@', and the index of the value is represented here as '#'.
; list.@@@.remove # - Removes a value from a list, where the list is named here as '@@@', and the index of the value is represented here as '#'.
; list.@@@.clear - Clears all values from a list, where the list is named here as '@@@'.
; list.@@@.length - Returns the number of values in a list, where the list is named here as '@@@'.
; list.@@@.sort - Sorts the values in a list by value (in the case of numerical lists), where the list is named here as '@@@'.
; @@@[#] - Used to find the value at digit # in the string @@@.
; @@@.length - Returns the length of the string @@@.
; # - Used to mark a comment. Single hashes mean one line, every character of text after that point. Triple hashes mean a multi-line comment, which continues until the next triple hash.
; bool ### % ### - used to compute boolean functions seperately, used when defining a variable's value. The result is stored in the variable, and can be used later in the code.
; var bin @@@ [= *] - Defines a binary variable: a string of bits (up to 32768) used directly as bits, not as text. Literals are 0b1010 (binary) and 0xF0 (4 bits per hex digit); x.length is the number of bits, x[p] is the bit at position p counted from the LEFT (0 = first bit) as a num, x[lo:hi] a slice; << >> shift, <<< >>> rotate, add wraps, `,` joins bits, b\n = bin(n).
; @ and @ / @ or @ / @ xor @ - Bitwise operations between bins; the shorter bin is padded with zeros on the left. Put 'not' before the operator to invert the result (nand, nor, xnor): a not and b. 'not a' flips every bit. Operations run left to right.
; bin(n) / num(b) - Convert a num to a 64-bit bin / the lowest 64 bits of a bin to a num. == and != compare bins. In a text join a bin shows as 0b....
; class @@@: - Defines a block of code that does not run by itself: it only runs when something calls it with call(@@@). A class takes no arguments and returns no value; the variables declared in it are global.
; call(@@@) - Runs the class named @@@. Only classes are run this way (functions are called as name(args)).
; def @@@ (args): - Defines a function. The name is represented here as '@@@', and arguments, however many are needed, are represented as 'args'. The function is called by using the name of the function, and passing in the arguments. The function can return a value, which can be used in the code.
; (WORKING, in this form:  i\ lib/util.ns   or   import lib/util.ns   on a line of its own outside any block.  The raw text of the .ns file is
;  compiled at that place; the path is looked up next to the file with the i\ line; a file is included once; only .ns files.
;  Names are per file: the variables, lists and defs of an included file belong to it alone (labels v<file>_name); only its public classes
;  are shared, a class marked  private  is not.  private goes in front of var, tvar, list, class and def.  Defs only run when called.)
; import @@@ - Imports the compiled code of another file to this location in this file. The name of the file is represented here as '@@@', and the file must be in the same directory as this file, in the defined directory, in the system's PATH, or from locations such as GitHub using its URL, then its file location. This allows projects built on a GitHub repository to be compiled and run without needing to manually download the new files, replace the file in the directory, and recompile the code, as opposed to simply recompiling the code.
; mem. functions - Functions that allow the user to manipulate memory, such as copying, moving, and deleting data. These functions are as follows:
; (WORKING.  Addresses are offsets into an arena of the program (1 MiB; mem.size N before the first mem. function changes that, up to
;  268435456); an address outside it ends the program with 0x209.  A byte at a time: mem.get gives 0 - 255, mem.set stores the low 8 bits.
;  clear and copy take the bytes from the first address to the last one, both included; copy may overlap.
;  Statements:  mem.set 0x10 = 65    mem.clear 0x10:0x1F    mem.copy 0x10:0x1F, 0x40    mem.copy 0x10, 0x40 (one byte)
;  Values need parentheses:  var num b = mem.get(0x10).   Addresses are number expressions.
;  If the very first line of the file is  [mem-mode ADVANCED]  the addresses are the real addresses of the running program and nothing
;  is checked (mem.size is then an error).  A program without any mem. function has no arena at all.)
; mem.get 0xXXXXX - Gets the value of the memory address, represented here as '0xXXXXX', and returns it. Used when defining a variable's value.
; mem.set 0xXXXXX = * - Sets the value of the memory address, represented here as '0xXXXXX', to a value, represented here as '*'.
; mem.clear 0xXXXXX:0xYYYYY - Clears the memory from the address represented here as '0xXXXXX' to the address represented here as '0xYYYYY'.
; mem.copy 0xXXXXX, 0xYYYYY - Copies the memory from the address represented here as '0xXXXXX' to the address represented here as '0xYYYYY'.
; fs. functions - Functions that allow the user to manipulate files, such as creating, deleting, and moving files. These functions are as follows:
; (WORKING: create delete move copy rename read write append list exists isdir mkdir rmdir getdir getsize gettime.
;  Statements are written  fs.write 'a.txt', 'text'  (or with parentheses); values need parentheses:  var lstr t = fs.read('a.txt')
;  See "fs.xxx" at the fs_table.  NOT YET: zip unzip secure unsecure getperm setperm modperm getowner setowner getsecure setsecure.)
; fs.create @@@ - Creates a file with the name represented here as '@@@'.
; fs.delete @@@ - Deletes a file with the name represented here as '@@@'.
; fs.move @@@, @@@ - Moves a file from the first location represented here as '@@@' to the second location represented here as '@@@'.
; fs.copy @@@, @@@ - Copies a file from the first location represented here as '@@@' to the second location represented here as '@@@'.
; fs.rename @@@, @@@ - Renames a file from the first name represented here as '@@@' to the second name represented here as '@@@'.
; fs.read @@@ - Reads a file with the name represented here as '@@@' and returns its contents.
; fs.write @@@, * - Writes a value, represented here as '*', to a file with the name represented here as '@@@'.
; fs.append @@@, * - Appends a value, represented here as '*', to a file with the name represented here as '@@@'.
; fs.list @@@ - Lists the contents of a directory with the name represented here as '@@@'.
; fs.exists @@@ - Checks if a file with the name represented here as '@@@' exists. Returns true if it does, false if it does not.
; fs.isdir @@@ - Checks if a directory with the name represented here as '@@@' exists. Returns true if it does, false if it does not.
; fs.mkdir @@@ - Creates a directory with the name represented here as '@@@'.
; fs.rmdir @@@ - Removes a directory with the name represented here as '@@@'.
; fs.getdir - Gets the current working directory and returns it.
; fs.getsize @@@ - Gets the size of a file with the name represented here as '@@@' and returns it.
; fs.gettime @@@ - Gets the last modified time of a file with the name represented here as '@@@' and returns it.
; fs.zip @@@, @@@ - Zips a file or directory with the name represented here as '@@@' and saves it to the location represented here as '@@@'.
; fs.unzip @@@, @@@ - Unzips a file with the name represented here as '@@@' to the location represented here as '@@@'.
; fs.secure @@@ - Secures a file with the name represented here as '@@@' by encrypting it.
; fs.unsecure @@@ - Unsecures a file with the name represented here as '@@@' by decrypting it.
; fs.getperm @@@ - Gets the permissions of a file or directory with the name represented here as '@@@' and returns it.
; fs.setperm @@@, * - Sets the permissions of a file or directory with the name represented here as '@@@' to the value represented here as '*'.
; fs.modperm @@@, * - Modifies the permissions of a file or directory with the name represented here as '@@@' to the value represented here as '*'.
; fs.getowner @@@ - Gets the owner of a file or directory with the name represented here as '@@@' and returns it.
; fs.setowner @@@, * - Sets the owner of a file or directory with the name represented here as '@@@' to the value represented here as '*'.
; fs.getsecure @@@ - Gets the security status of a file or directory with the name represented here as '@@@' and returns it.
; fs.setsecure @@@, * - Sets the security status of a file or directory with the name represented here as '@@@' to the value represented here as '*'.

; Register plan inside compile (all Windows non-volatile, so they survive calls):
;   rsi = cursor        r12 = end of input     r13 = comment state
;   r14 = statement flag (FN_*)                r15 = base of var_table
;   rdi = start of the current token, rbx = error code
compile_legacy:
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub  rsp, 32                ; shadow space; 7 pushes + 32 keeps rsp 16-byte aligned

    lea  rsi, [buffer]
    mov  r12, [bytes_read]
    add  r12, rsi
    mov  [cur_base], rsi
    mov  [cur_end], r12
    mov  byte [cur_file], 0
    mov  byte [file_cnt], 0
    mov  byte [priv_flag], 0
    mov  dword [inc_depth], 0
    lea  rax, [inc_pool]
    mov  [inc_top], rax
    lea  rdx, [path_buf]        ; file 0 is the script itself (i\ looks next to it)
    xor  ecx, ecx
.pth_l:
    cmp  byte [rdx + rcx], 0
    je   .pth_d
    inc  ecx
    jmp  .pth_l
.pth_d:
    lea  rax, [inc_tab]
    mov  [rax], rdx
    mov  [rax + 8], rcx
    lea  r15, [var_table]
    xor  r13d, r13d
    xor  r14d, r14d
    xor  ebx, ebx
    mov  dword [blk_depth], 0
    mov  dword [chain_ctr], 0
    mov  dword [cur_indent], 0
    call detect_ns              ; package names are only legal in .ns files
    cmp  qword [bytes_read], 2  ; a UTF-16 file (BOM FF FE or FE FF) would be read as garbage
    jb   .not_utf16
    movzx eax, word [rsi]
    cmp  ax, 0xFEFF
    je   .utf16
    cmp  ax, 0xFFFE
    jne  .not_utf16
.utf16:
    mov  bx, ERR_UTF16
    jmp  error
.not_utf16:
    mov  rcx, rsi               ; UTF-16 without a BOM: source text never contains a NUL byte
.nul_scan:
    cmp  rcx, r12
    jae  .text_ok
    cmp  byte [rcx], 0
    je   .utf16
    inc  rcx
    jmp  .nul_scan
.text_ok:
    call mem_mode_scan          ; [mem-mode ADVANCED] on the first line
    call skip_blank_lines       ; blank lines and comments may come before [interpret]
    call interpret_scan         ; [interpret] before any code (then --run is required)
    call skip_blank_lines
    call mem_mode_scan          ; [mem-mode ADVANCED] after [interpret] (does nothing when it was already seen on line 1)
    call print_start            ; "nlang: compiling <file> (N bytes)"
    call out_begin              ; NASM header

.func_logic:
    cmp  rsi, r12
    jae  .end_of_file
    movzx eax, byte [rsi]

    cmp  r13d, CMT_LINE
    je   .in_line_comment
    cmp  r13d, CMT_BLOCK
    je   .in_block_comment

    cmp  al, '#'
    je   .comment_start
    cmp  al, 0x0A
    je   .newline
    cmp  al, ' '
    je   .next_char
    cmp  al, 0x09
    je   .next_char
    cmp  al, 0x0D
    je   .next_char

    call ident_char             ; eax = 1 if this starts a token
    test eax, eax
    jnz  .token
    cmp  byte [rsi], '['        ; [mem-mode ...] anywhere but the first line is a mistake, not a comment
    jne  .next_char
    lea  rcx, [rsi + 9]
    cmp  rcx, r12
    ja   .next_char
    cmp  dword [rsi], '[mem'
    jne  .chk_interp
    cmp  dword [rsi + 4], '-mod'
    jne  .next_char
    cmp  byte [rsi + 8], 'e'
    jne  .next_char
    mov  bx, ERR_MEM_MODE
    jmp  error
.chk_interp:                    ; [interpret] anywhere but the first line is a mistake too
    cmp  dword [rsi], '[int'
    jne  .next_char
    cmp  dword [rsi + 4], 'erpr'
    jne  .next_char
    mov  bx, ERR_INTERPRET
    jmp  error
    ; Operators, quotes, brackets...: not handled yet (TODO), just skip them.

.next_char:
    inc  rsi
    jmp  .func_logic

.newline:
    test r14d, r14d
    jz   .nl_done
    call write_current_func     ; the statement ended: hand it to the writer
.nl_done:
    xor  r14d, r14d             ; a statement ends at the end of its line
    mov  byte [priv_flag], 0
    jmp  .next_char

; ---- comments ---------------------------------------------------------------
; The old state machine overwrote its own flag on every newline (all paths ended
; in `mov r14, 0xFFFF`), so everything after the first newline was treated as an
; endless multi-line comment, and any '#' inside a '#' comment ended it early.
.comment_start:
    mov  r13d, CMT_LINE
    lea  rcx, [rsi + 3]
    cmp  rcx, r12
    ja   .next_char
    cmp  byte [rsi + 1], '#'
    jne  .next_char
    cmp  byte [rsi + 2], '#'
    jne  .next_char
    mov  r13d, CMT_BLOCK
    add  rsi, 3
    jmp  .func_logic

.in_line_comment:
    cmp  al, 0x0A
    jne  .next_char
    xor  r13d, r13d
    jmp  .newline

.in_block_comment:
    cmp  al, '#'
    jne  .next_char
    lea  rcx, [rsi + 3]
    cmp  rcx, r12
    ja   .next_char
    cmp  byte [rsi + 1], '#'
    jne  .next_char
    cmp  byte [rsi + 2], '#'
    jne  .next_char
    xor  r13d, r13d
    add  rsi, 3
    jmp  .func_logic

; ---- tokens -----------------------------------------------------------------
; Detection used to run per CHARACTER with first-letter dispatch ('i' -> if, 'e'
; -> else, ...), which mis-detects any identifier and skipped a character when
; testing "fs"/"else". Now a whole token is scanned, then matched.
.token:
    mov  rdi, rsi
.tok_loop:
    inc  rsi
    cmp  rsi, r12
    jae  .tok_done
    movzx eax, byte [rsi]
    call ident_char
    test eax, eax
    jnz  .tok_loop
.tok_done:
    mov  rcx, rsi
    sub  rcx, rdi               ; token length, rsi is just past the token

    movzx eax, byte [rdi]
    sub  eax, '0'
    cmp  eax, 9
    jbe  .func_logic            ; numeric literal (TODO: emit constants)
    cmp  rcx, 255
    ja   .err_name_too_long

    test r14d, r14d
    jnz  .as_variable           ; mid-statement: keywords are only variables here

    ; A statement may start here: find out how far it is indented and which block it belongs to.
    mov  [tk_ptr], rdi
    mov  [tk_len], rcx
    call match_keyword
    test eax, eax
    jnz  .kw_have
    cmp  rcx, 1                 ; i\ path.ns  is import
    jne  .kw_have
    cmp  byte [rdi], 'i'
    jne  .kw_have
    cmp  byte [rsi], '\'
    jne  .kw_have
    mov  eax, FN_IMPORT
.kw_have:
    mov  [bl_kw], eax
    call line_indent            ; EAX = indentation, or -1 when something else precedes it on the line
    cmp  eax, -1
    je   .not_first
    mov  [bl_w], eax
    mov  [cur_indent], eax
    mov  byte [bl_first], 1
    call blocks_line_start      ; ends finished blocks (emitting their labels); EAX = 1: continues an if-chain
    mov  [bl_cont], eax
    jmp  .indent_done
.not_first:
    mov  eax, [cur_indent]
    mov  [bl_w], eax
    mov  byte [bl_first], 0
    mov  dword [bl_cont], 0
    mov  eax, [bl_kw]           ; if / elif / else only start a statement at the beginning of a line
    cmp  eax, FN_IF
    je   .not_a_stmt
    cmp  eax, FN_ELIF
    je   .not_a_stmt
    cmp  eax, FN_ELSE
    jne  .indent_done
.not_a_stmt:
    mov  dword [bl_kw], 0
.indent_done:
    mov  rdi, [tk_ptr]
    mov  rcx, [tk_len]
    mov  eax, [bl_kw]
    test eax, eax
    jz   .as_variable
    cmp  eax, FN_PRIVATE
    jne  .not_priv
    cmp  byte [bl_first], 0     ; only at the start of a line; elsewhere it is just a name
    je   .as_variable
    mov  byte [priv_flag], 1    ; private var / tvar / list / class / def: look at the word after it
    call skip_blanks
    cmp  rsi, r12
    jae  .err_private
    call read_ident
    test rcx, rcx
    jz   .err_private
    push qword [tk_ptr]
    push qword [tk_len]
    mov  [tk_ptr], rdi
    mov  [tk_len], rcx
    call match_keyword
    pop  qword [tk_len]
    pop  qword [tk_ptr]
    cmp  eax, FN_VAR
    je   .priv_ok
    cmp  eax, FN_TVAR
    je   .priv_ok
    cmp  eax, FN_LISTDECL
    je   .priv_ok
    cmp  eax, FN_CLASS
    je   .priv_ok
    cmp  eax, FN_DEF
    jne  .err_private
.priv_ok:
    mov  [bl_kw], eax
.not_priv:
    mov  r14d, eax
    call note_stmt              ; count it (and show it with -v)
    mov  eax, r14d
    cmp  eax, FN_VAR
    je   .decl
    cmp  eax, FN_TVAR
    je   .decl
    cmp  eax, FN_LISTDECL
    je   .decl
    cmp  eax, FN_LISTOP
    je   .list_op
    cmp  eax, FN_IF
    je   .if_stmt
    cmp  eax, FN_ELIF
    je   .elif_stmt
    cmp  eax, FN_ELSE
    je   .else_stmt
    cmp  byte [bl_first], 0     ; loops / def only start a statement at the beginning of a line
    je   .func_logic
    cmp  eax, FN_WHILE
    je   .while_stmt
    cmp  eax, FN_UNTIL
    je   .until_stmt
    cmp  eax, FN_FOR
    je   .for_stmt
    cmp  eax, FN_DEF
    je   .def_stmt
    cmp  eax, FN_CLASS
    je   .class_stmt
    cmp  eax, FN_RET
    je   .ret_stmt
    cmp  eax, FN_IMPORT
    je   .import_stmt
    cmp  eax, FN_FS
    je   .fs_stmt
    cmp  eax, FN_MEM
    je   .fs_stmt
    jmp  .func_logic
.opaque:
    mov  dword [cb_chain], 0
    mov  dword [cb_k], 0
    mov  al, BK_OPAQUE
    call push_frame
    jmp  .func_logic
.decl:
    mov  al, [rsi]              ; 'var' / 'tvar' / 'list' must be followed by a space or tab
    cmp  al, ' '
    je   .decl_ok
    cmp  al, 0x09
    jne  .err_invalid_var
.decl_ok:
    cmp  r14d, FN_LISTDECL
    je   .list_decl
    call parse_var_decl         ; consumes the rest of the statement, writes it out
    jmp  .stmt_done
.list_decl:
    call parse_list_decl
.stmt_done:
    xor  r14d, r14d
    jmp  .func_logic
.list_op:
    call parse_list_op          ; RDI / RCX still hold the token list.name.method
    xor  r14d, r14d
    jmp  .func_logic

; ---- if / elif / else ---------------------------------------------------------
; Generated code for   if A == B: ... elif C > D: ... else: ...   (n = chain number):
;       <A into rax> mov rbx, rax / <B into rax> / cmp rbx, rax / jne if_n_1
;       ...if body...        jmp if_n_end
;   if_n_1:  <C> ... / <D> ... / cmp rbx, rax / jle if_n_2
;       ...elif body...      jmp if_n_end
;   if_n_2:  ...else body...
;   if_n_end:
.if_stmt:
    inc  dword [chain_ctr]
    mov  eax, [chain_ctr]
    mov  [cb_chain], eax
    mov  dword [cb_k], 1
    call write_comment_if
    call parse_condition
    call expect_colon_end
    mov  al, BK_IF
    call push_frame
    jmp  .stmt_done
.elif_stmt:
    cmp  dword [bl_cont], 1
    jne  .err_else_no_if
    call top_frame
    mov  eax, [r8 + 8]
    mov  [cb_chain], eax
    mov  eax, [r8 + 12]
    mov  [cb_k], eax
    call write_jmp_end          ; the branch that just ended jumps over the rest of the chain
    call write_label_next       ; ... and a failed condition lands here
    inc  dword [cb_k]
    call write_comment_elif
    call parse_condition
    call expect_colon_end
    call top_frame
    mov  eax, [cb_k]
    mov  [r8 + 12], eax
    mov  dword [r8 + 4], BODY_UNSET
    jmp  .stmt_done
.else_stmt:
    cmp  dword [bl_cont], 1
    jne  .err_else_no_if
    call top_frame
    mov  eax, [r8 + 8]
    mov  [cb_chain], eax
    mov  eax, [r8 + 12]
    mov  [cb_k], eax
    call write_jmp_end
    call write_label_next
    call write_comment_else
    call expect_colon_end
    call top_frame
    mov  byte [r8 + 16], BK_ELSE
    mov  dword [r8 + 4], BODY_UNSET
    jmp  .stmt_done
.err_else_no_if:
    mov  bx, ERR_ELSE_NO_IF
    jmp  error

; ---- while / until / for -------------------------------------------------------------
; while A < B:            until A < B:               for i = N:
;   lp_n_top:               lp_n_top:                  <N into rax>  mov [lp_n_tgt], rax   (N is evaluated once)
;     <cond>, jump to         <cond>, jump to        lp_n_top:
;     if_n_1 when FALSE       if_n_1 when TRUE         cmp [v_i], [lp_n_tgt] / je if_n_1
;     ...body...              ...body...               ...body...
;     jmp lp_n_top            jmp lp_n_top             i moves one step toward N (+1 or -1), jmp lp_n_top
;   if_n_1:                 if_n_1:                  if_n_1:
.while_stmt:
    mov  byte [cond_neg], 0
    jmp  .loop_common
.until_stmt:
    mov  byte [cond_neg], 1
.loop_common:
    inc  dword [chain_ctr]
    mov  eax, [chain_ctr]
    mov  [cb_chain], eax
    mov  dword [cb_k], 1
    mov  eax, r14d
    call write_comment_loop     ; "; while" / "; until", then  lp_n_top:
    call write_loop_top
    call parse_condition
    call expect_colon_end
    mov  al, BK_LOOP
    call push_frame
    jmp  .stmt_done
.for_stmt:
    inc  dword [chain_ctr]
    mov  eax, [chain_ctr]
    mov  [cb_chain], eax
    mov  dword [cb_k], 1
    call skip_blanks
    cmp  rsi, r12
    jae  .err_invalid_var
    call read_ident             ; the loop variable: a declared num
    test rcx, rcx
    jz   .err_invalid_var
    mov  [fo_name], rdi
    mov  [fo_len], rcx
    call find_var
    test rax, rax
    jz   .err_unknown_name
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    jnz  .err_wrong_type
    call skip_blanks
    cmp  rsi, r12
    jae  .err_invalid_var
    cmp  byte [rsi], '='
    jne  .err_invalid_var
    inc  rsi
    call write_comment_for
    call write_for_decl
    call parse_cmp_operand      ; the target: a number, a num variable, s.length ...
    test al, al
    jnz  .err_wrong_type
    call write_for_head
    call expect_colon_end
    mov  al, BK_FOR
    call push_frame
    jmp  .stmt_done
.err_unknown_name:
    mov  bx, ERR_UNKNOWN_VAR
    jmp  error

; ---- def / ret ----------------------------------------------------------------------
.class_stmt:
    cmp  dword [blk_depth], 0
    jne  .err_def_nested
    call parse_class_header
    call expect_colon_end
    mov  eax, [cur_fn_id]
    mov  [cb_chain], eax
    mov  dword [cb_k], 0
    mov  al, BK_DEF
    call push_frame
    jmp  .stmt_done
.def_stmt:
    cmp  dword [blk_depth], 0
    jne  .err_def_nested
    call parse_def_header
    call expect_colon_end
    mov  eax, [cur_fn_id]
    mov  [cb_chain], eax
    mov  dword [cb_k], 0
    mov  al, BK_DEF
    call push_frame
    jmp  .stmt_done
.err_def_nested:
    mov  bx, ERR_DEF_NESTED
    jmp  error
.ret_stmt:
    cmp  qword [cur_fn], 0
    je   .err_ret_outside
    call skip_blanks
    cmp  rsi, r12
    jae  .ret_bare
    mov  al, [rsi]
    cmp  al, 0x0A
    je   .ret_bare
    cmp  al, 0x0D
    je   .ret_bare
    cmp  al, '#'
    je   .ret_bare
    call parse_expr
    mov  [ex_type], al
    call expect_end
    mov  r8, [cur_fn]
    movzx eax, byte [r8 + 21]
    cmp  eax, 2                 ; a function that returns an lstr takes a str too
    jne  .ret_nw
    cmp  byte [ex_type], 1
    jne  .ret_nw
    call write_str_to_sb
    mov  byte [ex_type], 2
    mov  r8, [cur_fn]
    movzx eax, byte [r8 + 21]
.ret_nw:
    cmp  eax, 0xFF
    jne  .ret_chk
    mov  al, [ex_type]
    mov  [r8 + 21], al          ; the first ret decides the type of the function
    jmp  .ret_emit
.ret_chk:
    cmp  al, [ex_type]
    jne  .err_wrong_type
.ret_emit:
    movzx eax, byte [ex_type]
    call write_ret_value
    jmp  .stmt_done
.ret_bare:
    mov  r8, [cur_fn]
    movzx eax, byte [r8 + 21]
    cmp  eax, 0xFF
    jne  .rb1
    mov  byte [r8 + 21], 0xFE   ; no value
    jmp  .rb2
.rb1:
    cmp  eax, 0xFE
    jne  .err_wrong_type
.rb2:
    call expect_end
    call write_ret_void
    jmp  .stmt_done
.err_ret_outside:
    mov  bx, ERR_RET_OUTSIDE
    jmp  error

; ---- fs.name args   or   fs.name(args)   as a statement ------------------------------------
.fs_stmt:                       ; RDI / RCX = the token, RSI just past it
    cmp  rcx, 8
    jne  .not_msize
    cmp  dword [rdi], 'mem.'
    jne  .not_msize
    cmp  dword [rdi + 4], 'size'
    je   .mem_size              ; mem.size N: a directive, nothing is generated
.not_msize:
    call fs_find
    test rax, rax
    jz   .err_fs_unknown
    mov  [call_fn], rax
    call note_builtin
    call skip_blanks
    mov  byte [call_np], 1
    cmp  rsi, r12
    jae  .fs_go
    cmp  byte [rsi], '('
    jne  .fs_go
    inc  rsi
    mov  byte [call_np], 0
.fs_go:
    mov  al, 1                  ; a value that is not used is fine
    call parse_call
    call expect_end
    jmp  .stmt_done
.err_fs_unknown:
    mov  bx, ERR_FS_UNKNOWN
    jmp  error
.err_private:
    mov  bx, ERR_PRIVATE
    jmp  error
.err_import:
    mov  bx, ERR_IMPORT
    jmp  error
.err_import_read:
    mov  bx, ERR_IMPORT_READ
    jmp  error
.err_import_limit:
    mov  bx, ERR_IMPORT_LIMIT
    jmp  error

; ---- i\ path.ns   (or  import path.ns) ----------------------------------------------------------------------
; The text of the .ns file is compiled right here, as if it were typed in at this place.  The path is looked up next to the file
; that contains the i\ line, and a file is included only once.  Inside the included file the variables, lists and defs
; are the file's own (the generated labels are v<file>_name); only its public classes can be used from the other files.
.import_stmt:
    cmp  byte [bl_first], 0
    je   .err_import
    cmp  dword [blk_depth], 0
    jne  .err_import
    cmp  rcx, 1                 ; the token was "i": the backslash is next
    jne  .imp_path
    inc  rsi
.imp_path:
    call skip_blanks
    mov  rdi, rsi               ; the path runs to the end of the line (or a # comment)
.imp_e:
    cmp  rsi, r12
    jae  .imp_end
    mov  al, [rsi]
    cmp  al, 0x0A
    je   .imp_end
    cmp  al, 0x0D
    je   .imp_end
    cmp  al, '#'
    je   .imp_end
    inc  rsi
    jmp  .imp_e
.imp_end:
    mov  rcx, rsi               ; (RSI stays at the end of the path: the rest of the line is the importing file's)
.imp_trim:
    cmp  rcx, rdi
    jbe  .imp_trimmed
    mov  al, [rcx - 1]
    cmp  al, ' '
    je   .imp_t1
    cmp  al, 0x09
    jne  .imp_trimmed
.imp_t1:
    dec  rcx
    jmp  .imp_trim
.imp_trimmed:
    sub  rcx, rdi               ; length of the path
    cmp  rcx, 4
    jb   .err_import
    cmp  rcx, 1000
    ja   .err_import
    cmp  byte [rdi + rcx - 3], '.'
    jne  .err_import
    cmp  byte [rdi + rcx - 2], 'n'
    jne  .err_import
    cmp  byte [rdi + rcx - 1], 's'
    jne  .err_import
    call import_join            ; RAX = the full path (NUL-terminated, at inc_top), RCX = its length
    mov  [imp_ptr], rax
    mov  [imp_len], rcx
    movzx r8d, byte [file_cnt]  ; already included?  then there is nothing to do
    mov  r9d, 1
.imp_dup:
    cmp  r9d, r8d
    ja   .imp_new
    mov  eax, r9d
    shl  eax, 4
    lea  rdx, [inc_tab]
    cmp  [rdx + rax + 8], rcx
    jne  .imp_dn
    mov  r10, [rdx + rax]
    mov  rdi, [imp_ptr]
    xor  r11d, r11d
.imp_dc:
    mov  al, [r10 + r11]
    cmp  al, [rdi + r11]
    jne  .imp_dn
    inc  r11
    cmp  r11, rcx
    jb   .imp_dc
    jmp  .imp_done              ; the same file again
.imp_dn:
    inc  r9d
    jmp  .imp_dup
.imp_new:
    cmp  byte [file_cnt], INC_FILES
    jae  .err_import_limit
    cmp  dword [inc_depth], INC_DEPTH
    jae  .err_import_limit
    inc  byte [file_cnt]
    movzx eax, byte [file_cnt]
    shl  eax, 4
    lea  rdx, [inc_tab]
    mov  r8, [imp_ptr]
    mov  [rdx + rax], r8
    mov  [rdx + rax + 8], rcx
    lea  r8, [r8 + rcx + 16]    ; the text goes after the path, 16-byte aligned
    and  r8, -16
    mov  [inc_top], r8
    lea  rax, [inc_pool + INC_POOL]
    sub  rax, r8
    jbe  .err_import_read
    mov  [imp_rem], rax
    mov  rcx, [imp_ptr]         ; os_read_file( path, buffer, size )
    mov  rdx, r8
    mov  r8, rax
    call os_read_file
    cmp  rax, -1
    je   .err_import_read
    cmp  rax, [imp_rem]         ; as big as the space: it may have been cut off
    jae  .err_import_read
    mov  [imp_bytes], rax
    mov  rdx, [inc_top]
    cmp  rax, 2                 ; the same text checks as for the main file
    jb   .imp_nobom
    movzx ecx, word [rdx]
    cmp  cx, 0xFEFF
    je   .imp_utf16
    cmp  cx, 0xFFFE
    je   .imp_utf16
.imp_nobom:
    xor  ecx, ecx
.imp_nul:
    cmp  rcx, [imp_bytes]
    jae  .imp_push
    cmp  byte [rdx + rcx], 0
    je   .imp_utf16
    inc  rcx
    jmp  .imp_nul
.imp_utf16:
    mov  bx, ERR_UTF16
    jmp  error
.imp_push:
    mov  eax, [inc_depth]       ; remember where to go on when the included text is done
    imul eax, eax, 64
    lea  rdx, [inc_stack]
    add  rdx, rax
    mov  [rdx], rsi
    mov  [rdx + 8], r12
    mov  rax, [cur_base]
    mov  [rdx + 16], rax
    mov  rax, [cur_end]
    mov  [rdx + 24], rax
    mov  al, [cur_file]
    mov  [rdx + 32], al
    mov  al, [is_ns]
    mov  [rdx + 33], al
    inc  dword [inc_depth]
    mov  rsi, [inc_top]
    mov  r12, rsi
    add  r12, [imp_bytes]
    mov  [cur_base], rsi
    mov  [cur_end], r12
    mov  al, [file_cnt]
    mov  [cur_file], al
    mov  byte [is_ns], 1        ; included files are .ns files: names starting with __ are allowed there
    lea  rax, [r12 + 16]
    and  rax, -16
    mov  [inc_top], rax
    mov  dword [cur_indent], 0
.imp_done:
    xor  r14d, r14d
    jmp  .func_logic
.inc_return:                    ; the end of an included file: back to the line after the import
    dec  dword [inc_depth]
    mov  eax, [inc_depth]
    imul eax, eax, 64
    lea  rdx, [inc_stack]
    add  rdx, rax
    mov  rsi, [rdx]
    mov  r12, [rdx + 8]
    mov  rax, [rdx + 16]
    mov  [cur_base], rax
    mov  rax, [rdx + 24]
    mov  [cur_end], rax
    mov  al, [rdx + 32]
    mov  [cur_file], al
    mov  al, [rdx + 33]
    mov  [is_ns], al
    xor  r14d, r14d
    xor  r13d, r13d
    mov  dword [cur_indent], 0
    mov  byte [priv_flag], 0
    jmp  .func_logic
.mem_size:                      ; mem.size N : the arena has N bytes (1 .. MEM_MAX); once, before any other mem. function
    cmp  byte [mem_used], 0
    jne  .err_mem_size
    cmp  byte [mem_sized], 0
    jne  .err_mem_size
    cmp  byte [mem_raw], 0
    jne  .err_mem_size
    call skip_blanks
    cmp  rsi, r12
    jae  .err_mem_size
    mov  al, [rsi]
    sub  al, '0'
    cmp  al, 9
    ja   .err_mem_size          ; (a sign or a name is not a size)
    call parse_number
    test rax, rax
    jz   .err_mem_size
    cmp  rax, MEM_MAX
    ja   .err_mem_size
    mov  [mem_size], eax
    mov  byte [mem_sized], 1
    call expect_end
    jmp  .stmt_done
.err_mem_size:
    mov  bx, ERR_MEM_SIZE
    jmp  error

; ---- a call as a statement: name(args) ---------------------------------------------
.call_stmt:
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call fn_find
    test rax, rax
    jnz  .fn_there
    cmp  qword [as_len], 4      ; call( name ): runs a class
    jne  .err_unknown_name
    mov  rdi, [as_name]
    cmp  dword [rdi], 'call'
    jne  .err_unknown_name
    jmp  .call_class
.fn_there:
    cmp  byte [rax + 30], 0
    jne  .err_class_call        ; a class can't be called like a function
    mov  [call_fn], rax
    inc  rsi                    ; past '('
    mov  r14d, FN_ASSIGN
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call note_stmt
    mov  al, 1                  ; a call with no value is fine here
    call parse_call
    call expect_end
    jmp  .stmt_done
.call_named:                    ; RSI at the class name
    call parse_call_named
    mov  r14d, FN_ASSIGN
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call note_stmt
    mov  al, 1
    call parse_call
    call expect_end
    jmp  .stmt_done
.call_class:                    ; RSI at '('
    inc  rsi
    call parse_call_target
    mov  r14d, FN_ASSIGN
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call note_stmt
    mov  al, 1                  ; the value, if there is one, is dropped
    call parse_call
    call expect_end
    jmp  .stmt_done
.err_class_call:
    mov  bx, ERR_CLASS_CALL
    jmp  error
.err_wrong_type:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

.as_variable:                   ; a name: at the start of a line it may be  x = ...  x += ...  x -= ...
    test r14d, r14d
    jnz  .func_logic            ; inside a statement that is not compiled yet
    cmp  byte [bl_first], 0
    je   .func_logic
    mov  [as_name], rdi
    mov  [as_len], rcx
    call skip_blanks
    cmp  rsi, r12
    jae  .func_logic
    cmp  qword [as_len], 4      ; call NAME(args): runs a class, the name goes after "call"
    jne  .not_named
    mov  rdi, [as_name]
    cmp  dword [rdi], 'call'
    jne  .not_named
    mov  al, [rsi]
    call is_ident_start
    test eax, eax
    jnz  .call_named
.not_named:
    mov  al, [rsi]
    cmp  al, '('
    je   .call_stmt
    cmp  al, '='
    je   .as_eq
    cmp  al, '+'
    je   .as_plus
    cmp  al, '-'
    jne  .func_logic
    mov  byte [as_kind], 2
    jmp  .as_op2
.as_plus:
    mov  byte [as_kind], 1
.as_op2:                        ; "+=" / "-="
    lea  rax, [rsi + 1]
    cmp  rax, r12
    jae  .func_logic
    cmp  byte [rsi + 1], '='
    jne  .func_logic
    add  rsi, 2
    jmp  .as_go
.as_eq:                         ; "=" but not "=="
    mov  byte [as_kind], 0
    lea  rax, [rsi + 1]
    cmp  rax, r12
    jae  .as_eq1
    cmp  byte [rsi + 1], '='
    je   .func_logic
.as_eq1:
    inc  rsi
.as_go:
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call find_var
    test rax, rax
    jz   .err_unknown_name
    mov  r14d, FN_ASSIGN
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call note_stmt
    call parse_assign
    jmp  .stmt_done

.err_invalid_var:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.err_name_too_long:
    mov  bx, ERR_NAME_TOO_LONG
    jmp  error

.end_of_file:
    cmp  r13d, CMT_BLOCK
    jne  .ok
    mov  bx, ERR_UNTERMINATED_CMT
    jmp  error
.ok:
    test r14d, r14d
    jz   .close_blocks
    call write_current_func     ; last statement had no trailing newline
.close_blocks:
    call close_all_blocks       ; end of file ends every open block
    cmp  dword [inc_depth], 0
    jne  .inc_return            ; the end of an included file, not of the program
.finish:
    call purge_tvars            ; temporaries die with the script
    call out_end                ; footer, then write <input>.nasm
    call print_summary          ; "nlang: done - N statements, ..."
    call print_ok               ; "nlang: wrote <file> (N bytes)"
    ; TODO: also call purge_tvars when a `def` body / block ends (scopes aren't parsed yet)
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

; TODO compilation modes (were empty fall-through labels):
;   standard_compile / shell_compile / core_compile

; ---- helpers ----------------------------------------------------------------

; Report the error, then exit with 0x100 + BX. Aligns the stack itself so it is
; safe from any depth. (RSI is still compile's cursor, which gives the line.)
error:
    movzx eax, bx
    add  eax, 0x100
    mov  [err_code], eax
    and  rsp, -16
    sub  rsp, 32
    call print_error
    mov  ecx, [err_code]
    jmp  os_exit

%macro PUT 1
    lea  rdx, [%1]
    mov  ecx, %1_len
    call put_text
%endmacro

; "nlang: error 0x10b (line 2): name is already declared"  -> stderr
print_error:
    mov  dword [mb_len], 0
    PUT  s_msg_err
    mov  eax, [err_code]
    call put_hex3
    mov  eax, [err_code]
    cmp  eax, 0x100 + ERR_OUTPUT_FULL    ; these two are not about a line of the source
    je   .no_line
    cmp  eax, 0x100 + ERR_WRITE_FAILED
    je   .no_line
    cmp  eax, 0x100 + ERR_UTF16
    je   .no_line
    cmp  byte [cur_file], 0
    je   .main_line
    PUT  s_msg_in               ; "(in lib/x.ns, line 3)"
    movzx eax, byte [cur_file]
    shl  eax, 4
    lea  rdx, [inc_tab]
    mov  rcx, [rdx + rax + 8]
    mov  rdx, [rdx + rax]
    call put_text
    PUT  s_msg_cl
    jmp  .line_no
.main_line:
    PUT  s_msg_line
.line_no:
    call count_line
    call put_dec
    PUT  s_msg_end
    jmp  .text
.no_line:
    mov  ecx, 2                          ; ": "
    lea  rdx, [s_msg_end + 1]
    call put_text
.text:
    mov  eax, [err_code]
    sub  eax, 0x100 + 5                  ; index into err_msgs
    cmp  eax, ERR_COUNT
    jae  .done
    lea  rdx, [err_msgs]
.skip:
    test eax, eax
    jz   .found
    movzx ecx, byte [rdx]
    lea  rdx, [rdx + rcx + 1]
    dec  eax
    jmp  .skip
.found:
    movzx ecx, byte [rdx]
    inc  rdx
    call put_text
.done:
    PUT  s_msg_nl
    mov  ecx, 2                          ; stderr
    lea  rdx, [msg_buf]
    mov  r8d, [mb_len]
    jmp  os_write_std

; "nlang: wrote <output file>"  -> stdout
print_ok:
    cmp  byte [run_flag], 0
    jne  .quiet
    jmp  .go_print_ok
.quiet:
    ret
.go_print_ok:
    mov  dword [mb_len], 0
    PUT  s_msg_wrote
    lea  rdx, [out_path]
    xor  ecx, ecx
.len:
    cmp  byte [rdx + rcx], 0
    je   .got
    inc  ecx
    jmp  .len
.got:
    call put_text
    PUT  s_msg_open
    mov  rax, [out_len]
    call put_dec
    PUT  s_msg_bytes
    PUT  s_msg_close
    jmp  flush_stdout

; send msg_buf to stdout
flush_stdout:
    mov  ecx, 1                          ; stdout
    lea  rdx, [msg_buf]
    mov  r8d, [mb_len]
    jmp  os_write_std

; "nlang: compiling .\script.n (2314 bytes)"   (", package file" for a .ns)
print_start:
    cmp  byte [run_flag], 0
    jne  .quiet
    jmp  .go_print_start
.quiet:
    ret
.go_print_start:
    mov  dword [mb_len], 0
    PUT  s_msg_comp
    lea  rdx, [path_buf]
    xor  ecx, ecx
.len:
    cmp  byte [rdx + rcx], 0
    je   .got
    inc  ecx
    jmp  .len
.got:
    call put_text
    PUT  s_msg_open
    mov  rax, [bytes_read]
    call put_dec
    PUT  s_msg_bytes
    cmp  byte [is_ns], 0
    je   .close
    PUT  s_msg_pkg
.close:
    cmp  byte [mem_raw], 0
    je   .noadv
    PUT  s_msg_adv
.noadv:
    PUT  s_msg_close
    jmp  flush_stdout

; "nlang: done - 31 statements (2 not compiled yet), 24 names declared"
print_summary:
    cmp  byte [run_flag], 0
    je   .go_summary
    ret
.go_summary:
    mov  dword [mb_len], 0
    PUT  s_msg_done
    mov  eax, [stmt_count]
    call put_dec
    PUT  s_msg_stmts
    cmp  dword [skip_count], 0
    je   .names
    PUT  s_msg_open
    mov  eax, [skip_count]
    call put_dec
    PUT  s_msg_skipd
.names:
    PUT  s_msg_comma
    movzx eax, byte [r15]                ; variables + lists left in the table
    call put_dec
    PUT  s_msg_names
    PUT  s_msg_nl
    jmp  flush_stdout

; A statement starts (R14D = FN_* flag, RDI = keyword, RSI just past it). Count it;
; with -v also show it:   "  [12] var num a = 5"   (+ "(not compiled yet)" if so)
; Preserves every register compile uses.
note_stmt:
    inc  dword [stmt_count]
    mov  byte [ns_flag], 0
    cmp  r14d, FN_VAR
    je   .compiled
    cmp  r14d, FN_TVAR
    je   .compiled
    cmp  r14d, FN_LISTDECL
    je   .compiled
    cmp  r14d, FN_LISTOP
    je   .compiled
    cmp  r14d, FN_IF
    je   .compiled
    cmp  r14d, FN_ELIF
    je   .compiled
    cmp  r14d, FN_ELSE
    je   .compiled
    cmp  r14d, FN_ASSIGN
    je   .compiled
    cmp  r14d, FN_DEF
    je   .compiled
    cmp  r14d, FN_CLASS
    je   .compiled
    cmp  r14d, FN_RET
    je   .compiled
    cmp  r14d, FN_WHILE
    je   .compiled
    cmp  r14d, FN_UNTIL
    je   .compiled
    cmp  r14d, FN_FOR
    je   .compiled
    cmp  r14d, FN_FS
    je   .compiled
    cmp  r14d, FN_IMPORT
    je   .compiled
    cmp  r14d, FN_MEM
    je   .compiled
    inc  dword [skip_count]
    mov  byte [ns_flag], 1
.compiled:
    cmp  byte [verbose], 0
    je   .ret
    push rbx                             ; 5 pushes: keeps rsp 16-byte aligned for the calls
    push rcx
    push rdx
    push rsi
    push rdi
    mov  dword [mb_len], 0
    PUT  s_msg_ind
    call count_line                      ; EAX = line number of RSI
    call put_dec
    PUT  s_msg_rb
    mov  rbx, [cur_base]
    mov  rdx, rdi
.back:                                   ; start of this line
    cmp  rdx, rbx
    jbe  .start
    cmp  byte [rdx - 1], 0x0A
    je   .start
    dec  rdx
    jmp  .back
.start:
    cmp  rdx, rdi                        ; skip indentation
    jae  .indented
    cmp  byte [rdx], ' '
    je   .skip_one
    cmp  byte [rdx], 0x09
    jne  .indented
.skip_one:
    inc  rdx
    jmp  .start
.indented:
    mov  rcx, rsi                        ; end of this line
.fwd:
    cmp  rcx, r12
    jae  .end
    cmp  byte [rcx], 0x0A
    je   .end
    cmp  byte [rcx], 0x0D
    je   .end
    inc  rcx
    jmp  .fwd
.end:
    sub  rcx, rdx                        ; length of the line text
    cmp  rcx, 100
    jbe  .show
    mov  ecx, 100                        ; long lines are cut
.show:
    call put_text
    cmp  byte [ns_flag], 0
    je   .eol
    PUT  s_msg_todo
.eol:
    PUT  s_msg_nl
    call flush_stdout
    pop  rdi
    pop  rsi
    pop  rdx
    pop  rcx
    pop  rbx
.ret:
    ret

; append RDX/ECX (text, length) to msg_buf
put_text:
    lea  r9, [msg_buf]
    mov  r8d, [mb_len]
    add  r9, r8
    xor  eax, eax
.l: cmp  eax, ecx
    jae  .d
    mov  r10b, [rdx + rax]
    mov  [r9 + rax], r10b
    inc  eax
    jmp  .l
.d: add  [mb_len], ecx
    ret

put_dec:                        ; EAX as decimal
    mov  eax, eax
    lea  r9, [pd_buf + 24]
    mov  r10, r9
    mov  ecx, 10
.d: xor  edx, edx
    div  rcx
    add  dl, '0'
    dec  r9
    mov  [r9], dl
    test rax, rax
    jnz  .d
    mov  rdx, r9
    mov  rcx, r10
    sub  rcx, r9
    jmp  put_text

put_hex3:                       ; low 12 bits of EAX as 3 hex digits
    lea  r9, [hex_digits]
    lea  r10, [hx_buf]
    mov  edx, eax
    shr  edx, 8
    and  edx, 15
    mov  dl, [r9 + rdx]
    mov  [r10], dl
    mov  edx, eax
    shr  edx, 4
    and  edx, 15
    mov  dl, [r9 + rdx]
    mov  [r10 + 1], dl
    and  eax, 15
    mov  al, [r9 + rax]
    mov  [r10 + 2], al
    mov  rdx, r10
    mov  ecx, 3
    jmp  put_text

; line of the source RSI points into (1-based), capped at the end of the input
count_line:
    mov  rdx, [cur_base]
    mov  r8, [cur_end]
    mov  r9, rsi
    cmp  r9, r8
    jbe  .go
    mov  r9, r8
.go:
    mov  eax, 1
.l: cmp  rdx, r9
    jae  .d
    cmp  byte [rdx], 0x0A
    jne  .n
    inc  eax
.n: inc  rdx
    jmp  .l
.d: ret

; in: AL   out: EAX = 1 if AL is one of [A-Za-z0-9_.], else 0
ident_char:
    cmp  al, '_'
    je   .yes
    cmp  al, '.'
    je   .yes
    cmp  al, '0'
    jb   .no
    cmp  al, '9'
    jbe  .yes
    or   al, 0x20
    cmp  al, 'a'
    jb   .no
    cmp  al, 'z'
    jbe  .yes
.no:
    xor  eax, eax
    ret
.yes:
    mov  eax, 1
    ret

; in: RDI = token, RCX = length   out: EAX = FN_* flag, 0 if not a keyword
match_keyword:
    lea  r8, [kw_table]
.entry:
    movzx r9d, byte [r8]
    test r9d, r9d
    jz   .prefixes
    cmp  r9, rcx
    jne  .skip
    xor  r10d, r10d
.cmp:
    mov  al, [r8 + 1 + r10]
    cmp  al, [rdi + r10]
    jne  .skip
    inc  r10
    cmp  r10, rcx
    jb   .cmp
    movzx eax, word [r8 + 1 + r9]
    ret
.skip:
    lea  r8, [r8 + r9 + 3]      ; length byte + name + 2-byte flag
    jmp  .entry
.prefixes:
    cmp  rcx, 5                 ; "list." + at least one more character
    jbe  .try_mem
    cmp  dword [rdi], 'list'
    jne  .try_mem
    cmp  byte [rdi + 4], '.'
    jne  .try_mem
    mov  byte [ls_short], 0
    mov  eax, FN_LISTOP
    ret
.try_mem:
    cmp  rcx, 4
    jbe  .try_fs
    cmp  dword [rdi], 'mem.'
    jne  .try_fs
    mov  eax, FN_MEM
    ret
.try_fs:
    cmp  rcx, 3
    jbe  .none
    cmp  word [rdi], 'fs'
    jne  .none
    cmp  byte [rdi + 2], '.'
    jne  .none
    mov  eax, FN_FS
    ret
.none:
    jmp  list_short

; NAME.method where NAME is a list: the same as list.NAME.method
list_short:
    xor  r8d, r8d
.f: cmp  r8, rcx
    jae  .no
    cmp  byte [rdi + r8], '.'
    je   .dot
    inc  r8
    jmp  .f
.dot:
    test r8, r8
    jz   .no
    lea  rax, [r8 + 1]
    cmp  rax, rcx
    jae  .no
    push rdi
    push rcx
    mov  rcx, r8
    call find_var
    pop  rcx
    pop  rdi
    test rax, rax
    jz   .no
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    cmp  eax, 3
    jb   .no
    cmp  eax, 4
    ja   .no
    mov  byte [ls_short], 1
    mov  eax, FN_LISTOP
    ret
.no:
    xor  eax, eax
    ret

; in: RDI = token, RCX = length, R15 = var_table
; out: RAX = address of the variable's record (its length byte), or 0
; clobbers RDX, R8-R11. Compares the whole name (the old code compared only the
; first character, did `movzx r8, ah`-style tricks that left dirty upper bits,
; and never finished the "found" path).
find_var:                       ; in an included file the stored name is  <file number><name>  : the variables of each file are its own
    cmp  byte [cur_file], 0
    je   find_var_raw
    test rcx, rcx
    jz   find_var_raw
    push rdi
    push rcx
    lea  r8, [fv_key]
    mov  al, [cur_file]
    mov  [r8], al
    xor  r9d, r9d
.k: mov  al, [rdi + r9]
    mov  [r8 + 1 + r9], al
    inc  r9
    cmp  r9, rcx
    jb   .k
    lea  rdi, [fv_key]
    inc  rcx
    call find_var_raw
    pop  rcx
    pop  rdi
    ret
find_var_raw:
    movzx r8d, byte [r15]       ; number of variables
    lea  rdx, [r15 + 1]
.next:
    test r8d, r8d
    jz   .none
    movzx r9d, byte [rdx]       ; name length
    movzx r10d, byte [rdx + 1]  ; type
    cmp  r9, rcx
    jne  .skip
    xor  r11d, r11d
.cmp:
    mov  al, [rdx + 2 + r11]
    cmp  al, [rdi + r11]
    jne  .skip
    inc  r11
    cmp  r11, rcx
    jb   .cmp
    mov  [fv_hit], rdx          ; a match: keep looking, a later (local) one hides it
    jmp  .skip
.skip:
    lea  rdx, [rdx + 2 + r9]    ; -> value
    and  r10d, VAR_TYPE_MASK    ; ignore the temporary flag when sizing the record
    cmp  r10d, 2
    jne  .fixed
    xor  eax, eax               ; long string: decode big-endian length, skip payload
    mov  r11d, 8
.len:
    shl  rax, 8
    movzx r10d, byte [rdx]
    or   rax, r10
    inc  rdx
    dec  r11d
    jnz  .len
    add  rdx, rax
    dec  r8d
    jmp  .next
.fixed:
    add  rdx, 8
    dec  r8d
    jmp  .next
.none:
    mov  rax, [fv_hit]
    mov  qword [fv_hit], 0
    ret

; ---- var / tvar declarations ------------------------------------------------
; These helpers use RSI (cursor) and R12 (end) from compile; they clobber
; RAX, RCX, RDX, RDI, RBX, R8-R11 only.

skip_blanks:                    ; skip spaces and tabs
.l: cmp  rsi, r12
    jae  .d
    mov  al, [rsi]
    cmp  al, ' '
    je   .n
    cmp  al, 0x09
    jne  .d
.n: inc  rsi
    jmp  .l
.d: ret

read_ident:                     ; out: RDI = start, RCX = length (0 = none)
    mov  rdi, rsi
.l: cmp  rsi, r12
    jae  .d
    mov  al, [rsi]
    call ident_char
    test eax, eax
    jz   .d
    inc  rsi
    jmp  .l
.d: mov  rcx, rsi
    sub  rcx, rdi
    ret

; ---- names reserved for .ns files ---------------------------------------------
; A variable name that starts with "__" (two underscores) is reserved for packages:
; it may only be defined in a .ns file; anywhere else defining one is error 0x10F.
; (The check is in parse_var_decl; to change the prefix, change it there.)

; Sets is_ns = 1 if the input path ends in ".ns" (the opener already validated it).
detect_ns:
    lea  rdx, [path_buf]
    xor  r8d, r8d               ; last '.'
.scan:
    mov  al, [rdx]
    test al, al
    jz   .done
    cmp  al, '.'
    jne  .next
    mov  r8, rdx
.next:
    inc  rdx
    jmp  .scan
.done:
    mov  byte [is_ns], 0
    test r8, r8
    jz   .ret
    cmp  dword [r8], 0x00736E2E ; ".ns", NUL
    jne  .ret
    mov  byte [is_ns], 1
.ret:
    ret

; out: RAX = value. Accepts [-]decimal or [-]0xHEX.
parse_number:
    xor  r9d, r9d               ; negative?
    cmp  rsi, r12
    jae  .bad
    cmp  byte [rsi], '-'
    jne  .digits
    mov  r9d, 1
    inc  rsi
.digits:
    xor  eax, eax
    xor  r10d, r10d             ; digit count
    mov  r11d, 10               ; base
    lea  rcx, [rsi + 2]
    cmp  rcx, r12
    ja   .loop
    cmp  byte [rsi], '0'
    jne  .loop
    mov  dl, [rsi + 1]
    or   dl, 0x20
    cmp  dl, 'x'
    jne  .loop
    mov  r11d, 16
    add  rsi, 2
.loop:
    cmp  rsi, r12
    jae  .done
    movzx edx, byte [rsi]
    sub  edx, '0'
    cmp  edx, 9
    jbe  .have
    cmp  r11d, 16
    jne  .done
    movzx edx, byte [rsi]
    or   edx, 0x20
    sub  edx, 'a'
    cmp  edx, 5
    ja   .done
    add  edx, 10
.have:
    imul rax, r11
    add  rax, rdx
    inc  r10d
    inc  rsi
    jmp  .loop
.done:
    test r10d, r10d
    jz   .bad
    test r9d, r9d
    jz   .ret
    neg  rax
.ret:
    ret
.bad:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; Reads 'text' or "text" (no escape sequences yet) -> vd_lit_ptr / vd_lit_len.
parse_string_lit:
    cmp  rsi, r12
    jae  .bad
    mov  al, [rsi]
    cmp  al, "'"
    je   .open
    cmp  al, '"'
    jne  .bad
.open:
    inc  rsi
    mov  [vd_lit_ptr], rsi
.scan:
    cmp  rsi, r12
    jae  .unterminated
    cmp  byte [rsi], 0x0A
    je   .unterminated
    cmp  byte [rsi], al
    je   .closed
    inc  rsi
    jmp  .scan
.closed:
    mov  rcx, rsi
    sub  rcx, [vd_lit_ptr]
    mov  [vd_lit_len], rcx
    inc  rsi                    ; past the closing quote
    ret
.unterminated:
    mov  bx, ERR_UNTERMINATED_STR
    jmp  error
.bad:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; var|tvar  num|str|lstr  name  [= literal]      (RSI is just past the keyword)
; Parses the rest of the statement, enters the variable in the table and writes
; its NASM. Leaves RSI at the end of the statement (newline / '#' / EOF).
parse_var_decl:
    call skip_blanks
    mov  [vd_start], rsi
    call read_ident
    test rcx, rcx
    jz   .syntax
    cmp  rcx, 3
    jne  .try_lstr
    cmp  word [rdi], 'in'       ; int = num
    jne  .not_int
    cmp  byte [rdi + 2], 't'
    jne  .bad_type
    mov  byte [vd_type], 0
    jmp  .got_type
.not_int:
    cmp  word [rdi], 'nu'
    jne  .try_str
    cmp  byte [rdi + 2], 'm'
    jne  .bad_type
    mov  byte [vd_type], 0
    jmp  .got_type
.try_str:
    cmp  word [rdi], 'bi'
    je   .try_bin
    cmp  word [rdi], 'st'
    jne  .bad_type
    cmp  byte [rdi + 2], 'r'
    jne  .bad_type
    mov  byte [vd_type], 1
    jmp  .got_type
.try_bin:
    cmp  byte [rdi + 2], 'n'
    jne  .bad_type
    cmp  qword [cur_fn], 0
    je   .bin_ok
    cmp  byte [cur_class], 0
    je   .bin_local
.bin_ok:
    mov  byte [vd_type], 5
    jmp  .got_type
.bin_local:
    mov  bx, ERR_BIN_LOCAL
    jmp  error
.try_lstr:
    cmp  rcx, 4
    jne  .bad_type
    cmp  dword [rdi], 'lstr'
    jne  .bad_type
    mov  byte [vd_type], 2
.got_type:
    call read_new_name          ; validates the name, sets vd_name / vd_len

    cmp  r14d, FN_TVAR
    sete al
    mov  [vd_temp], al
    mov  byte [vd_has_init], 0
    mov  byte [vd_init_kind], 0
    mov  qword [vd_value], 0
    cmp  byte [vd_type], 1
    jne  .def_lit
    mov  qword [vd_value], 0x30 ; str defaults to '0'
.def_lit:
    lea  rax, [zero_char]       ; lstr defaults to "0"
    mov  [vd_lit_ptr], rax
    mov  qword [vd_lit_len], 1

    call skip_blanks
    cmp  rsi, r12
    jae  .end_check
    cmp  byte [rsi], '='
    jne  .end_check
    inc  rsi
    call skip_blanks
    mov  byte [vd_has_init], 1
    mov  [ex_start], rsi
    cmp  byte [vd_type], 0xFE
    je   .untyped
    cmp  byte [vd_type], 5
    jne  .not_bin
    mov  byte [ex_hint], 1      ; a bin: always an expression (0x... is read as bits)
    jmp  .do_expr
.not_bin:
    cmp  byte [vd_type], 2
    jne  .not_lstr
    cmp  rsi, r12
    jae  .literal               ; (the literal parser reports the missing value)
    mov  al, [rsi]
    cmp  al, "'"
    je   .literal
    cmp  al, '"'
    je   .literal
    jmp  .do_expr               ; lstr: anything but a plain literal is an expression
.not_lstr:
    cmp  rsi, r12
    jae  .literal
    call at_bool                ; var num ok = bool a < b
    test eax, eax
    jz   .not_bool
    mov  rsi, [ex_start]
    jmp  .do_expr
.not_bool:
    mov  al, [rsi]
    call is_ident_start
    test eax, eax
    jz   .literal
    call try_builtin            ; var num n = num(b)
    test eax, eax
    jz   .nb1
    mov  rsi, [ex_start]
    jmp  .do_expr
.nb1:
    call try_call               ; var num n = f(1, 2)
    test eax, eax
    jz   .expr
    mov  rsi, [ex_start]
    jmp  .do_expr
.literal:
    cmp  byte [vd_type], 0
    jne  .init_str
    call parse_number
    mov  [vd_value], rax
    jmp  .chk_op
.expr:
    call parse_value_expr       ; var, s.length, s[#], list.x.length, list.x[#]
    mov  [cmp_tmp], al
    call skip_blanks
    cmp  rsi, r12
    jae  .plain
    mov  dl, [rsi]
    cmp  dl, '+'
    je   .rewind
    cmp  dl, ','
    je   .rewind
    cmp  dl, '-'
    je   .rewind
    cmp  dl, '*'
    je   .rewind
    cmp  dl, '/'
    je   .rewind
    cmp  dl, '%'
    je   .rewind
.plain:
    mov  al, [cmp_tmp]
    cmp  al, [vd_type]
    je   .k1
    cmp  byte [vd_type], 1      ; the only copy between types: lstr -> str (fit checked at run time)
    jne  .mismatch
    cmp  al, 2
    jne  .mismatch
.rewind:
    mov  rsi, [ex_start]
    jmp  .do_expr
.k1:
    mov  byte [vd_init_kind], 1
    jmp  .end_check
.init_str:
    call parse_string_lit
    cmp  byte [vd_type], 2
    je   .chk_op
    call pack_str_lit           ; str: up to 8 chars in a qword, first char lowest
    mov  [vd_value], rax
.chk_op:                        ; a literal followed by + or , is the start of an expression
    call skip_blanks
    cmp  rsi, r12
    jae  .end_check
    mov  al, [rsi]
    cmp  al, '+'
    je   .rewind
    cmp  al, ','
    je   .rewind
    cmp  al, '-'
    je   .rewind
    cmp  al, '*'
    je   .rewind
    cmp  al, '/'
    je   .rewind
    cmp  al, '%'
    je   .rewind
    jmp  .end_check
.do_expr:
    call parse_expr             ; code that leaves the value in rax; AL = its type
    mov  [ex_type], al
    cmp  byte [vd_type], 5
    je   .dx_bin
    cmp  byte [vd_type], 0
    jne  .dx_text
    test al, al
    jnz  .mismatch
    jmp  .dx_ok
.dx_text:
    test al, al
    jz   .mismatch
    cmp  al, 3                  ; a bin is not text
    je   .mismatch
    jmp  .dx_ok
.dx_bin:
    cmp  al, 3
    jne  .mismatch
.dx_ok:
    mov  byte [vd_init_kind], 2
    jmp  .dx_done
.untyped:                       ; var x = expr : the variable takes the type of the value
    call parse_expr
    mov  [ex_type], al
    cmp  al, 3
    jne  .u_set
    mov  al, 5
    cmp  qword [cur_fn], 0
    je   .u_set
    cmp  byte [cur_class], 0
    jne  .u_set
    mov  bx, ERR_BIN_LOCAL
    jmp  error
.u_set:
    mov  [vd_type], al
    mov  byte [vd_init_kind], 2
.dx_done:
    mov  qword [vd_lit_len], 0  ; an lstr starts empty; the code stores the value
.end_check:                     ; nothing but a comment may follow
    call skip_blanks
    cmp  rsi, r12
    jae  .store
    mov  al, [rsi]
    cmp  al, 0x0A
    je   .store
    cmp  al, 0x0D
    je   .store
    cmp  al, '#'
    je   .store
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.store:
    call add_var
    jmp  write_var              ; tail call
.bad_type:
    call skip_blanks            ; a word that is no type, then '=' : var name = expr
    cmp  rsi, r12
    jae  .really_bad
    cmp  byte [rsi], '='
    jne  .really_bad
    mov  rsi, [vd_start]
    mov  byte [vd_type], 0xFE
    jmp  .got_type
.really_bad:
    mov  bx, ERR_BAD_VAR_TYPE
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; ---- shared pieces -------------------------------------------------------------

; Reads the name of a variable / list that is being DEFINED: validates it, applies
; the reserved "__" rule and the redeclaration check, and fills vd_name / vd_len.
read_new_name:
    call skip_blanks
    call read_ident
    test rcx, rcx
    jz   .syntax
    movzx eax, byte [rdi]
    sub  eax, '0'
    cmp  eax, 9
    jbe  .syntax                ; a name can't start with a digit
    cmp  rcx, 255
    ja   .too_long
    cmp  byte [is_ns], 0
    jne  .name_ok               ; .ns files may define reserved names
    cmp  rcx, 2
    jb   .name_ok
    cmp  word [rdi], '__'       ; reserved prefix
    je   .reserved
.name_ok:
    mov  [vd_name], rdi
    mov  [vd_len], rcx
    call find_var
    test rax, rax
    jz   .fn_chk
    cmp  rax, [scope_lo]        ; a global can be hidden by a local of the same name
    jae  .redeclared            ; (scope_lo is 0 at the top level: every match is a redeclaration)
.fn_chk:
    mov  rdi, [vd_name]
    mov  rcx, [vd_len]
    xor  eax, eax
    call fn_clash               ; only a function of THIS file takes the name (the class clash is checked by the class header)
    test eax, eax
    jnz  .redeclared
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.too_long:
    mov  bx, ERR_NAME_TOO_LONG
    jmp  error
.reserved:
    mov  bx, ERR_RESERVED_NAME
    jmp  error
.redeclared:
    mov  bx, ERR_REDECLARED
    jmp  error

; Only a comment (or nothing) may follow on the line.
expect_end:
    call skip_blanks
    cmp  rsi, r12
    jae  .ok
    mov  al, [rsi]
    cmp  al, 0x0A
    je   .ok
    cmp  al, 0x0D
    je   .ok
    cmp  al, '#'
    je   .ok
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.ok:
    ret

is_ident_start:                 ; in: AL   out: EAX = 1 for a letter or '_'
    cmp  al, '_'
    je   .yes
    or   al, 0x20
    cmp  al, 'a'
    jb   .no
    cmp  al, 'z'
    jbe  .yes
.no:
    xor  eax, eax
    ret
.yes:
    mov  eax, 1
    ret

; in: RDI = token, RCX = length   out: EAX = 1 and RCX -= 7 if it ends in ".length"
strip_length:
    cmp  rcx, 8                 ; at least one name character + ".length"
    jb   .no
    lea  rdx, [rdi + rcx - 7]
    cmp  dword [rdx], '.len'
    jne  .no
    cmp  word [rdx + 4], 'gt'
    jne  .no
    cmp  byte [rdx + 6], 'h'
    jne  .no
    sub  rcx, 7
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; vd_lit_ptr / vd_lit_len -> RAX: up to 8 characters packed little-endian
pack_str_lit:
    mov  rcx, [vd_lit_len]
    cmp  rcx, 8
    ja   .long
    mov  rdx, [vd_lit_ptr]
    xor  eax, eax
.pack:
    test rcx, rcx
    jz   .done
    dec  rcx
    shl  rax, 8
    movzx r8d, byte [rdx + rcx]
    or   rax, r8
    jmp  .pack
.done:
    ret
.long:
    mov  bx, ERR_STR_TOO_LONG
    jmp  error

; ---- operands, values and lists -------------------------------------------------

; One operand -> opd_*: a number, a 'string', or the name of a variable.
; in: [opd_want] = the type it must have (0 num, 1 str)
parse_operand:
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    mov  al, [rsi]
    cmp  al, "'"
    je   .str
    cmp  al, '"'
    je   .str
    cmp  al, '-'
    je   .num
    mov  cl, al
    sub  cl, '0'
    cmp  cl, 9
    jbe  .num
    call is_ident_start
    test eax, eax
    jz   .syntax
    call read_ident
    call find_var
    test rax, rax
    jz   .unknown
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    cmp  al, [opd_want]
    jne  .mismatch              ; also rejects lstr and lists
    mov  [opd_name], rdi
    mov  [opd_len], rcx
    mov  byte [opd_kind], 1
    ret
.num:
    cmp  byte [opd_want], 0
    jne  .mismatch
    call parse_number
    mov  [opd_imm], rax
    mov  byte [opd_kind], 0
    ret
.str:
    cmp  byte [opd_want], 1
    jne  .mismatch
    call parse_string_lit
    call pack_str_lit
    mov  [opd_imm], rax
    mov  byte [opd_kind], 0
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.unknown:
    mov  bx, ERR_UNKNOWN_VAR
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; '[' number-or-variable ']'   -> opd_*
parse_index:
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], '['
    jne  .syntax
    inc  rsi
    mov  byte [opd_want], 0
    call parse_operand
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ']'
    jne  .syntax
    inc  rsi
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; a number expression (the code leaves it in RAX) parsed in the middle of another expression: the
; parser state (ex_*) of the outer expression is kept.   out: AL = type
parse_sub_expr:
    movzx eax, byte [ex_cur]
    push rax
    movzx eax, byte [ex_sb]
    push rax
    movzx eax, byte [ex_pure]
    push rax
    movzx eax, byte [ex_plus]
    push rax
    movzx eax, byte [ex_space]
    push rax
    movzx eax, byte [ex_noc]
    push rax
    movzx eax, byte [ex_binctx]
    push rax
    movzx eax, byte [ex_bin]
    push rax
    movzx eax, byte [ex_op]
    push rax
    mov  byte [ex_noc], 1
    mov  byte [ex_hint], 0
    call parse_expr
    mov  [sub_ty], al
    pop  rdx
    mov  [ex_op], dl
    pop  rdx
    mov  [ex_bin], dl
    pop  rdx
    mov  [ex_binctx], dl
    pop  rdx
    mov  [ex_noc], dl
    pop  rdx
    mov  [ex_space], dl
    pop  rdx
    mov  [ex_plus], dl
    pop  rdx
    mov  [ex_pure], dl
    pop  rdx
    mov  [ex_sb], dl
    pop  rdx
    mov  [ex_cur], dl
    movzx eax, byte [sub_ty]
    ret

; b[pos]  or  b[lo:hi]   ([expr_name] / [expr_len] = the bin variable, RSI at the '[').
; Positions are counted from the left (0 = the first bit, the most significant); lo:hi includes both ends.
; Both are number expressions.  out: AL = 0 (a bit) or 3 (a slice); expr_kind = EX_DONE
parse_bin_sub:
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], '['
    jne  .syntax
    inc  rsi
    push qword [expr_name]
    push qword [expr_len]
    call write_sub_begin
    call parse_sub_expr
    test al, al
    jnz  .mismatch
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ':'
    je   .slice
    cmp  byte [rsi], ']'
    jne  .syntax
    inc  rsi
    pop  qword [expr_len]
    pop  qword [expr_name]
    call write_bin_idx_end
    mov  byte [expr_kind], EX_DONE
    xor  eax, eax
    ret
.slice:
    inc  rsi
    call write_push_rax
    call parse_sub_expr
    test al, al
    jnz  .mismatch
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ']'
    jne  .syntax
    inc  rsi
    pop  qword [expr_len]
    pop  qword [expr_name]
    call write_bin_slice_end
    mov  byte [expr_kind], EX_DONE
    mov  eax, 3
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; EAX = 1 when a lone  0  or  1  is next (after blanks): consumed, and a one-bit constant bin is in RAX
at_bit_lit:
    call skip_blanks
    cmp  rsi, r12
    jae  .no
    mov  al, [rsi]
    cmp  al, '0'
    je   .ok
    cmp  al, '1'
    jne  .no
.ok:
    lea  rcx, [rsi + 1]
    cmp  rcx, r12
    jae  .yes
    movzx edx, al
    movzx eax, byte [rsi + 1]
    call ident_char
    mov  ecx, eax
    mov  eax, edx
    test ecx, ecx
    jnz  .no
.yes:
    sub  al, '0'
    mov  [bin_buf], al
    mov  qword [bin_bits], 1
    inc  rsi
    call write_lit_bin
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; A value on the right of 'var x =':
;   other_var | s.length | s[#] | list.x.length | list.x[#]
; out: AL = type of the value (0 num, 1 str); expr_* (and opd_* for an index) filled
parse_value_expr:
    call read_ident             ; RDI = token, RCX = length
    cmp  rcx, 6
    jb   .plain
    cmp  dword [rdi], 'list'
    jne  .plain
    cmp  byte [rdi + 4], '.'
    jne  .plain
    add  rdi, 5                 ; --- list.NAME.length / list.NAME[#]
    sub  rcx, 5
    call strip_length
    mov  [expr_kind], al        ; 1 = had ".length" (replaced by the EX_ code below)
    mov  [expr_name], rdi
    mov  [expr_len], rcx
    call find_var
    test rax, rax
    jz   .unknown
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    cmp  eax, 3
    jb   .not_list
    cmp  eax, 4
    ja   .not_list
.list_typed:
    cmp  byte [expr_kind], 1
    je   .list_len
    sub  eax, 3                 ; element type: list num -> num, list str -> str
    mov  [expr_type], al
    mov  byte [expr_kind], EX_LIST_IDX
    call parse_index
    mov  al, [expr_type]
    ret
.list_len:
    mov  byte [expr_kind], EX_LIST_LEN
    xor  eax, eax
    ret

.plain:                         ; --- NAME.length / NAME[#] / NAME
    call strip_length
    mov  [expr_kind], al
    mov  [expr_name], rdi
    mov  [expr_len], rcx
    call find_var
    test rax, rax
    jz   .unknown
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    cmp  eax, 3                 ; NAME.length / NAME[#] of a list, without list. in front
    jb   .p_notlist
    cmp  eax, 4
    ja   .p_notlist
    cmp  byte [expr_kind], 1
    je   .list_typed
    cmp  rsi, r12
    jae  .p_notlist
    cmp  byte [rsi], '['
    je   .list_typed
.p_notlist:
    cmp  byte [expr_kind], 1
    je   .str_len
    cmp  rsi, r12
    jae  .copy
    cmp  byte [rsi], '['
    je   .str_idx
.copy:
    cmp  eax, 5
    je   .copy_bin
    cmp  eax, 2
    ja   .mismatch              ; num, str and lstr can be copied (lists can't)
    mov  [expr_type], al
    mov  byte [expr_kind], EX_COPY
    ret
.copy_bin:
    mov  byte [expr_type], 3
    mov  byte [expr_kind], EX_COPY
    mov  eax, 3
    ret
.str_len:
    cmp  eax, 1
    je   .is_str_len
    cmp  eax, 5
    je   .is_bin_len
    cmp  eax, 2
    jne  .not_string
    mov  byte [expr_kind], EX_LSTR_LEN
    jmp  .len_done
.is_bin_len:
    mov  byte [expr_kind], EX_BIN_LEN
    jmp  .len_done
.is_str_len:
    mov  byte [expr_kind], EX_STR_LEN
.len_done:
    xor  eax, eax
    ret
.str_idx:
    cmp  eax, 1
    je   .is_str_idx
    cmp  eax, 5
    je   .is_bin_idx
    cmp  eax, 2
    jne  .not_string
    mov  byte [expr_kind], EX_LSTR_IDX
    jmp  .idx_done
.is_bin_idx:
    jmp  parse_bin_sub          ; b[pos] is a number (0 / 1), b[lo:hi] is a bin; code is written right away
.is_str_idx:
    mov  byte [expr_kind], EX_STR_IDX
.idx_done:
    call parse_index
    mov  eax, 1                 ; a character is a str
    ret
.unknown:
    mov  bx, ERR_UNKNOWN_VAR
    jmp  error
.not_list:
    mov  bx, ERR_NOT_A_LIST
    jmp  error
.not_string:
    mov  bx, ERR_NOT_A_STRING
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; list  num|str  name                                   (RSI is just past 'list')
parse_list_decl:
    call skip_blanks
    call read_ident
    cmp  rcx, 3
    jne  .bad_type
    cmp  word [rdi], 'nu'
    jne  .try_str
    cmp  byte [rdi + 2], 'm'
    jne  .bad_type
    mov  byte [vd_type], 3
    jmp  .got_type
.try_str:
    cmp  word [rdi], 'st'
    jne  .bad_type
    cmp  byte [rdi + 2], 'r'
    jne  .bad_type
    mov  byte [vd_type], 4
.got_type:
    call read_new_name
    mov  byte [vd_temp], 0
    mov  byte [vd_has_init], 0
    mov  byte [vd_init_kind], 0
    mov  qword [vd_value], 0
    call expect_end
    call add_var
    jmp  write_list_decl        ; tail call
.bad_type:                      ; includes 'lstr': lists hold numbers or short strings
    mov  bx, ERR_BAD_VAR_TYPE
    jmp  error

; list.NAME.append v | .insert #, v | .remove # | .clear | .sort
; in: RDI = the token "list.NAME.METHOD", RCX = its length; RSI just past it
; (.length and list.NAME[#] produce values, so they are only legal in an initialiser)
parse_list_op:
    lea  r8, [rdi + rcx]
.back:                          ; the method is whatever follows the last '.'
    dec  r8
    cmp  byte [r8], '.'
    jne  .back
    lea  r9, [rdi + 5]          ; start of NAME
    cmp  byte [ls_short], 0
    je   .nm5
    mov  r9, rdi                ; NAME.method: no "list." in front
.nm5:
    cmp  r8, r9
    jbe  .syntax                ; no name, or no method ("list.x")
    mov  [ls_name], r9
    mov  rax, r8
    sub  rax, r9
    mov  [ls_len], rax
    lea  r10, [rdi + rcx]
    inc  r8                     ; R8 = method, R10 = its length
    sub  r10, r8
    cmp  r10, 6
    jne  .len5
    cmp  dword [r8], 'appe'
    jne  .m_insert
    cmp  word [r8 + 4], 'nd'
    jne  .syntax
    mov  byte [ls_op], LS_APPEND
    jmp  .lookup
.m_insert:
    cmp  dword [r8], 'inse'
    jne  .m_remove
    cmp  word [r8 + 4], 'rt'
    jne  .syntax
    mov  byte [ls_op], LS_INSERT
    jmp  .lookup
.m_remove:
    cmp  dword [r8], 'remo'
    jne  .syntax
    cmp  word [r8 + 4], 've'
    jne  .syntax
    mov  byte [ls_op], LS_REMOVE
    jmp  .lookup
.len5:
    cmp  r10, 5
    jne  .len4
    cmp  dword [r8], 'clea'
    jne  .syntax
    cmp  byte [r8 + 4], 'r'
    jne  .syntax
    mov  byte [ls_op], LS_CLEAR
    jmp  .lookup
.len4:
    cmp  r10, 4
    jne  .syntax
    cmp  dword [r8], 'sort'
    jne  .syntax
    mov  byte [ls_op], LS_SORT
.lookup:
    mov  rdi, [ls_name]
    mov  rcx, [ls_len]
    call find_var
    test rax, rax
    jz   .unknown
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    cmp  eax, 3
    jb   .not_list
    cmp  eax, 4
    ja   .not_list
    mov  [ls_type], al
    sub  al, 3                  ; element type for the operands
    mov  cl, [ls_op]
    cmp  cl, LS_APPEND
    je   .append
    cmp  cl, LS_INSERT
    je   .insert
    cmp  cl, LS_REMOVE
    je   .remove
    jmp  .done                  ; clear / sort take no operands
.append:
    mov  [opd_want], al
    call parse_operand
    call write_load_val
    jmp  .done
.insert:
    mov  [expr_type], al        ; (scratch) element type, kept across the index operand
    mov  byte [opd_want], 0
    call parse_operand
    call write_load_idx
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ','
    jne  .syntax
    inc  rsi
    mov  al, [expr_type]
    mov  [opd_want], al
    call parse_operand
    call write_load_val
    jmp  .done
.remove:
    mov  byte [opd_want], 0
    call parse_operand
    call write_load_idx
.done:
    call expect_end
    jmp  write_list_op          ; tail call
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.unknown:
    mov  bx, ERR_UNKNOWN_VAR
    jmp  error
.not_list:
    mov  bx, ERR_NOT_A_LIST
    jmp  error

; Appends the vd_* declaration to var_table.
; (An lstr is entered with an empty payload: the table only needs its name/type.)
add_var:
    xor  ecx, ecx               ; length 0 never matches, so find_var walks to the end
    call find_var               ; ... and leaves RDX = end of the last record
    movzx eax, byte [r15]
    cmp  eax, 255
    jae  .full
    mov  r8, [vd_len]
    lea  r9, [rdx + r8 + 11]
    lea  rax, [r15 + VAR_TABLE_SIZE]
    cmp  r9, rax
    ja   .full
    xor  ecx, ecx               ; 1 when the name carries the number of its file
    cmp  byte [cur_file], 0
    je   .nopre
    cmp  r8, 255
    jae  .full
    mov  ecx, 1
.nopre:
    lea  rax, [r8 + rcx]
    mov  [rdx], al
    movzx eax, byte [vd_type]
    cmp  byte [vd_temp], 0
    je   .typed
    or   al, VAR_TEMP
.typed:
    mov  [rdx + 1], al
    test ecx, ecx
    jz   .nofile
    mov  al, [cur_file]
    mov  [rdx + 2], al
.nofile:
    mov  r9, [vd_name]
    xor  r10d, r10d
    lea  rax, [rdx + rcx]
.nc:
    mov  r11b, [r9 + r10]
    mov  [rax + 2 + r10], r11b
    inc  r10
    cmp  r10, r8
    jb   .nc
    lea  rdx, [rax + 2 + r8]
    xor  eax, eax
    cmp  byte [vd_type], 2
    je   .val
    mov  rax, [vd_value]
.val:
    mov  [rdx], rax
    inc  byte [r15]
    ret
.full:
    mov  bx, ERR_TABLE_FULL
    jmp  error

; ---- blocks: indentation, if / elif / else --------------------------------------
; A block is the run of lines indented deeper than the statement that opens it (like Python).
; Open blocks live on blk_stack, BLK_SIZE bytes each:
;   +0  dword  indentation of the header line (the if / elif / else)
;   +4  dword  indentation of the body (BODY_UNSET until its first line is seen)
;   +8  dword  chain number; the generated labels are if_<chain>_<k> and if_<chain>_end
;   +12 dword  k: number of the label the NEXT branch of the chain starts at
;   +16 byte   BK_IF / BK_ELSE / BK_OPAQUE / BK_LOOP / BK_FOR
;   +24 qword  for: the loop variable's name (in the source),  +32 qword: its length
; Rules: a tab moves to the next multiple of 4 columns; blank and comment-only lines don't count;
; a body may be empty; at the top level (no open block) any indentation is accepted; inside a
; block every line has to line up with the body or with an enclosing block.

; out: R8 = the innermost open block (blk_depth must be > 0). Clobbers EAX.
top_frame:
    mov  eax, [blk_depth]
    dec  eax
    imul eax, eax, BLK_SIZE
    lea  r8, [blk_stack]
    add  r8, rax
    ret

; in: AL = BK_*, [bl_w] = indentation of the header line, [cb_chain] / [cb_k]
push_frame:
    mov  r10b, al
    mov  ecx, [blk_depth]
    cmp  ecx, BLK_MAX
    jae  .too_deep
    imul ecx, ecx, BLK_SIZE
    lea  r8, [blk_stack]
    add  r8, rcx
    mov  eax, [bl_w]
    mov  [r8], eax
    mov  dword [r8 + 4], BODY_UNSET
    mov  eax, [cb_chain]
    mov  [r8 + 8], eax
    mov  eax, [cb_k]
    mov  [r8 + 12], eax
    mov  [r8 + 16], r10b
    mov  rax, [fo_name]
    mov  [r8 + 24], rax
    mov  rax, [fo_len]
    mov  [r8 + 32], rax
    inc  dword [blk_depth]
    ret
.too_deep:
    mov  bx, ERR_TOO_DEEP
    jmp  error

; Ends the innermost block: closes its if-chain in the output and pops it.
finalize_top:
    call top_frame
    movzx eax, byte [r8 + 16]
    cmp  eax, BK_OPAQUE
    je   .pop
    mov  ecx, [r8 + 8]
    mov  [cb_chain], ecx
    mov  ecx, [r8 + 12]
    mov  [cb_k], ecx
    mov  rcx, [r8 + 24]
    mov  [fo_name], rcx
    mov  rcx, [r8 + 32]
    mov  [fo_len], rcx
    cmp  eax, BK_LOOP
    je   .loop_end
    cmp  eax, BK_FOR
    je   .for_end
    cmp  eax, BK_DEF
    je   .def_end
    cmp  eax, BK_IF
    jne  .end_only
    call write_label_next       ; no else followed: a failed last condition lands here
.end_only:
    call write_label_end
.pop:
    dec  dword [blk_depth]
    ret
.loop_end:                      ; back to the test, and the exit lands after it
    call write_jmp_top
    call write_label_next
    jmp  .pop
.for_end:
    call write_for_step
    call write_label_next
    jmp  .pop
.def_end:                       ; the function's closing code; its parameters and locals go out of scope
    call write_def_end
    cmp  byte [cur_class], 0    ; (a class has no locals: its variables stay)
    jne  .cls_end
    mov  al, [scope_cnt]
    mov  [r15], al
.cls_end:
    mov  byte [cur_class], 0
    mov  qword [cur_fn], 0
    mov  dword [cur_fn_id], 0
    mov  qword [scope_lo], 0
    jmp  .pop

close_all_blocks:
    cmp  dword [blk_depth], 0
    je   .done
    call finalize_top
    jmp  close_all_blocks
.done:
    ret

; in: RDI = start of a token
; out: EAX = indentation of its line (space = 1, tab = to the next multiple of 4), or -1 if anything
;      other than blanks comes before the token on its line. Clobbers RCX, RDX, R8, R9.
line_indent:
    mov  rdx, [cur_base]
    mov  r8, rdi
.back:
    cmp  r8, rdx
    jbe  .at_start
    cmp  byte [r8 - 1], 0x0A
    je   .at_start
    dec  r8
    jmp  .back
.at_start:
    cmp  r8, rdx
    jne  .go
    lea  r9, [rdx + 3]          ; a UTF-8 BOM at the very start of the file is not indentation
    cmp  rdi, r9
    jb   .go
    cmp  word [rdx], 0xBBEF
    jne  .go
    cmp  byte [rdx + 2], 0xBF
    jne  .go
    add  r8, 3
.go:
    xor  eax, eax
.scan:
    cmp  r8, rdi
    jae  .done
    movzx ecx, byte [r8]
    cmp  cl, ' '
    je   .space
    cmp  cl, 0x09
    je   .tab
    cmp  cl, 0x0D
    je   .next
    mov  eax, -1
    ret
.space:
    inc  eax
    jmp  .next
.tab:
    add  eax, 4
    and  eax, -4
.next:
    inc  r8
    jmp  .scan
.done:
    ret

; A statement starts on a new line: [bl_w] = its indentation, [bl_kw] = its keyword (FN_*, 0 = none).
; Ends the blocks that this line is no longer part of (emitting their closing labels) and checks the
; indentation.  out: EAX = 1 when the line is an elif / else that continues the open if-chain.
blocks_line_start:
.loop:
    cmp  dword [blk_depth], 0
    je   .none                  ; top level: any indentation is fine
    call top_frame              ; R8
    mov  eax, [bl_w]
    mov  edx, [r8 + 4]
    cmp  edx, BODY_UNSET
    jne  .has_body
    cmp  eax, [r8]
    jbe  .ended                 ; not indented deeper than its header: the block had no body
    mov  [r8 + 4], eax          ; first line of the body: its indentation is the body's
    jmp  .none
.has_body:
    cmp  eax, edx
    je   .none                  ; an ordinary line of the body
    ja   .bad_indent            ; deeper than the body, with nothing opening a block
.ended:                         ; the body is over
    cmp  eax, [r8]
    ja   .bad_indent            ; between the header and the body: lines up with nothing
    jb   .close                 ; less than the header: the whole block is over
    mov  ecx, [bl_kw]           ; exactly as far in as the header
    cmp  ecx, FN_ELIF
    je   .chain
    cmp  ecx, FN_ELSE
    jne  .close
.chain:
    cmp  byte [r8 + 16], BK_IF
    jne  .no_if                 ; after an else (or a while ...) there is nothing to continue
    mov  eax, 1
    ret
.close:
    call finalize_top
    jmp  .loop
.none:
    xor  eax, eax
    ret
.bad_indent:
    mov  bx, ERR_BAD_INDENT
    jmp  error
.no_if:
    mov  bx, ERR_ELSE_NO_IF
    jmp  error

; ---- functions ------------------------------------------------------------------------
;   def name (num a, str b, lstr c):      ...body...       ret [value]          name(args)
; Function record (FN_SIZE bytes):  +160 file (0 = the main script, 1.. = included)  +161 private (1 = only usable in its file)
;   +0 name ptr  +8 name length  +16 id  +20 parameter count
;   +21 return type (0 num, 1 str, 2 lstr, 0xFE nothing, 0xFF not known yet)  +22 parameter types (8)
;   +32 parameter names: 8 x (ptr, length)
; Parameters and everything declared in the body are local: they get their own storage (labels end in
; @<id>) and go out of scope at the end of the def. A recursive call saves the storage of the running
; call in a save area and restores it afterwards, so every call starts with its own variables.

; in: RDI = name, RCX = length   out: RAX = record or 0   clobbers RDX, R8-R10
fn_find:                        ; a function of this file first, then the public classes of the other files
    mov  byte [ff_pass], 0
.pass:
    mov  r8d, [fn_count]
    lea  rdx, [fn_table]
.next:
    test r8d, r8d
    jz   .endpass
    cmp  [rdx + 8], rcx
    jne  .skip
    cmp  byte [ff_pass], 0
    jne  .other
    mov  al, [cur_file]
    cmp  al, [rdx + 160]
    jne  .skip
    jmp  .named
.other:
    cmp  byte [rdx + 30], 0
    je   .skip
    cmp  byte [rdx + 161], 0
    jne  .skip
.named:
    mov  r9, [rdx]
    xor  r10d, r10d
.cmp:
    mov  al, [r9 + r10]
    cmp  al, [rdi + r10]
    jne  .skip
    inc  r10
    cmp  r10, rcx
    jb   .cmp
    mov  rax, rdx
    ret
.skip:
    add  rdx, FN_SIZE
    dec  r8d
    jmp  .next
.endpass:
    cmp  byte [ff_pass], 0
    jne  .none
    mov  byte [ff_pass], 1
    jmp  .pass
.none:
    xor  eax, eax
    ret

; in: RDI = type word, RCX = its length   out: AL = 0 num, 1 str, 2 lstr
type_word:
    cmp  rcx, 3
    jne  .l4
    cmp  word [rdi], 'in'       ; int = num
    jne  .nu
    cmp  byte [rdi + 2], 't'
    jne  .bad
    xor  eax, eax
    ret
.nu:
    cmp  word [rdi], 'nu'
    jne  .s
    cmp  byte [rdi + 2], 'm'
    jne  .bad
    xor  eax, eax
    ret
.s:
    cmp  word [rdi], 'bi'       ; bin (a parameter or return value of this type is passed as a copy)
    jne  .s2
    cmp  byte [rdi + 2], 'n'
    jne  .bad
    mov  eax, 3
    ret
.s2:
    cmp  word [rdi], 'st'
    jne  .bad
    cmp  byte [rdi + 2], 'r'
    jne  .bad
    mov  eax, 1
    ret
.l4:
    cmp  rcx, 4
    jne  .bad
    cmp  dword [rdi], 'lstr'
    jne  .bad
    mov  eax, 2
    ret
.bad:
    mov  bx, ERR_BAD_VAR_TYPE
    jmp  error

; the parameters  ( type a, type b )  of a def or a class.  RSI at the '(' ; consumes up to and including ')'.
; A parameter with no type word (just a name) is a bin.
parse_param_list:
    inc  rsi
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ')'
    jne  .param
    inc  rsi
    ret
.param:
    call skip_blanks
    mov  [vd_start], rsi
    call read_ident
    test rcx, rcx
    jz   .syntax
    call skip_blanks            ; a lone name (followed by , or ) ) is a bin parameter
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ','
    je   .lone
    cmp  byte [rsi], ')'
    je   .lone
    call type_word
    jmp  .have_type
.lone:                          ; a type word with no name after it is not a parameter name
    cmp  rcx, 4
    jne  .l3
    cmp  dword [rdi], 'lstr'
    je   .syntax
    jmp  .untyped
.l3:
    cmp  rcx, 3
    jne  .untyped
    cmp  word [rdi], 'nu'
    je   .l3n
    cmp  word [rdi], 'in'
    je   .l3t
    cmp  word [rdi], 'st'
    je   .l3r
    cmp  word [rdi], 'bi'
    jne  .untyped
    cmp  byte [rdi + 2], 'n'
    je   .syntax
    jmp  .untyped
.l3n:
    cmp  byte [rdi + 2], 'm'
    je   .syntax
    jmp  .untyped
.l3t:
    cmp  byte [rdi + 2], 't'
    je   .syntax
    jmp  .untyped
.l3r:
    cmp  byte [rdi + 2], 'r'
    je   .syntax
.untyped:
    mov  rsi, [vd_start]
    mov  eax, 3
.have_type:
    mov  [pp_type], al
    mov  [vd_type], al
    cmp  al, 3
    jne  .tmap
    mov  byte [vd_type], 5
.tmap:
    call read_new_name
    mov  byte [vd_temp], 0
    mov  byte [vd_has_init], 0
    mov  byte [vd_init_kind], 0
    mov  qword [vd_value], 0
    mov  qword [vd_lit_len], 0
    mov  r8, [cur_fn]
    movzx ecx, byte [r8 + 20]
    cmp  ecx, MAX_PARAMS
    jae  .full
    mov  al, [pp_type]
    mov  [r8 + 22 + rcx], al
    mov  edx, ecx
    shl  edx, 4
    mov  rax, [vd_name]
    mov  [r8 + 32 + rdx], rax
    mov  rax, [vd_len]
    mov  [r8 + 40 + rdx], rax
    inc  byte [r8 + 20]
    call add_var
    call write_param_decl
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    mov  al, [rsi]
    inc  rsi
    cmp  al, ','
    je   .param
    cmp  al, ')'
    jne  .syntax
    ret
.full:
    mov  bx, ERR_TABLE_FULL
    jmp  error
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; def NAME (type a, type b):     RSI is just past "def"
parse_def_header:
    mov  byte [decl_pub], 0     ; a def is the file's own: only a function of this file can clash
    call read_new_name          ; checks the name against variables (vd_name / vd_len)
    mov  rdi, [vd_name]
    mov  rcx, [vd_len]
    cmp  rcx, 4                 ; call( ) is how classes are run: no function is called  call
    jne  .not_call
    cmp  dword [rdi], 'call'
    je   .redeclared
.not_call:
    mov  al, [decl_pub]
    call fn_clash
    cmp  eax, 2
    je   err_class_clash
    test eax, eax
    jnz  .redeclared
    mov  eax, [fn_count]
    cmp  eax, FN_MAX
    jae  .full
    imul eax, eax, FN_SIZE
    lea  r8, [fn_table]
    add  r8, rax
    mov  rax, [vd_name]
    mov  [r8], rax
    mov  rax, [vd_len]
    mov  [r8 + 8], rax
    mov  al, [cur_file]
    mov  [r8 + 160], al
    mov  al, [priv_flag]
    mov  [r8 + 161], al
    inc  dword [fn_count]
    inc  dword [fn_ids]
    mov  eax, [fn_ids]
    mov  [r8 + 16], eax
    mov  byte [r8 + 20], 0
    mov  byte [r8 + 21], 0xFF
    mov  [cur_fn], r8
    mov  [cur_fn_id], eax
    movzx eax, byte [r15]
    mov  [scope_cnt], al        ; the variables that exist now stay; the ones added from here on are local
    xor  ecx, ecx
    call find_var               ; (no match: RDX = end of the variable table)
    mov  [scope_lo], rdx
    call write_def_begin
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], '('
    jne  .syntax
    call parse_param_list
.after:                         ; optional return type:  def f (num n) num:
    call skip_blanks
    cmp  rsi, r12
    jae  .enter
    mov  al, [rsi]
    call is_ident_start
    test eax, eax
    jz   .enter
    call read_ident
    call type_word
    mov  r8, [cur_fn]
    mov  [r8 + 21], al
.enter:
    jmp  write_def_enter
.redeclared:
    mov  bx, ERR_REDECLARED
    jmp  error
.full:
    mov  bx, ERR_TABLE_FULL
    jmp  error
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; class NAME:   or   class NAME (a, b):   a block of code that only runs when it is called with  call(NAME)  or
; call(NAME, x, y).  Declared like a def, but its variables - the parameters too - are global: they stay after the class
; and keep their names (so two classes need different parameter names), a recursive call with arguments overwrites them.
; A parameter with no type word is a bin.  `ret value` gives a value back: call(NAME, x) can be used in an expression.
; The code of its body is skipped where the class is written.
parse_class_header:
    mov  byte [decl_pub], 1     ; a public class must not clash with the public classes of the other files
    cmp  byte [priv_flag], 0
    je   .pubdecl
    mov  byte [decl_pub], 0
.pubdecl:
    call read_new_name
    mov  rdi, [vd_name]
    mov  rcx, [vd_len]
    cmp  rcx, 4
    jne  .not_call
    cmp  dword [rdi], 'call'
    je   .redeclared
.not_call:
    mov  al, [decl_pub]
    call fn_clash
    cmp  eax, 2
    je   err_class_clash
    test eax, eax
    jnz  .redeclared
    mov  eax, [fn_count]
    cmp  eax, FN_MAX
    jae  .full
    imul eax, eax, FN_SIZE
    lea  r8, [fn_table]
    add  r8, rax
    mov  rax, [vd_name]
    mov  [r8], rax
    mov  rax, [vd_len]
    mov  [r8 + 8], rax
    mov  al, [cur_file]
    mov  [r8 + 160], al
    mov  al, [priv_flag]
    mov  [r8 + 161], al
    inc  dword [fn_count]
    inc  dword [fn_ids]
    mov  eax, [fn_ids]
    mov  [r8 + 16], eax
    mov  byte [r8 + 20], 0
    mov  byte [r8 + 21], 0xFF   ; the first ret decides what it gives back (nothing when there is none)
    mov  byte [r8 + 30], 1      ; a class
    mov  [cur_fn], r8
    mov  [cur_fn_id], eax
    mov  qword [scope_lo], 0
    mov  byte [cur_class], 1
    call write_def_begin
    call skip_blanks
    cmp  rsi, r12
    jae  .enter
    cmp  byte [rsi], '('
    jne  .enter
    call parse_param_list       ; class name (a, b):  the parameters are global variables
.enter:
    jmp  write_def_enter
.redeclared:
    mov  bx, ERR_REDECLARED
    jmp  error
.full:
    mov  bx, ERR_TABLE_FULL
    jmp  error

; call NAME( args ):  RSI is at NAME.  Reads the name and the '(' : [call_fn] = the class, RSI is where parse_call expects
; the arguments (or the ')').
parse_call_named:
    call read_ident
    test rcx, rcx
    jz   .syntax
    call fn_find
    test rax, rax
    jz   .unknown
    cmp  byte [rax + 30], 0
    je   .class_err
    mov  [call_fn], rax
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], '('
    jne  .syntax
    inc  rsi
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.unknown:
    mov  bx, ERR_UNKNOWN_VAR
    jmp  error
.class_err:
    mov  bx, ERR_CLASS_CALL
    jmp  error

; call( NAME, args ):  RSI is just past the '(' .  Reads the class name and the comma after it: [call_fn] = the class and
; RSI is where parse_call expects the arguments (or the ')').
parse_call_target:
    call skip_blanks
    call read_ident
    test rcx, rcx
    jz   .syntax
    call fn_find
    test rax, rax
    jz   .unknown
    cmp  byte [rax + 30], 0
    je   .class_err
    mov  [call_fn], rax
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ')'
    je   .ret
    cmp  byte [rsi], ','
    jne  .syntax
    inc  rsi
.ret:
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.unknown:
    mov  bx, ERR_UNKNOWN_VAR
    jmp  error
.class_err:
    mov  bx, ERR_CLASS_CALL
    jmp  error

; The first line of the file may be exactly  [mem-mode ADVANCED]  : then mem.get / set / clear / copy use real addresses of the
; running program and check nothing.  Without it they work in an arena of the program (mem.size bytes, 1 MiB by default).
; Resets the mem. state; out: RSI moved past the flag.  Anything else that starts with [mem-mode on that line is error 0x124.
mem_mode_scan:
    cmp  byte [mem_seen], 0     ; second call (after [interpret]): the state was reset already, and [mem-mode] may only appear once
    jne  .again
    mov  byte [mem_seen], 1
    mov  byte [mem_raw], 0
    mov  byte [mem_used], 0
    mov  byte [mem_sized], 0
    mov  dword [mem_size], 0x100000
    jmp  .first
.again:
    cmp  byte [mem_raw], 0
    jne  .no                    ; already on: a second one is caught as a mistake by the main loop
.first:
    lea  rax, [rsi + 9]
    cmp  rax, r12
    ja   .no
    cmp  dword [rsi], '[mem'
    jne  .no
    cmp  dword [rsi + 4], '-mod'
    jne  .no
    cmp  byte [rsi + 8], 'e'
    jne  .no
    lea  rax, [rsi + 19]
    cmp  rax, r12
    ja   .bad
    cmp  dword [rsi + 9], ' ADV'
    jne  .bad
    cmp  dword [rsi + 13], 'ANCE'
    jne  .bad
    cmp  word [rsi + 17], 'D]'
    jne  .bad
    add  rsi, 19
.rest:                          ; nothing but blanks (or a comment) may follow it on its line
    cmp  rsi, r12
    jae  .set
    mov  al, [rsi]
    cmp  al, ' '
    je   .skip
    cmp  al, 0x09
    je   .skip
    cmp  al, 0x0D
    je   .skip
    cmp  al, 0x0A
    je   .set
    cmp  al, '#'
    je   .set
    jmp  .bad
.skip:
    inc  rsi
    jmp  .rest
.set:
    mov  byte [mem_raw], 1
.no:
    ret
.bad:
    mov  bx, ERR_MEM_MODE
    jmp  error

;  The first line of the file may be exactly  [interpret]  : the script is only ever run, never compiled to a .nasm file.  It needs
;  --run on the command line (error 0x12B otherwise); without --run nothing is written.  Then [mem-mode ADVANCED] may follow on line 2.
;  In: RSI = start of the text.  Out: RSI = start of the next line when the flag was there.  Anything else that starts with [interp on
;  the first line is error 0x12A.  (Included .ns files do not go through here.)
interpret_scan:
    lea  rax, [rsi + 11]
    cmp  rax, r12
    ja   .no
    cmp  dword [rsi], '[int'
    jne  .no
    cmp  dword [rsi + 4], 'erpr'
    jne  .no
    cmp  word [rsi + 8], 'et'
    jne  .bad
    cmp  byte [rsi + 10], ']'
    jne  .bad
    mov  rdx, rsi               ; (the error for a missing --run points at line 1)
    add  rsi, 11
.rest:                          ; nothing but blanks (or a comment) may follow it on its line
    cmp  rsi, r12
    jae  .set
    mov  al, [rsi]
    cmp  al, ' '
    je   .skip
    cmp  al, 0x09
    je   .skip
    cmp  al, 0x0D
    je   .skip
    cmp  al, 0x0A
    je   .eol
    cmp  al, '#'
    je   .comment
    jmp  .bad
.skip:
    inc  rsi
    jmp  .rest
.comment:                       ; a # comment to the end of the line
    cmp  rsi, r12
    jae  .set
    cmp  byte [rsi], 0x0A
    je   .eol
    inc  rsi
    jmp  .comment
.eol:
    inc  rsi                    ; past the newline: line 2 is the next line
.set:
    cmp  byte [run_flag], 0
    jne  .no
    mov  rsi, rdx
    mov  bx, ERR_NEED_RUN       ; never compile an [interpret] script
    jmp  error
.no:
    ret
.bad:
    mov  bx, ERR_INTERPRET
    jmp  error

; Skips blank lines, # comments and ### block comments before the first statement.  In/out: RSI.
skip_blank_lines:
    cmp  rsi, r12
    jae  .r
    movzx eax, byte [rsi]
    cmp  al, ' '
    je   .next
    cmp  al, 0x09
    je   .next
    cmp  al, 0x0D
    je   .next
    cmp  al, 0x0A
    je   .next
    cmp  al, '#'
    jne  .r
    lea  rax, [rsi + 3]
    cmp  rax, r12
    ja   .line
    cmp  word [rsi], '##'
    jne  .line
    cmp  byte [rsi + 2], '#'
    jne  .line
    mov  rcx, rsi               ; ### ... ###: look for the closing one (not found: leave it to the main loop, it reports it)
    add  rcx, 3
.blk:
    lea  rax, [rcx + 3]
    cmp  rax, r12
    ja   .r
    cmp  word [rcx], '##'
    jne  .blk_next
    cmp  byte [rcx + 2], '#'
    je   .blk_end
.blk_next:
    inc  rcx
    jmp  .blk
.blk_end:
    lea  rsi, [rcx + 3]
    jmp  skip_blank_lines
.line:                          ; a # comment: to the end of the line
    cmp  rsi, r12
    jae  .r
    cmp  byte [rsi], 0x0A
    je   skip_blank_lines
    inc  rsi
    jmp  .line
.next:
    inc  rsi
    jmp  skip_blank_lines
.r: ret

; RAX = the record of a built-in function: remember that a mem. function is in use
note_builtin:
    cmp  dword [rax + 16], MEM_ID_BASE
    jb   .r
    mov  byte [mem_used], 1
.r: ret

; in: RDI = path as written, RCX = its length.  out: RAX = the full path at inc_top (NUL-terminated, nothing is reserved yet), RCX = length.
; A relative path is looked up next to the file that has the i\ line; on Linux the backslashes become slashes.
import_join:
    mov  r8, [inc_top]
    xor  r9d, r9d               ; length of the directory part
    movzx eax, byte [rdi]
    cmp  al, '/'
    je   .copy
    cmp  al, '\'
    je   .copy
    cmp  rcx, 2
    jb   .rel
    cmp  byte [rdi + 1], ':'
    je   .copy
.rel:
    movzx eax, byte [cur_file]
    shl  eax, 4
    lea  rdx, [inc_tab]
    mov  r10, [rdx + rax]
    mov  r11, [rdx + rax + 8]
    xor  eax, eax
.d: cmp  rax, r11
    jae  .dd
    mov  dl, [r10 + rax]
    inc  rax
    cmp  dl, '/'
    je   .sep
    cmp  dl, '\'
    jne  .d
.sep:
    mov  r9, rax
    jmp  .d
.dd:
    xor  eax, eax
.c1:
    cmp  rax, r9
    jae  .copy
    mov  dl, [r10 + rax]
    mov  [r8 + rax], dl
    inc  rax
    jmp  .c1
.copy:
    xor  eax, eax
.c2:
    cmp  rax, rcx
    jae  .end
    mov  dl, [rdi + rax]
%if HOST_TARGET == 1
    cmp  dl, '\'
    jne  .k
    mov  dl, '/'
.k:
%endif
    lea  r10, [r8 + r9]
    mov  [r10 + rax], dl
    inc  rax
    jmp  .c2
.end:
    add  rcx, r9
    mov  byte [r8 + rcx], 0
    mov  rax, r8
    ret

err_class_clash:
    mov  bx, ERR_CLASS_CLASH
    jmp  error

; in: RDI = name, RCX = length, AL = 1 when a public class is being declared
; out: EAX = 0 free, 1 a function of this file has the name, 2 a public class of another file has it (only asked for a public class)
fn_clash:
    mov  [fc_pub], al
    mov  r8d, [fn_count]
    lea  rdx, [fn_table]
.n: test r8d, r8d
    jz   .none
    cmp  [rdx + 8], rcx
    jne  .s
    mov  r9, [rdx]
    xor  r10d, r10d
.c: mov  al, [r9 + r10]
    cmp  al, [rdi + r10]
    jne  .s
    inc  r10
    cmp  r10, rcx
    jb   .c
    mov  al, [cur_file]
    cmp  al, [rdx + 160]
    je   .same
    cmp  byte [fc_pub], 0
    je   .s
    cmp  byte [rdx + 30], 0
    je   .s
    cmp  byte [rdx + 161], 0
    jne  .s
    mov  eax, 2
    ret
.same:
    mov  eax, 1
    ret
.s: add  rdx, FN_SIZE
    dec  r8d
    jmp  .n
.none:
    xor  eax, eax
    ret

; in: RDI = token, RCX = length   out: RAX = the record of that fs. function, or 0
fs_find:
    lea  rdx, [fs_table]
    mov  r8d, BI_COUNT
.n: cmp  [rdx + 8], rcx
    jne  .s
    mov  r9, [rdx]
    xor  r10d, r10d
.c: mov  al, [r9 + r10]
    cmp  al, [rdi + r10]
    jne  .s
    inc  r10
    cmp  r10, rcx
    jb   .c
    mov  rax, rdx
    ret
.s: add  rdx, FN_SIZE
    dec  r8d
    jnz  .n
    xor  eax, eax
    ret

; RSI is at a name. When it is a function followed by '(' : consume both, [call_fn] = the record, EAX = 1.
; Otherwise nothing is consumed and EAX = 0.
try_call:
    push rsi
    call read_ident
    test rcx, rcx
    jz   .no
    cmp  rcx, 4
    jb   .nofs
    cmp  dword [rdi], 'mem.'    ; mem.get( addr )
    je   .isbi
    cmp  word [rdi], 'fs'       ; fs.name( args ): a file system function that gives a value
    jne  .nofs
    cmp  byte [rdi + 2], '.'
    jne  .nofs
.isbi:
    call fs_find
    test rax, rax
    jz   .fs_unknown
    mov  [call_fn], rax
    call note_builtin
    call skip_blanks
    cmp  rsi, r12
    jae  .fs_np
    cmp  byte [rsi], '('
    jne  .fs_np
    inc  rsi
    add  rsp, 8
    mov  eax, 1
    ret
.fs_np:                         ; fs.exists path : no parentheses, the end of the statement (or the ':') closes the call
    mov  byte [call_np], 1
    add  rsp, 8
    mov  eax, 1
    ret
.fs_unknown:
    mov  bx, ERR_FS_UNKNOWN
    jmp  error
.fs_syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.nofs:
    cmp  rcx, 4                 ; call( NAME, args ): runs a class and gives its value
    jne  .not_call
    cmp  dword [rdi], 'call'
    jne  .not_call
    call skip_blanks
    cmp  rsi, r12
    jae  .no
    cmp  byte [rsi], '('
    jne  .call_nm
    inc  rsi
    call parse_call_target
    add  rsp, 8
    mov  eax, 1
    ret
.call_nm:                       ; call NAME( args )
    mov  al, [rsi]
    call is_ident_start
    test eax, eax
    jz   .no
    call parse_call_named
    add  rsp, 8
    mov  eax, 1
    ret
.not_call:
    call fn_find
    test rax, rax
    jz   .no
    mov  [call_fn], rax
    call skip_blanks
    cmp  rsi, r12
    jae  .no
    cmp  byte [rsi], '('
    jne  .no
    mov  r8, [call_fn]
    cmp  byte [r8 + 30], 0
    jne  .is_class
    inc  rsi
    add  rsp, 8
    mov  eax, 1
    ret
.is_class:
    mov  bx, ERR_CLASS_CALL
    jmp  error
.no:
    pop  rsi
    xor  eax, eax
    ret

; The arguments and the call itself.  in: [call_fn], RSI just past '(',  AL = 1 when the function may return
; nothing (a call used as a statement).  out: AL = type of the value (the generated code leaves it in RAX)
parse_call:
    push rbp
    movzx eax, al
    movzx edx, byte [call_np]   ; fs.name a, b: no parentheses, the statement end closes the call
    shl  edx, 8
    or   eax, edx
    mov  byte [call_np], 0
    push rax                    ; +104 allow (byte), +105 no parentheses
    push qword [call_fn]        ; +96  the function
    movzx eax, byte [ex_cur]
    push rax                    ; +88
    movzx eax, byte [ex_sb]
    push rax                    ; +80
    movzx eax, byte [ex_pure]
    push rax                    ; +72
    movzx eax, byte [ex_plus]
    push rax                    ; +64
    movzx eax, byte [ex_space]
    push rax                    ; +56
    movzx eax, byte [ex_noc]
    push rax                    ; +48
    movzx eax, byte [cond_op]
    push rax                    ; +40
    movzx eax, byte [cmp_ltype]
    push rax                    ; +32
    movzx eax, byte [cmp_tmp]
    movzx edx, byte [ex_binctx]
    shl  edx, 8
    or   eax, edx
    movzx edx, byte [ex_bin]
    shl  edx, 16
    or   eax, edx
    movzx edx, byte [ex_op]
    shl  edx, 24
    or   eax, edx
    push rax                    ; +24  (cmp_tmp, ex_binctx, ex_bin, ex_op)
    push qword [cmp_imm]        ; +16
    inc  dword [call_ctr]
    mov  eax, [call_ctr]
    push rax                    ; +8   call site number
    push 0                      ; +0   arguments so far
    mov  rbp, rsp
    mov  r8, [rbp + 96]
    mov  [w_fn], r8
    mov  eax, [rbp + 8]
    mov  [w_site], eax
    call write_call_begin       ; push rbx: the caller's left operand survives the call
    cmp  qword [rbp + 80], 0
    je   .nosb
    call write_sb_save          ; the text being built by the caller survives too
.nosb:
    mov  byte [ex_noc], 1
    call skip_blanks
    cmp  byte [rbp + 105], 0
    jne  .np_first
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ')'
    je   .close
    jmp  .arg
.np_first:
    call .at_end
    je   .close
.arg:
    mov  r8, [rbp + 96]         ; a bin parameter: 0x... in the argument is read as bits
    mov  rcx, [rbp]
    movzx edx, byte [r8 + 20]
    cmp  rcx, rdx
    jae  .nohint
    cmp  byte [r8 + 22 + rcx], 3
    jne  .nohint
    mov  byte [ex_hint], 1
.nohint:
    call parse_expr             ; the generated code leaves the value in RAX
    mov  [w_site], eax          ; (AL = its type; w_site is rewritten below)
    mov  r8, [rbp + 96]
    mov  rcx, [rbp]
    movzx edx, byte [r8 + 20]
    cmp  rcx, rdx
    jae  .argcount
    mov  eax, [w_site]
    cmp  al, [r8 + 22 + rcx]
    je   .type_ok
    cmp  byte [r8 + 22 + rcx], 2
    jne  .mismatch
    cmp  al, 1                  ; a str can be passed where an lstr is wanted
    jne  .mismatch
    call write_str_to_sb
    mov  eax, 2
    mov  rcx, [rbp]
.type_ok:
    mov  edx, [rbp + 8]
    mov  [w_site], edx
    movzx eax, al
    call write_arg_push         ; EAX = type, ECX = argument number
    inc  qword [rbp]
    call skip_blanks
    cmp  rsi, r12
    jae  .arg_eof
    mov  al, [rsi]
    cmp  al, ','
    je   .comma
    cmp  qword [rbp], 1         ; ':' (mem.clear a:b) and '=' (mem.set a = v) only follow the first argument
    jne  .chk_close
    mov  r8, [rbp + 96]
    movzx edx, byte [r8 + 31]
    cmp  al, ':'
    jne  .not_colon
    test dl, 1
    jz   .chk_close
    mov  byte [rbp + 106], 1    ; a ':' was used
    inc  rsi
    jmp  .arg
.not_colon:
    cmp  al, '='
    jne  .chk_close
    test dl, 8
    jz   .chk_close
    cmp  byte [rsi + 1], '='    ; '==' is a comparison, not a separator
    je   .chk_close
    inc  rsi
    jmp  .arg
.comma:
    cmp  qword [rbp], 1
    jne  .comma_ok
    mov  r8, [rbp + 96]
    test byte [r8 + 31], 2      ; mem.clear wants a ':'
    jnz  .syntax
.comma_ok:
    inc  rsi
    jmp  .arg
.chk_close:
    cmp  byte [rbp + 105], 0
    jne  .np_end
    cmp  al, ')'
    jne  .syntax
.close:
    mov  r8, [rbp + 96]
    movzx edx, byte [r8 + 20]
    cmp  [rbp], rdx
    jne  .try_opt
    test byte [r8 + 31], 4      ; mem.copy a:b, dst needs its ':' (a, b, dst would read like src, dst, length)
    jz   .count_ok
    cmp  byte [rbp + 106], 0
    je   .syntax
    jmp  .count_ok
.try_opt:
    test byte [r8 + 31], 4      ; mem.copy src, dst: the end of the range can be left out ...
    jz   .argcount
    dec  rdx
    cmp  [rbp], rdx
    jne  .argcount
    cmp  byte [rbp + 106], 0    ; ... but not after a ':'
    jne  .argcount
.count_ok:
    cmp  byte [rbp + 105], 0
    jne  .no_paren
    inc  rsi
.no_paren:
    mov  [w_fn], r8
    mov  eax, [rbp + 8]
    mov  [w_site], eax
    mov  rax, [rbp]
    mov  [w_nargs], eax
    call write_call_emit
    cmp  qword [rbp + 80], 0
    je   .nosb2
    call write_sb_restore
.nosb2:
    call write_call_end
    mov  r8, [rbp + 96]
    movzx r9d, byte [r8 + 21]   ; the type of the value
    cmp  r9d, 0xFE
    jae  .novalue
.restore:
    add  rsp, 16                ; counter, site
    pop  rdx
    mov  [cmp_imm], rdx
    pop  rdx
    mov  [cmp_tmp], dl
    shr  edx, 8
    mov  [ex_binctx], dl
    shr  edx, 8
    mov  [ex_bin], dl
    shr  edx, 8
    mov  [ex_op], dl
    pop  rdx
    mov  [cmp_ltype], dl
    pop  rdx
    mov  [cond_op], dl
    pop  rdx
    mov  [ex_noc], dl
    pop  rdx
    mov  [ex_space], dl
    pop  rdx
    mov  [ex_plus], dl
    pop  rdx
    mov  [ex_pure], dl
    pop  rdx
    mov  [ex_sb], dl
    pop  rdx
    mov  [ex_cur], dl
    add  rsp, 16                ; function, allow
    pop  rbp
    mov  eax, r9d
    ret
.novalue:
    cmp  byte [rbp + 104], 0    ; allowed as a statement
    jne  .restore_void
    cmp  r9d, 0xFF
    jne  .mismatch
    cmp  r8, [cur_fn]
    jne  .mismatch              ; a function that never returns a value
    mov  bx, ERR_RET_TYPE       ; its own recursive call before its first ret
    jmp  error
.restore_void:
    mov  r9d, 0xFE
    jmp  .restore
.arg_eof:                      ; the text ended after an argument
    cmp  byte [rbp + 105], 0
    jne  .close
    jmp  .syntax
.np_end:                        ; without parentheses the call ends where the statement ends
    call .at_end
    je   .close
    jmp  .syntax
.at_end:                        ; ZF = 1 at the end of the statement
    cmp  rsi, r12
    jae  .yes0
    mov  al, [rsi]
    cmp  al, 0x0A
    je   .yes
    cmp  al, 0x0D
    je   .yes
    cmp  al, ':'
    je   .yes
    cmp  al, '#'
.yes:
    ret
.yes0:
    cmp  eax, eax
    ret
.argcount:
    mov  bx, ERR_ARG_COUNT
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; ---- expressions: numbers and text --------------------------------------------------
;   expr := term { ( '+' | ',' | ', ' ) term }          evaluated from left to right
;   term := atom { ( '*' | '/' | '%' ) atom }     a number: * / % bind tighter than + and -  (/ goes through the FPU, cut toward zero;
;                                                  % is the remainder; dividing by 0 ends the program with 0x206)
;   atom := number | 'text' | variable | s.length | s[#] | list.x.length | list.x[#] | b[p] | b[lo:hi] | f(args) | call(class, args)
;   var x = expr  (no type word) takes the type of the value; int is another word for num
;   +   two numbers: their sum.  Two texts (str / lstr): joined.
;   ,   joins two texts, or a text and a number (the number becomes its decimal digits), with nothing between
;   ,_  the same with a space between: a comma that is followed by a space or tab
; Text is built in a runtime buffer (rt_sb); the result of a join is an lstr value (rax = its address).
; Types: 0 num, 1 str (rax = up to 8 characters), 2 lstr (rax = address of [length][bytes]).

; out: AL = type of the term; the generated code leaves its value in RAX
; term: atoms joined by  *  /  %  (numbers only; they bind tighter than + and -)
;   a / b  is done in the FPU (x87) and cut toward zero;  a % b  is the remainder (it takes the sign of a)
parse_term:
    call parse_atom
.loop:
    cmp  al, 3
    je   .bin
    test al, al
    jnz  .out
    call skip_blanks
    cmp  rsi, r12
    jae  .num_out
    mov  al, [rsi]
    cmp  al, '*'
    je   .op
    cmp  al, '/'
    je   .op
    cmp  al, '%'
    je   .op
.num_out:
    xor  eax, eax
.out:
    ret
.op:
    movzx eax, al
    inc  rsi
    push rax
    call write_push_rax
    call parse_atom
    pop  rcx
    test al, al
    jnz  .mismatch
    mov  al, cl
    call write_num_op
    xor  eax, eax
    jmp  .loop
.bin:                           ; bin << n   >> n   <<< n (rotate left)   >>> n (rotate right)
    call skip_blanks
    lea  rax, [rsi + 3]
    cmp  rax, r12
    ja   .bin_out
    mov  al, [rsi]
    cmp  al, '<'
    je   .chk
    cmp  al, '>'
    jne  .bin_out
.chk:
    cmp  [rsi + 1], al
    jne  .bin_out
    xor  edx, edx
    cmp  al, '>'
    jne  .k1
    mov  edx, 1
.k1:
    cmp  [rsi + 2], al
    jne  .two
    add  edx, 2
    add  rsi, 3
    jmp  .go
.two:
    add  rsi, 2
.go:
    push rdx
    call write_push_rax
    movzx eax, byte [ex_binctx]
    push rax
    mov  byte [ex_binctx], 0
    call parse_atom             ; the amount: a number
    pop  rcx
    mov  [ex_binctx], cl
    test al, al
    jnz  .mismatch
    pop  rax
    call write_shift_end
    mov  eax, 3
    jmp  .loop
.bin_out:
    mov  eax, 3
    ret
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

parse_atom:
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    mov  al, [rsi]
    cmp  al, "'"
    je   .str
    cmp  al, '"'
    je   .str
    cmp  al, '-'
    je   .num
    mov  cl, al
    sub  cl, '0'
    cmp  cl, 9
    jbe  .num
    call is_ident_start
    test eax, eax
    jz   .syntax
    cmp  byte [rsi], 'b'        ; b\n  =  bin(n)
    jne  .not_bs
    lea  rcx, [rsi + 2]
    cmp  rcx, r12
    jae  .not_bs
    cmp  byte [rsi + 1], '\'
    jne  .not_bs
    add  rsi, 2
    call parse_atom
    test al, al
    jnz  .mismatch
    call write_bin_from_num
    mov  eax, 3
    ret
.not_bs:
    call try_builtin            ; bin( ... )  num( ... )
    test eax, eax
    jz   .not_builtin
    jmp  parse_builtin
.not_builtin:
    call try_call
    test eax, eax
    jz   .plain_term
    xor  eax, eax               ; a call that returns nothing is no value here
    jmp  parse_call
.plain_term:
    call parse_value_expr
    mov  [cmp_tmp], al
    call write_expr
    mov  al, [cmp_tmp]
    ret
.num:
    mov  dl, [ex_binctx]
    call bin_prefix
    test eax, eax
    jz   .num_plain
    call parse_bin_lit
    call write_lit_bin
    mov  eax, 3
    ret
.num_plain:
    call parse_number
    mov  [cmp_imm], rax
    call write_mov_rax_imm
    xor  eax, eax
    ret
.str:
    call parse_string_lit
    cmp  qword [vd_lit_len], 8
    ja   .long
    call pack_str_lit
    mov  [cmp_imm], rax
    call write_mov_rax_imm
    mov  eax, 1
    ret
.long:                          ; more than 8 characters: a constant lstr in the output
    call write_lit_lstr
    mov  eax, 2
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; ---- bin: bit strings ---------------------------------------------------------------------
;   var bin x = 0b1010      0x3F (4 bits per digit)      bin(n) (the 64 bits of a num)      num(b) (the lowest 64 bits)
;   x = a and b    a or b    a xor b      a not and b = nand,  a not or b = nor,  a not xor b = xnor,   not a = every bit flipped
;   x.length = number of bits
;   x[p] = the bit at position p COUNTED FROM THE LEFT (0 = the first / most significant bit) as a num
;   x[lo:hi] = a slice (a bin), positions from the left, both ends included.  p, lo, hi are number expressions.
;   x << n  >> n  (shifts, zeros come in; the length stays)    x <<< n  >>> n  (rotates)      n is a number or a variable
;   a add b = addition that wraps at the longer length (also  not add)     a , b = the bits of a followed by the bits of b
;   a , 0   a , 1  add one bit;  b\n = bin(n) (64 bits).   Inside call arguments a ',' separates the arguments: join first.
;   Shifts bind tighter than and / or / xor / add; everything else runs left to right.  Slices, shifts and ',' use
;   rt_btmp / rt_bacc: do not put a call or a nested bin chain in the middle of a chain.
;   == and != compare two bins (the shorter one is padded with zeros on the left); a bin joins text as 0b...
; A bin is stored as [length in bits][bits packed into bytes, bit 0 = lowest bit of byte 0] and holds up to
; BIN_BITS bits.  A shorter operand is padded with zeros on the left (like numbers), the result is as long as
; the longer operand.  Operations are done left to right in the accumulator rt_bacc.

; EAX = 1 when RSI is at  0b  (always) or  0x  (when DL = 1: the text is read as bits)
bin_prefix:
    lea  rax, [rsi + 3]
    cmp  rax, r12
    ja   .no
    cmp  byte [rsi], '0'
    jne  .no
    mov  al, [rsi + 1]
    or   al, 0x20
    cmp  al, 'b'
    je   .yes
    cmp  al, 'x'
    jne  .no
    test dl, dl
    jz   .no
.yes:
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; in: AL = character, R9D = bits per digit (1: binary, 4: hex)   out: EAX = digit value or -1
bin_digit:
    movzx eax, al
    cmp  eax, '0'
    jb   .no
    cmp  r9d, 1
    jne  .hex
    cmp  eax, '1'
    ja   .no
    sub  eax, '0'
    ret
.hex:
    cmp  eax, '9'
    jbe  .dec
    or   eax, 0x20
    cmp  eax, 'a'
    jb   .no
    cmp  eax, 'f'
    ja   .no
    sub  eax, 'a' - 10
    ret
.dec:
    sub  eax, '0'
    ret
.no:
    mov  eax, -1
    ret

; RSI at 0b... or 0x...   -> bin_bits / bin_buf, RSI past the literal
parse_bin_lit:
    lea  rdi, [bin_buf]
    mov  ecx, (BIN_BYTES + 8) / 8
    xor  eax, eax
    rep  stosq
    mov  al, [rsi + 1]
    or   al, 0x20
    mov  r9d, 1
    cmp  al, 'x'
    jne  .go
    mov  r9d, 4
.go:
    add  rsi, 2
    mov  r8, rsi                ; first digit
    xor  r10d, r10d             ; number of digits
.cnt:
    cmp  rsi, r12
    jae  .counted
    mov  al, [rsi]
    call bin_digit
    cmp  eax, -1
    je   .counted
    inc  r10
    inc  rsi
    jmp  .cnt
.counted:
    test r10, r10
    jz   .bad
    cmp  rsi, r12
    jae  .sized
    movzx eax, byte [rsi]
    call ident_char             ; a letter or digit right after the last digit: not a valid literal
    test eax, eax
    jnz  .bad
.sized:
    mov  rax, r10
    imul rax, r9
    cmp  rax, BIN_BITS
    ja   .big
    mov  [bin_bits], rax
    lea  rbx, [bin_buf]
    xor  r11d, r11d             ; digit number, from the left
.fill:
    cmp  r11, r10
    jae  .done
    mov  al, [r8 + r11]
    call bin_digit
    mov  edx, eax
    mov  rax, r10
    dec  rax
    sub  rax, r11
    imul rax, r9                ; number of the lowest bit of this digit
    xor  ecx, ecx
.bit:
    cmp  ecx, r9d
    jae  .nextd
    bt   edx, ecx
    jnc  .skip
    lea  rdi, [rax + rcx]
    bts  [rbx], rdi
.skip:
    inc  ecx
    jmp  .bit
.nextd:
    inc  r11
    jmp  .fill
.done:
    ret
.bad:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.big:
    mov  bx, ERR_BIN_TOO_BIG
    jmp  error

; EAX = 1 (RSI moved past "not") when the text is  not  followed by a space or tab
at_not:
    lea  rax, [rsi + 4]
    cmp  rax, r12
    jae  .no
    cmp  word [rsi], 'no'
    jne  .no
    cmp  byte [rsi + 2], 't'
    jne  .no
    mov  al, [rsi + 3]
    cmp  al, ' '
    je   .yes
    cmp  al, 0x09
    jne  .no
.yes:
    add  rsi, 3
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; at  and / or / xor  (optionally with not in front): consumes it.  out: EAX = 0 and, 1 or, 2 xor, +4 when inverted;
; -1 (nothing consumed) when something else is there
match_bin_op:
    push rsi
    call read_ident
    xor  r8d, r8d
    cmp  rcx, 3
    jne  .word
    cmp  word [rdi], 'no'
    jne  .word
    cmp  byte [rdi + 2], 't'
    jne  .word
    mov  r8d, 4
    call skip_blanks
    call read_ident
.word:
    cmp  rcx, 3
    jne  .or
    cmp  word [rdi], 'an'
    jne  .xor
    cmp  byte [rdi + 2], 'd'
    jne  .none
    xor  eax, eax
    jmp  .got
.xor:
    cmp  word [rdi], 'ad'       ; add (wraps at the length of the longer operand)
    jne  .xor2
    cmp  byte [rdi + 2], 'd'
    jne  .none
    mov  eax, 3
    jmp  .got
.xor2:
    cmp  word [rdi], 'xo'
    jne  .none
    cmp  byte [rdi + 2], 'r'
    jne  .none
    mov  eax, 2
    jmp  .got
.or:
    cmp  rcx, 2
    jne  .none
    cmp  word [rdi], 'or'
    jne  .none
    mov  eax, 1
.got:
    or   eax, r8d
    add  rsp, 8
    ret
.none:
    pop  rsi
    mov  eax, -1
    ret

; RSI at a name:  bin(  or  num(   ->  EAX = 1 / 2, name and '(' consumed;  otherwise EAX = 0, nothing consumed
try_builtin:
    push rsi
    call read_ident
    cmp  rcx, 3
    jne  .no
    mov  eax, 1
    cmp  word [rdi], 'bi'
    jne  .num
    cmp  byte [rdi + 2], 'n'
    je   .paren
    jmp  .no
.num:
    mov  eax, 2
    cmp  word [rdi], 'nu'
    jne  .no
    cmp  byte [rdi + 2], 'm'
    jne  .no
.paren:
    mov  r8d, eax
    call skip_blanks
    cmp  rsi, r12
    jae  .no
    cmp  byte [rsi], '('
    jne  .no
    inc  rsi
    add  rsp, 8
    mov  eax, r8d
    ret
.no:
    pop  rsi
    xor  eax, eax
    ret

; bin(n) / num(b)  after the '(' .  out: AL = type of the value (3 / 0), code that leaves it in RAX
parse_builtin:
    push rax                    ; kind
    movzx eax, byte [ex_cur]
    push rax
    movzx eax, byte [ex_sb]
    push rax
    movzx eax, byte [ex_pure]
    push rax
    movzx eax, byte [ex_plus]
    push rax
    movzx eax, byte [ex_space]
    push rax
    movzx eax, byte [ex_noc]
    push rax
    movzx eax, byte [ex_binctx]
    push rax
    movzx eax, byte [ex_bin]
    push rax
    movzx eax, byte [ex_op]
    push rax
    mov  byte [ex_noc], 1
    cmp  qword [rsp + 72], 2
    jne  .arg
    mov  byte [ex_hint], 1      ; num( 0xFF ): the hex literal is bits
.arg:
    call parse_expr
    mov  rdx, [rsp + 72]
    cmp  edx, 2
    je   .want_bin
    test al, al                 ; bin( needs a number
    jnz  .mismatch
    jmp  .close
.want_bin:
    cmp  al, 3
    jne  .mismatch
.close:
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], ')'
    jne  .syntax
    inc  rsi
    cmp  qword [rsp + 72], 2
    je   .to_num
    call write_bin_from_num
    jmp  .restore
.to_num:
    call write_bin_to_num
.restore:
    pop  rdx
    mov  [ex_op], dl
    pop  rdx
    mov  [ex_bin], dl
    pop  rdx
    mov  [ex_binctx], dl
    pop  rdx
    mov  [ex_noc], dl
    pop  rdx
    mov  [ex_space], dl
    pop  rdx
    mov  [ex_plus], dl
    pop  rdx
    mov  [ex_pure], dl
    pop  rdx
    mov  [ex_sb], dl
    pop  rdx
    mov  [ex_cur], dl
    pop  rax
    cmp  eax, 2
    je   .r_num
    mov  eax, 3
    ret
.r_num:
    xor  eax, eax
    ret
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

; out: AL = type; code that leaves the value in RAX (see above)
parse_expr:
    mov  al, [ex_hint]
    mov  [ex_binctx], al
    mov  byte [ex_hint], 0
    mov  byte [ex_bin], 0
    call skip_blanks
    call at_bool                ; bool a < b is the whole value (a num: 1 or 0)
    test eax, eax
    jz   .no_bool
    call parse_bool
    xor  eax, eax
    ret
.no_bool:
    call at_not                 ; not b   (a bin with every bit flipped)
    test eax, eax
    jz   .first
    mov  byte [ex_binctx], 1
    call parse_term
    cmp  al, 3
    jne  .mismatch
    call write_bin_load
    call write_bin_not
    mov  byte [ex_bin], 1
    call write_bin_result
    mov  byte [ex_cur], 3
    mov  byte [ex_sb], 0
    mov  byte [ex_pure], 0
    jmp  .loop
.first:
    call parse_term
    mov  [ex_cur], al
    mov  byte [ex_sb], 0
    mov  byte [ex_pure], 0
.loop:
    call skip_blanks
    cmp  rsi, r12
    jae  .done
    cmp  byte [ex_cur], 3       ; a bin: and / or / xor  (with  not  in front of the word: nand / nor / xnor)
    jne  .nobin
    cmp  byte [ex_sb], 0
    jne  .nobin
    call match_bin_op
    cmp  eax, -1
    je   .nobin
    mov  [ex_op], al
    mov  byte [ex_binctx], 1
    cmp  byte [ex_bin], 0
    jne  .have_acc
    call write_bin_load         ; the first term goes into the accumulator
    mov  byte [ex_bin], 1
.have_acc:
    movzx eax, byte [ex_op]
    push rax
    call parse_term
    pop  rdx
    mov  [ex_op], dl
    cmp  al, 3
    jne  .mismatch
    call write_bin_op
    call write_bin_result
    jmp  .loop
.nobin:
    mov  al, [rsi]
    mov  byte [ex_space], 0
    cmp  al, '-'
    jne  .not_minus
    cmp  byte [ex_sb], 0        ; number - term
    jne  .done
    cmp  byte [ex_cur], 0
    jne  .done
    inc  rsi
    call write_push_rax
    call parse_term
    test al, al
    jnz  .mismatch
    mov  al, '-'
    call write_num_op
    jmp  .loop
.not_minus:
    cmp  al, '+'
    je   .plus
    cmp  al, ','
    jne  .done
    cmp  byte [ex_noc], 0
    jne  .done                  ; inside call arguments: the comma separates arguments
    mov  byte [ex_plus], 0
    inc  rsi
    cmp  rsi, r12
    jae  .op
    mov  al, [rsi]
    cmp  al, ' '
    je   .sp
    cmp  al, 0x09
    jne  .op
.sp:
    mov  byte [ex_space], 1
    jmp  .op
.plus:
    mov  byte [ex_plus], 1
    inc  rsi
.op:
    cmp  byte [ex_sb], 0
    jne  .append
    cmp  byte [ex_cur], 3
    jne  .op_nb
    cmp  byte [ex_plus], 0
    je   .bin_comma             ; bin , bin  joins the bits (bin , text  is still a text join)
.op_nb:
    cmp  byte [ex_cur], 0
    jne  .not_num_start
    cmp  byte [ex_plus], 0
    je   .start_num
    call write_push_rax         ; number + term
    call parse_term
    test al, al
    jnz  .mismatch
    mov  al, '+'
    call write_num_op
    jmp  .loop
.not_num_start:
    cmp  byte [ex_plus], 0      ; '+' does not join a bin
    je   .start_text
    cmp  byte [ex_cur], 3
    je   .mismatch
    jmp  .start_text
.start_num:                     ; number , term  ->  text
    mov  byte [ex_pure], 1
.start_text:
    call write_sb_start         ; the builder now holds the value so far
    mov  byte [ex_sb], 1
.append:
    cmp  byte [ex_space], 0
    je   .nospace
    call write_sb_space
.nospace:
    call parse_term
    cmp  byte [ex_plus], 0
    je   .chk_pure
    test al, al
    jz   .mismatch              ; '+' needs text on both sides
    cmp  al, 3
    je   .mismatch
.chk_pure:
    cmp  byte [ex_pure], 0
    je   .do_app
    mov  byte [ex_pure], 0
    test al, al
    jz   .mismatch              ; two numbers can't be joined with ','
.do_app:
    call write_sb_append        ; AL = type of the term
    jmp  .loop
.bin_comma:
    call write_push_rax         ; the left bin waits on the stack
    mov  byte [ex_binctx], 1
    call at_bit_lit             ; a lone 0 or 1 is a single bit
    test eax, eax
    jnz  .bc_cat
    call parse_term
    cmp  al, 3
    je   .bc_cat
    mov  [bc_ty], al            ; not a bin: a text join after all
    call write_pop_swap
    call write_sb_start
    mov  byte [ex_sb], 1
    cmp  byte [ex_space], 0
    je   .bc_ns
    call write_sb_space
.bc_ns:
    call write_mov_rax_rbx
    mov  al, [bc_ty]
    jmp  .do_app
.bc_cat:
    call write_bin_cat
    mov  byte [ex_bin], 1
    jmp  .loop
.done:
    cmp  byte [ex_sb], 0
    je   .plain
    call write_sb_result
    mov  eax, 2
    ret
.plain:
    movzx eax, byte [ex_cur]
    ret
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; EAX = 1 (and RSI moved past the word) when the text at RSI is  bool  followed by a space or tab
at_bool:
    lea  rax, [rsi + 5]
    cmp  rax, r12
    jae  .no
    cmp  dword [rsi], 'bool'
    jne  .no
    mov  al, [rsi + 4]
    cmp  al, ' '
    je   .yes
    cmp  al, 0x09
    jne  .no
.yes:
    add  rsi, 4
    mov  eax, 1
    ret
.no:
    xor  eax, eax
    ret

; bool A op B   /   bool A  (a number on its own: true when not 0)      RSI is just past "bool"
; The generated code leaves 1 or 0 in RAX. Same operands and operators as an if condition.
parse_bool:
    mov  byte [cmp_ltype], 0xFF
    call parse_cmp_operand
    mov  [cmp_ltype], al
    call write_mov_rbx_rax
    call skip_blanks
    cmp  rsi, r12
    jae  .truthy
    mov  al, [rsi]
    cmp  al, 0x0A
    je   .truthy
    cmp  al, 0x0D
    je   .truthy
    cmp  al, '#'
    je   .truthy
    cmp  byte [ex_noc], 0
    je   .cmp_op
    cmp  al, ','
    je   .truthy
    cmp  al, ')'
    je   .truthy
.cmp_op:
    call parse_cmp_op
    call parse_cmp_operand
    cmp  al, [cmp_ltype]
    jne  .mismatch
    cmp  al, 1                  ; strings and bins: only == and !=
    je   .eqonly
    cmp  al, 3
    jne  .emit
.eqonly:
    cmp  byte [cond_op], 2
    ja   .bad_cmp
    cmp  al, 3
    jne  .emit
    call write_bin_eq           ; the comparison is made on 1 / 0
.emit:
    jmp  write_setcc
.truthy:
    cmp  byte [cmp_ltype], 0
    jne  .mismatch
    mov  byte [cond_op], 2
    mov  qword [cmp_imm], 0
    call write_mov_rax_imm
    jmp  write_setcc
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error
.bad_cmp:
    mov  bx, ERR_BAD_COMPARE
    jmp  error

; x = expr / x += expr / x -= expr   ([as_name], [as_len], [as_kind]; RSI is just past the operator)
parse_assign:
    mov  rdi, [as_name]
    mov  rcx, [as_len]
    call find_var
    movzx eax, byte [rax + 1]
    and  eax, VAR_TYPE_MASK
    cmp  eax, 5
    je   .bin_target
    cmp  eax, 2
    ja   .mismatch              ; lists can't be assigned
.bin_target:
    mov  [st_type], al
    cmp  al, 5
    jne  .nohint
    mov  byte [ex_hint], 1
.nohint:
    mov  rax, [as_name]
    mov  [st_name], rax
    mov  rax, [as_len]
    mov  [st_len], rax
    call parse_expr
    mov  [ex_type], al
    call expect_end
    movzx eax, byte [ex_type]
    cmp  byte [st_type], 5
    jne  .not_bin_var
    cmp  eax, 3                 ; a bin takes a bin (and only = : no += / -=)
    jne  .mismatch
    cmp  byte [as_kind], 0
    jne  .mismatch
    jmp  write_assign
.not_bin_var:
    cmp  byte [st_type], 0
    jne  .text_var
    test eax, eax               ; a num variable takes a number
    jnz  .mismatch
    jmp  write_assign
.text_var:
    cmp  byte [as_kind], 2
    je   .mismatch              ; -= is for numbers
    test eax, eax
    jz   .mismatch              ; str / lstr take text
    cmp  eax, 3
    je   .mismatch
    jmp  write_assign
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error

; ---- conditions -------------------------------------------------------------------
; if / elif / while / until take ONE comparison:   operand  ==  !=  <  >  <=  >=  operand   or just  operand
; (a number on its own means "not zero"). An operand is a number, a 'string', a variable, or
; s.length  s[#]  list.x.length  list.x[#].  Numbers compare signed; strings only with == and !=;
; lstr values and lists can't be compared. Combine several conditions with bool, not and / or.
; The generated code jumps to the next branch when the condition is FALSE.

; in: [cb_chain] / [cb_k] = label to jump to when the condition fails; RSI after the keyword
parse_condition:
    mov  byte [cond_not], 0
    call skip_blanks
    lea  rax, [rsi + 4]         ; "not" and a blank: the condition is turned around
    cmp  rax, r12
    jae  .nn
    cmp  word [rsi], 'no'
    jne  .nn
    cmp  byte [rsi + 2], 't'
    jne  .nn
    mov  al, [rsi + 3]
    cmp  al, ' '
    je   .nn_yes
    cmp  al, 0x09
    jne  .nn
.nn_yes:
    add  rsi, 3
    mov  byte [cond_not], 1
.nn:
    mov  byte [cmp_ltype], 0xFF
    call parse_cmp_operand      ; AL = type, the value is left in RAX by the generated code
    mov  [cmp_ltype], al
    call write_mov_rbx_rax      ; keep the left value in RBX while the right one is computed
    call skip_blanks
    cmp  rsi, r12
    jae  .no_colon
    mov  al, [rsi]
    cmp  al, ':'
    je   .truthy
    cmp  al, 0x0A               ; "if x" and the line ends: the colon is what is missing
    je   .no_colon
    cmp  al, 0x0D
    je   .no_colon
    cmp  al, '#'
    je   .no_colon
    call parse_cmp_op
    call parse_cmp_operand
    cmp  al, [cmp_ltype]
    jne  .mismatch
    cmp  al, 1                  ; strings and bins: only == and !=
    je   .eqonly
    cmp  al, 3
    jne  .emit
.eqonly:
    cmp  byte [cond_op], 2
    ja   .bad_cmp
    cmp  al, 3
    jne  .emit
    call write_bin_eq           ; the comparison is made on 1 / 0
.emit:
    call cond_flip
    jmp  write_cmp_jump
.truthy:                        ; "if x:" is "if x != 0:"
    cmp  byte [cmp_ltype], 0
    jne  .mismatch
    mov  byte [cond_op], 2
    mov  qword [cmp_imm], 0
    call write_mov_rax_imm
    call cond_flip
    jmp  write_cmp_jump
.no_colon:
    mov  bx, ERR_EXPECT_COLON
    jmp  error
.mismatch:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error
.bad_cmp:
    mov  bx, ERR_BAD_COMPARE
    jmp  error

; not: == <-> !=, < <-> >=, > <-> <=
cond_flip:
    cmp  byte [cond_not], 0
    je   .r
    movzx eax, byte [cond_op]
    lea  rdx, [cond_inv]
    mov  al, [rdx + rax]
    mov  [cond_op], al
.r: ret
cond_inv: db 0, 2, 1, 6, 5, 4, 3

; One operand; the generated code leaves its value in RAX.  out: AL = type (0 num, 1 str)
parse_cmp_operand:
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    mov  al, [rsi]
    cmp  al, "'"
    je   .str
    cmp  al, '"'
    je   .str
    cmp  al, '-'
    je   .num
    mov  cl, al
    sub  cl, '0'
    cmp  cl, 9
    jbe  .num
    call is_ident_start
    test eax, eax
    jz   .syntax
    call try_builtin            ; bin( ) / num( ) as an operand
    test eax, eax
    jz   .not_bi
    call parse_builtin
    ret
.not_bi:
    call try_call
    test eax, eax
    jz   .plain_opd
    xor  eax, eax
    call parse_call
    cmp  al, 2
    je   .lstr_cmp
    ret
.plain_opd:
    call parse_value_expr       ; variable, s.length, s[#], list.x.length, list.x[#]
    mov  [cmp_tmp], al
    cmp  al, 2
    je   .lstr_cmp              ; an lstr can't be compared
    call write_expr
    mov  al, [cmp_tmp]
    ret
.lstr_cmp:
    mov  bx, ERR_TYPE_MISMATCH
    jmp  error
.num:
    xor  edx, edx
    cmp  byte [cmp_ltype], 3    ; the right side of a bin comparison: 0x... is bits
    sete dl
    call bin_prefix
    test eax, eax
    jz   .num_plain
    call parse_bin_lit
    call write_lit_bin
    mov  eax, 3
    ret
.num_plain:
    call parse_number
    mov  [cmp_imm], rax
    call write_mov_rax_imm
    xor  eax, eax
    ret
.str:
    call parse_string_lit
    call pack_str_lit
    mov  [cmp_imm], rax
    call write_mov_rax_imm
    mov  eax, 1
    ret
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error

parse_cmp_op:                   ; -> cond_op
    call skip_blanks
    cmp  rsi, r12
    jae  .syntax
    movzx eax, byte [rsi]
    inc  rsi
    cmp  al, '='
    je   .eq
    cmp  al, '!'
    je   .ne
    cmp  al, '<'
    je   .lt
    cmp  al, '>'
    je   .gt
.syntax:
    mov  bx, ERR_INVALID_VAR_SYNTAX
    jmp  error
.eq:
    mov  byte [cond_op], 1
    jmp  .need_eq
.ne:
    mov  byte [cond_op], 2
.need_eq:                       ; "==" and "!=": the second character has to be '='
    cmp  rsi, r12
    jae  .syntax
    cmp  byte [rsi], '='
    jne  .syntax
    inc  rsi
    ret
.lt:                            ; "<<" is "less than" too (and "<" still works)
    mov  byte [cond_op], 3
    mov  cl, 5
    cmp  rsi, r12
    jae  .maybe_eq
    cmp  byte [rsi], '<'
    jne  .maybe_eq
    inc  rsi
    jmp  .maybe_eq
.gt:                            ; ">>" is "greater than"
    mov  byte [cond_op], 4
    mov  cl, 6
    cmp  rsi, r12
    jae  .maybe_eq
    cmp  byte [rsi], '>'
    jne  .maybe_eq
    inc  rsi
.maybe_eq:                      ; "<=" / ">="
    cmp  rsi, r12
    jae  .done
    cmp  byte [rsi], '='
    jne  .done
    inc  rsi
    mov  [cond_op], cl
.done:
    ret

; the rest of an if / elif / else line: ':' and then nothing (a comment is fine)
expect_colon_end:
    call skip_blanks
    cmp  rsi, r12
    jae  .no
    cmp  byte [rsi], ':'
    jne  .no
    inc  rsi
    jmp  expect_end
.no:
    mov  bx, ERR_EXPECT_COLON
    jmp  error

; Removes every temporary variable (type bit 7) from the table and compacts the
; survivors downward, so sticky variables keep their order and values.
; in: R15 = var_table   clobbers RAX, RCX, RDX, R8-R11 (NOT rsi/rdi, compile uses them)
purge_tvars:
    movzx r8d, byte [r15]       ; records left to scan
    lea  rdx, [r15 + 1]         ; read cursor
    mov  r9, rdx                ; write cursor
.next:
    test r8d, r8d
    jz   .done
    movzx ecx, byte [rdx]       ; name length
    add  ecx, 2                 ; + len/type bytes
    movzx r10d, byte [rdx + 1]  ; type byte (keeps the temp flag)
    mov  r11d, r10d
    and  r11d, VAR_TYPE_MASK
    lea  rax, [rdx + rcx]       ; -> value
    add  rcx, 8                 ; every value starts with 8 bytes
    cmp  r11d, 2
    jne  .sized
    mov  r11, [rax]             ; lstring: big-endian payload length
    bswap r11
    add  rcx, r11
.sized:                         ; rcx = whole record size
    test r10b, VAR_TEMP
    jnz  .drop
    cmp  r9, rdx
    je   .advance               ; nothing dropped yet, already in place
    xor  eax, eax
.copy:                          ; forward copy is safe: dest is always below source
    mov  r11b, [rdx + rax]
    mov  [r9 + rax], r11b
    inc  rax
    cmp  rax, rcx
    jb   .copy
.advance:
    add  r9, rcx
    add  rdx, rcx
    dec  r8d
    jmp  .next
.drop:
    add  rdx, rcx
    dec  byte [r15]             ; one fewer variable
    dec  r8d
    jmp  .next
.done:
    ret

; Hands the finished statement to the writer. Not called yet (TODO: call it when
; a statement ends). Fixed vs. the old inline version: it is a real routine now
; (ends in `ret`; the old block fell off the end into whatever came next), the
; 15 pushes + 32 shadow bytes keep rsp aligned for the call, and the undefined
; labels are gone.
write_current_func:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    sub  rsp, 32
    cmp  r14d, FN_VAR
    je   .var
    cmp  r14d, FN_TVAR          ; same record format; the writer sets VAR_TEMP on the type byte
    je   .var
    call write_func
    jmp  .restore
.var:
    call write_var
.restore:
    add  rsp, 32
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  r11
    pop  r10
    pop  r9
    pop  r8
    pop  rbp
    pop  rdi
    pop  rsi
    pop  rdx
    pop  rcx
    pop  rbx
    pop  rax
    ret

section .text
; Was `section .data / nlang_writer db '...' / %include nlang_writer`, which is
; invalid (%include needs a quoted path and must be at file level).
%include "nlang_writer.nasm"
%include "nlang_flags.nasm"
%include "nlang_opt.nasm"
%include "nlang_gen.nasm"
