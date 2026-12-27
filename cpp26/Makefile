# Targets: build (default), test, clean. Override CXX or CPUFLAGS on the command line.
UNAME_S := $(shell uname -s)
UNAME_M := $(shell uname -m)

ifeq ($(UNAME_S),Darwin)
  ifeq ($(origin CXX),default)
    CXX := /opt/homebrew/opt/llvm/bin/clang++
  endif
  CPUFLAGS ?= -mcpu=native
  LDFLAGS ?= --ld-path=/usr/bin/ld
else
  ifeq ($(origin CXX),default)
    CXX := clang++
  endif
  ifeq ($(UNAME_M),x86_64)
    CPUFLAGS ?= -march=x86-64-v3
  endif
  LDFLAGS ?= -fuse-ld=lld -pthread
endif

CXXFLAGS := -std=c++26 $(CPUFLAGS) -Wall -Wextra -Werror -Iinclude
RELEASE  := -O3 -flto
SANITIZE := -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all
HEADERS  := $(wildcard include/*.hpp)
BIN      := bin/hft_rosetta_cpp26

.PHONY: build test clean

build: $(BIN)

$(BIN): src/main.cpp $(HEADERS) Makefile
	@mkdir -p bin
	$(CXX) $(CXXFLAGS) $(RELEASE) $< -o $@ $(LDFLAGS)

$(BIN)_sanitized: src/main.cpp $(HEADERS) Makefile
	@mkdir -p bin
	$(CXX) $(CXXFLAGS) $(SANITIZE) $< -o $@ $(LDFLAGS)

# The same checks twice: the release code, then with address and undefined-behavior checks.
test: $(BIN) $(BIN)_sanitized
	./$(BIN) --verify > /dev/null
	./$(BIN)_sanitized --verify > /dev/null
	@echo "cpp26: all checks passed"

clean:
	rm -rf bin
