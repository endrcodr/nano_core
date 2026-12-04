--- nlang_main.pre_flags	2026-11-30 16:16:17.404698554 -0500
+++ nlang_main.nasm	2026-11-30 16:16:17.422092772 -0500
@@ -69,6 +69,7 @@
 ; `section` directives and would otherwise be executed as code.
 %include "nlang_opener.nasm"
 %include "nlang_compiler.nasm"
+%include "nlang_flags.nasm"
 %include "nlang_asm.nasm"
 
 section .bss
@@ -97,6 +98,22 @@
     call main_opener            ; eax = 0 ok, 1 failure
     test eax, eax
     jnz  .cannot_read           ; don't compile if the file couldn't be read
+    cmp  byte [flags_flag], 0
+    je   .nflags
+    call p1_run                 ; --flags: the new front end only, then the dump
+    test eax, eax
+    jnz  .flags_no
+    call fl_dump
+    xor  eax, eax
+    jmp  .exit
+.flags_no:
+    mov  ecx, 2
+    lea  rdx, [fl_s_msg_unsup]
+    mov  r8d, fl_s_msg_unsup_len
+    call os_write_std
+    mov  eax, 3
+    jmp  .exit
+.nflags:
     call compile                ; eax = 0 ok (errors exit through `error`)
 .exit:
     mov  ecx, eax               ; exit code
