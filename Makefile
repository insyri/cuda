# ============================================================================
# Per-assignment CUDA/C++ Makefile
#
# Layout:
#   Makefile
#   hw_1/  *.cu [*.cpp] [config.mk]   -> build/hw_1/<config>/hw_1
#   hw_2/  ...
#
# Usage:  make <target> D=hw_1 [LIBS="cublas cufft"] [LINEINFO=1] [MODE=debug]
# Run `make help` for everything.
# ============================================================================

# ---- Which assignment ------------------------------------------------------
# allow tab-completed "hw_1/"
override D := $(patsubst %/,%,$(D))
NAME := $(notdir $(D))

# Optional per-assignment overrides (e.g. LIBS := cublas cufft, ARGS := 1024)
-include $(D)/config.mk

# ---- Toolchain -------------------------------------------------------------
CUDA_HOME ?= /usr/local/cuda
NVCC      ?= $(shell command -v nvcc 2>/dev/null || echo $(CUDA_HOME)/bin/nvcc)
# ARCH: native | sm_80 (A100) | sm_90 (H100) | ...
ARCH      ?= native
STD       ?= c++17
# MODE: release | debug
MODE      ?= release
# LIBS: e.g. LIBS="cublas cufft curand"
LIBS      ?=
# ARGS: program arguments for run/gdb/nsys/ncu
ARGS      ?=
# LINEINFO: set to 1 for -lineinfo (source correlation in Nsight)
LINEINFO  ?=

# Profiler / debugger front-ends (override e.g. NCU="sudo -E env PATH=$$PATH ncu")
NSYS      ?= nsys
NCU       ?= ncu
# e.g. NCU_FLAGS="--set full -k myKernel"
NCU_FLAGS ?= --set full
GDB       ?= cuda-gdb
SANITIZER ?= compute-sanitizer

# ---- Flags -----------------------------------------------------------------
NVCCFLAGS := -std=$(STD) -arch=$(ARCH) -Xcompiler -Wall,-Wextra
ifeq ($(MODE),debug)
  NVCCFLAGS += -g -G -O0
else
  NVCCFLAGS += -O3
endif
ifneq ($(LINEINFO),)
  NVCCFLAGS += -lineinfo
endif
LDLIBS := $(addprefix -l,$(LIBS))

# ---- Paths -----------------------------------------------------------------
# Separate build dir per configuration so changing flags never reuses stale objects
CONFIG    := $(MODE)$(if $(LINEINFO),-lineinfo)
BUILD_ROOT:= build/$(D)
OBJ_DIR   := $(BUILD_ROOT)/$(CONFIG)
BIN       := $(OBJ_DIR)/$(NAME)
PROF_DIR  := prof/$(D)

