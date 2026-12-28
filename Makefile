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
#
# 两个目标共用同一组 RUSTFLAGS：cargo 的指纹包含 RUSTFLAGS，两边不一致会让
# `make sync`（先 so 再 typst）把整棵依赖树重编一遍。typst-cmd 用不到的
# napi/python 链接参数会被 rustc 默认的 `--as-needed` 丢掉（产物只 NEEDED libc）。
OHOS_ENV = env \
		CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$(NDK)/llvm/bin/aarch64-unknown-linux-ohos-clang \
		CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_RUSTFLAGS="-Clink-arg=-lace_napi.z -Clink-arg=-Wl,-Bsymbolic-functions -Clink-arg=-L$(abspath $(LIBS)) -Clink-arg=-lpython3.12" \
		CC_aarch64-unknown-linux-ohos=$(NDK)/llvm/bin/aarch64-unknown-linux-ohos-clang \
		CFLAGS_aarch64-unknown-linux-ohos=--sysroot=$(NDK)/sysroot

so:
	cd rust && $(OHOS_ENV) cargo build --target $(TARGET) --release

# `python3` 命令：把随包的 libpython3.12.so 在 fork 出的子进程里起成普通 CLI。
# 直接用参考项目的 libpycmd.so 不行——那是个连 py-runner.sock 的桩，本应用没有
# 那个 runner（详见 native/pycmd.c 顶部说明）。
PYCLI := $(LIBS)/libpycli.so
pycli:
	@mkdir -p $(LIBS)
	$(NDK)/llvm/bin/aarch64-unknown-linux-ohos-clang -shared -fPIC -O2 \
		--sysroot=$(NDK)/sysroot -o $(PYCLI) native/pycmd.c \
		-L$(abspath $(LIBS)) -lpython3.12
	@# IEC 按参考项目的命名约定加载 `libpycmd.so`（命令 `python3` 的实现），
	@# 找不到就直接报 dlopen 失败。两个名字都放，免得只认其中一个。
	@cp -f $(PYCLI) $(LIBS)/libpycmd.so
	@ls -lh $(PYCLI) $(LIBS)/libpycmd.so | awk '{print "pycli:", $$9, $$5}'

# `typst` 命令：IEC 里的一个命令 .so（不是可执行文件），入口是 `iec_typst_main`。
# `--lib` 只链接 cdylib：默认会连桌面调试用的 bin 一起 LTO 链一遍，白白多花一分多钟。
typst:
	cd rust && $(OHOS_ENV) cargo build --target $(TARGET) --release -p typst-cmd --lib
	@mkdir -p $(LIBS)
	cp rust/target/$(TARGET)/release/libtypstcmd.so $(LIBS)/libtypst.so
	@ls -lh $(LIBS)/libtypst.so | awk '{print "typst:", $$5}'

.PHONY: help so typst pycli sync build deploy test clean

help:
	@echo "make so      构建 libmink_mobile.so（Rust 侧）"
	@echo "make typst   构建 libtypst.so（IEC 的 typst 命令）"
	@echo "make pycli   构建 libpycli.so（IEC 的 python3 命令）"
	@echo "make sync    构建三个 .so 并复制到 app/entry/libs/arm64-v8a"
	@echo "make build   sync + 打包 hap（default product，开源/侧载版）"
	@echo "make deploy  build + 装机启动（DEVICE=<ip:port>）"
	@echo "make test    两边各自的检查（cargo test / tsc / vitest）"

sync: so typst pycli
	cp rust/target/$(TARGET)/release/libmink_mobile.so $(LIBS)/
	@ls -lh $(LIBS)/libmink_mobile.so | awk '{print "so:", $$5}'

build: sync
	cd app && devecocli build

# 正式签名：产物用于 AppGallery 上传。
release: sync
	./scripts/release-sign.sh

# App Pack（.app）：商店上传需要的格式（store product，带华为帐号认证登录）。
# client_id 读 HUAWEI_CLIENT_ID 或 $SIGN_DIR/client_id（见 scripts/release-app.sh）。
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
# `default-members` 只含桥接层，typst 命令用 `-p` 单独查。
test:
	cd rust && cargo fmt --check
	cd rust && cargo clippy --all-targets -- -D warnings
	cd rust && cargo clippy -p typst-cmd --all-targets -- -D warnings
	cd rust && cargo test -p typst-cmd

clean:
	cd rust && cargo clean
