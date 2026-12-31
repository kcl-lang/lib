INCLUDE_DIR=./Sources/CKclLib/include
LIB_DIR=./Sources/CKclLib/lib

.PHONY: all
all: build

.PHONY: build
build: cargo
	swift build -c release

.PHONY: fmt
fmt:
	swift format

.PHONY: cargo
cargo:
	cargo build -r
	mkdir -p $(LIB_DIR)
	cp ./target/release/libkcl_lib_c.a $(LIB_DIR)

# Fetch the matching GitHub Release asset instead of compiling the Rust
# crate. Requires an exact release tag checkout, or VERSION=vX.Y.Z.
.PHONY: download
download:
	../hack/download-swift-lib.sh $(if $(VERSION),--version $(VERSION),)

.PHONY: test
test: cargo
	swift test

.PHONY: clean
clean:
	cargo clean
	rm -rf $(LIB_DIR)
