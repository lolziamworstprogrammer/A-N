# make                         -> native build, loads EvalFile from the working directory
# make EMBED=1                  -> embed the Stockfish 16.1 Big NNUE
# make FATHOM=1                 -> Syzygy support
# make pgo                      -> native GCC Profile-Guided Optimization build
# make android-pgo               -> ARM64 Android/Termux Clang PGO build -> libaxiom.so

CXX      ?= g++
CC       ?= gcc
.DEFAULT_GOAL := all
ARCH     ?= -march=native
CXXFLAGS ?= -O3 -std=c++17 -pthread -DNDEBUG -flto -fno-exceptions -fno-rtti
CXXFLAGS += $(ARCH)
LDFLAGS  ?= -static -flto

SRC       = engine.cpp
ifeq ($(OS),Windows_NT)
EXE := .exe
endif

NET ?= nn-b1a57edbea57.nnue
ifdef EMBED
CXXFLAGS += -DEMBED_NNUE
OBJ += nnue_blob.o
embed_nnue$(EXE): embed_nnue.cpp
	$(CXX) -O2 -std=c++17 embed_nnue.cpp -o embed_nnue$(EXE)
nnue_blob.cpp: $(NET) embed_nnue$(EXE)
	./embed_nnue$(EXE) $(NET) nnue_blob.cpp
nnue_blob.o: nnue_blob.cpp
	$(CXX) -O1 -std=c++17 -c nnue_blob.cpp -o nnue_blob.o
endif

ifdef FATHOM
CXXFLAGS += -DUSE_FATHOM -Ifathom
OBJ += fathom_tbprobe.o
endif

all: stock

.PHONY: FORCE android-pgo
FORCE:

engine.cpp: FORCE
	python src/amalgamate.py

fathom_tbprobe.o: fathom/tbprobe.c
	$(CC) -O3 $(ARCH) -flto -Ifathom -c $< -o $@

stock: $(SRC) $(OBJ)
	$(CXX) $(CXXFLAGS) $(SRC) $(OBJ) -o $@$(EXE) $(LDFLAGS)

# Android ARM64 PGO. Run on-device in Termux or another ARM64 Android
# environment. The final OEX-compatible PIE executable is named libaxiom.so.
# This is not a conventional JNI shared library.
ANDROID_PGO_FLAGS = -O3 -std=c++17 -pthread -DNDEBUG -fno-exceptions -fno-rtti -flto -fPIE -march=armv8-a

android-pgo:
	@command -v clang++ >/dev/null 2>&1 || { echo "clang++ not found; install the Android Clang toolchain."; exit 1; }
	@command -v llvm-profdata >/dev/null 2>&1 || { echo "llvm-profdata not found; install the LLVM tools."; exit 1; }
	$(MAKE) clean
	rm -f axiom.profraw axiom.profdata libaxiom.so
	$(MAKE) stock CXX=clang++ CC=clang ARCH=-march=armv8-a CXXFLAGS="$(ANDROID_PGO_FLAGS) -fprofile-instr-generate" LDFLAGS="-flto -pie -pthread -Wl,-z,max-page-size=16384 -fprofile-instr-generate"
	LLVM_PROFILE_FILE="$(CURDIR)/axiom.profraw" ./stock bench 13
	@test -s axiom.profraw || { echo "PGO profile missing or empty: axiom.profraw"; exit 1; }
	llvm-profdata merge -o axiom.profdata axiom.profraw
	@test -s axiom.profdata || { echo "PGO profile merge failed: axiom.profdata"; exit 1; }
	rm -f stock
	$(MAKE) stock CXX=clang++ CC=clang ARCH=-march=armv8-a CXXFLAGS="$(ANDROID_PGO_FLAGS) -fprofile-instr-use=axiom.profdata" LDFLAGS="-flto -pie -pthread -Wl,-z,max-page-size=16384"
	mv stock libaxiom.so
	@echo "Built OEX engine: $(CURDIR)/libaxiom.so"

pgo:
	$(MAKE) clean
	$(MAKE) stock CXXFLAGS="$(CXXFLAGS) -fprofile-generate" LDFLAGS="$(LDFLAGS) -fprofile-generate"
	./stock$(EXE) bench 13
	rm -f stock$(EXE)
	$(MAKE) stock CXXFLAGS="$(CXXFLAGS) -fprofile-use -fprofile-correction" LDFLAGS="$(LDFLAGS) -fprofile-use"
	rm -f *.gcda

clean:
	rm -f stock stock.exe libaxiom.so engine engine.exe *.o *.gcda nnue_blob.cpp embed_nnue embed_nnue.exe axiom.profraw axiom.profdata

.PHONY: android_full_oex
android_full_oex:
	bash scripts/android_full_oex.sh
