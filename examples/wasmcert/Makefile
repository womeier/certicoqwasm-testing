all: add_i32.wasm Makefile.coq
	make -f Makefile.coq all

add_i32.wasm: add_i32.wat
	wasm-tools parse $< -o $@

clean: Makefile.coq
	make -f Makefile.coq cleanall
	@rm -f Makefile.coq Makefile.coq.conf

install: Makefile.coq
	make -f Makefile.coq install

Makefile.coq: _CoqProject
	rocq makefile -f _CoqProject -o Makefile.coq

.PHONY: all clean