SRCS := $(if $(D),$(wildcard $(D)/*.cu $(D)/*.cpp))
# foo.cu -> foo.cu.o, bar.cpp -> bar.cpp.o
OBJS := $(patsubst $(D)/%,$(OBJ_DIR)/%.o,$(SRCS))
DEPS := $(OBJS:.o=.d)

# ---- WSL transfer ----------------------------------------------------------
# The VM must be able to reach your WSL sshd. Easiest: from WSL run
#   ssh -R 2222:localhost:22 <vm>
# then the defaults below work. (If it doesn't, use `make pack` or `make pull-cmd`.)
WSL_USER ?= $(USER)
WSL_HOST ?= localhost
WSL_PORT ?= 2222
WSL_DIR  ?= ~/cuda-reports
# VM: user@host used by pull-cmd (defaults to this machine's first IP; override if it's a private address)
VM       ?= $(shell id -un)@$(firstword $(shell hostname -I))

.DEFAULT_GOAL := help
.PHONY: help list _check build run rebuild clean clean-all \
        gdb memcheck racecheck nsys ncu dump send pack pull-cmd

# ---- Guard -----------------------------------------------------------------
_check:
	@test -n "$(D)" || { echo "error: specify an assignment, e.g. make $(firstword $(MAKECMDGOALS)) D=hw_1"; exit 1; }
	@test -d "$(D)" || { echo "error: directory '$(D)' does not exist"; exit 1; }
	@test -n "$(SRCS)" || { echo "error: no .cu/.cpp files in '$(D)'"; exit 1; }

# ---- Build -----------------------------------------------------------------
build: _check $(BIN)
	@echo "built: $(BIN)  [$(CONFIG)]"

$(BIN): $(OBJS)
	$(NVCC) $(NVCCFLAGS) $^ -o $@ $(LDLIBS)

# .cu and .cpp both go through nvcc (it forwards .cpp to the host compiler),
# so include paths and the C++ standard stay consistent across the two.
$(OBJ_DIR)/%.cu.o: $(D)/%.cu
	@mkdir -p $(@D)
	$(NVCC) $(NVCCFLAGS) -MMD -MF $(@:.o=.d) -c $< -o $@

$(OBJ_DIR)/%.cpp.o: $(D)/%.cpp
	@mkdir -p $(@D)
	$(NVCC) $(NVCCFLAGS) -MMD -MF $(@:.o=.d) -c $< -o $@

-include $(DEPS)

rebuild: _check
	@rm -rf $(BUILD_ROOT)
	@$(MAKE) --no-print-directory build

run: build
	./$(BIN) $(ARGS)

# ---- Debugging (always use a -g -G build) ----------------------------------
gdb: _check
	@$(MAKE) --no-print-directory build MODE=debug LINEINFO=
	$(GDB) --args $(BUILD_ROOT)/debug/$(NAME) $(ARGS)

memcheck: _check          # out-of-bounds / misaligned / leaks
	@$(MAKE) --no-print-directory build MODE=debug LINEINFO=
	$(SANITIZER) --tool memcheck --leak-check full $(BUILD_ROOT)/debug/$(NAME) $(ARGS)

racecheck: _check         # shared-memory races
	@$(MAKE) --no-print-directory build MODE=debug LINEINFO=
	$(SANITIZER) --tool racecheck $(BUILD_ROOT)/debug/$(NAME) $(ARGS)

# ---- Profiling reports for the Nsight GUIs ---------------------------------
# Nsight Systems: timeline.  Optimized build, optionally with LINEINFO=1.
nsys: build
	@mkdir -p $(PROF_DIR)
	$(NSYS) profile --trace=cuda,nvtx,osrt,cublas --stats=true --force-overwrite=true \
	    -o $(PROF_DIR)/$(NAME) ./$(BIN) $(ARGS)
	@echo "report: $(PROF_DIR)/$(NAME).nsys-rep"

# Nsight Compute: per-kernel.  Always builds release + -lineinfo, and embeds
# the source into the report so the GUI can show source<->SASS without the files.
ncu: _check
	@$(MAKE) --no-print-directory build MODE=release LINEINFO=1
	@mkdir -p $(PROF_DIR)
	$(NCU) $(NCU_FLAGS) --import-source yes -f -o $(PROF_DIR)/$(NAME) \
	    $(BUILD_ROOT)/release-lineinfo/$(NAME) $(ARGS)
	@echo "report: $(PROF_DIR)/$(NAME).ncu-rep"

# Static info: SASS listing + registers/shared mem per kernel
dump: build
	@mkdir -p $(PROF_DIR)
	cuobjdump -sass $(BIN) > $(PROF_DIR)/$(NAME).sass
	cuobjdump --dump-resource-usage $(BIN) > $(PROF_DIR)/$(NAME).resources.txt
	@echo "wrote: $(PROF_DIR)/$(NAME).sass, $(NAME).resources.txt"

# ---- Getting files back to WSL ---------------------------------------------
# Push reports (prof/<D>/) from the VM to WSL
send: _check
	@test -d $(PROF_DIR) || { echo "nothing to send: run make nsys/ncu/dump first"; exit 1; }
	rsync -avz -e "ssh -p $(WSL_PORT) -o StrictHostKeyChecking=accept-new" \
	    $(PROF_DIR)/ $(WSL_USER)@$(WSL_HOST):$(WSL_DIR)/$(D)/

# Fallback: tarball you can download from the VSCode explorer (right click -> Download)
pack: _check
	@test -d $(PROF_DIR) || { echo "nothing to pack: run make nsys/ncu/dump first"; exit 1; }
	tar -czf $(PROF_DIR).tar.gz -C prof $(D)
	@echo "wrote: $(PROF_DIR).tar.gz"

# Fallback: prints the command to run *from WSL* to pull the reports
pull-cmd: _check
	@echo 'rsync -avz $(VM):$(CURDIR)/$(PROF_DIR)/ $(WSL_DIR)/$(D)/'

# ---- Housekeeping ----------------------------------------------------------
clean: _check
	rm -rf $(BUILD_ROOT)

clean-all:
	rm -rf build prof

list:
	@for d in */; do d=$${d%/}; \
	    if ls $$d/*.cu >/dev/null 2>&1; then echo "$$d"; fi; done

help:
	@echo "Usage: make <target> D=<dir> [VAR=value ...]"
	@echo ""
	@echo "Build / run"
	@echo "  build        compile D into build/D/<config>/D"
	@echo "  run          build + run            (ARGS=\"...\" for program args)"
	@echo "  rebuild      wipe D's build dir and build again"
	@echo "  clean        remove build/D        clean-all  remove build/ and prof/"
	@echo "  list         list assignment dirs"
	@echo ""
	@echo "Debug"
	@echo "  gdb          cuda-gdb on a -g -G build"
	@echo "  memcheck     compute-sanitizer memcheck (+ leak check)"
	@echo "  racecheck    compute-sanitizer racecheck"
	@echo ""
	@echo "Profiling (outputs to prof/D/)"
	@echo "  nsys         Nsight Systems report  (.nsys-rep)"
	@echo "  ncu          Nsight Compute report  (.ncu-rep, built with -lineinfo)"
	@echo "  dump         SASS + register/smem usage"
	@echo ""
	@echo "Transfer"
	@echo "  send         rsync prof/D/ to WSL   (WSL_USER WSL_HOST WSL_PORT WSL_DIR)"
	@echo "  pack         prof/D.tar.gz for manual download"
	@echo "  pull-cmd     print the rsync command to run from WSL"
	@echo ""
	@echo "Variables: LIBS=\"cublas cufft\"  LINEINFO=1  MODE=debug  ARCH=sm_80  STD=c++20"
	@echo "Per-dir overrides go in D/config.mk (e.g. LIBS := cublas)"