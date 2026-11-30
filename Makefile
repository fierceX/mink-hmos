# Mink 鸿蒙 app 的构建入口。
#
# 两层构建：Rust 侧产出 `libmink_mobile.so`（agent 运行时），鸿蒙侧打包 hap。
# 前者是后者的输入，所以这里用 `sync` 把两者接起来，避免每次手抄 .so。

SHELL := /bin/bash

# OpenHarmony 命令行工具链。可用 `make NDK=...` 覆盖。
NDK ?= $(HOME)/Downloads/command-line-tools/sdk/default/openharmony/native
TARGET := aarch64-unknown-linux-ohos
LIBS := app/entry/libs/arm64-v8a
DEVICE ?=

# Rust 交叉编译需要的环境：链接器、sysroot，以及随包的 libpython。
# 用 `env VAR=value ... cargo`：`env` 的参数是独立 argv，不会被 shell 误认成命令。
so:
	cd rust && env \
		CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$(NDK)/llvm/bin/aarch64-unknown-linux-ohos-clang \
		CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_RUSTFLAGS="-Clink-arg=-lace_napi.z -Clink-arg=-Wl,-Bsymbolic-functions -Clink-arg=-L$(abspath $(LIBS)) -Clink-arg=-lpython3.12" \
		CC_aarch64-unknown-linux-ohos=$(NDK)/llvm/bin/aarch64-unknown-linux-ohos-clang \
		CFLAGS_aarch64-unknown-linux-ohos=--sysroot=$(NDK)/sysroot \
		cargo build --target $(TARGET) --release

.PHONY: help so sync build deploy test clean

help:
	@echo "make so      构建 libmink_mobile.so（Rust 侧）"
	@echo "make sync    构建并把 .so 复制到 app/entry/libs/arm64-v8a"
	@echo "make build   sync + 打包 hap"
	@echo "make deploy  build + 装机启动（DEVICE=<ip:port>）"
	@echo "make test    两边各自的检查（cargo test / tsc / vitest）"

sync: so
	@mkdir -p $(LIBS)
	cp rust/target/$(TARGET)/release/libmink_mobile.so $(LIBS)/
	@ls -lh $(LIBS)/libmink_mobile.so | awk '{print "so:", $$5}'

build: sync
	cd app && devecocli build

# 正式签名：产物用于 AppGallery 上传。
release: sync
	./scripts/release-sign.sh

# App Pack（.app）：商店上传需要的格式。
app: sync
	./scripts/release-app.sh

# 装机。DEVICE 留空时 devecocli 自己挑已连接的设备。
deploy: build
ifeq ($(DEVICE),)
	cd app && devecocli run
else
	cd app && devecocli run --device $(DEVICE)
endif

# 与 CI 同款的检查。前端在 mink 仓库（apps/web），不在本仓库，
# 所以这里只查 Rust 侧；前端在 mink 目录里跑 `npx tsc --noEmit`。
test:
	cd rust && cargo fmt --check
	cd rust && cargo clippy --all-targets -- -D warnings

clean:
	cd rust && cargo clean
